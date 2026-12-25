import SwiftUI
import PhotosUI

enum AppTab: String, CaseIterable {
    case chat = "聊天", spaces = "空间", feed = "动态", ideas = "想法", goals = "目标"
    func icon(selected: Bool) -> String {
        switch self {
        case .chat: return selected ? "bubble.left.fill" : "bubble.left"
        case .spaces: return selected ? "square.grid.2x2.fill" : "square.grid.2x2"
        case .feed: return selected ? "newspaper.fill" : "newspaper"
        case .ideas: return selected ? "lightbulb.fill" : "lightbulb"
        case .goals: return selected ? "scope" : "target"
        }
    }
}

private struct BottomMarkerKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 全屏聊天：悬浮大头像固定在安全区下方，记录在头像下滚动穿过；
/// 顶部功能键在安全区内；键盘单一动画状态同步输入框与记录。
struct ChatView: View {
    let web: WebHolder
    @ObservedObject var avatar: AvatarStore
    @ObservedObject var chat: ChatModel

    @State private var tab: AppTab = .chat
    @State private var drawerOpen = false
    @State private var drawerDrag: CGFloat = 0
    @State private var pickedItem: PhotosPickerItem? = nil
    @State private var pendingImage: Data? = nil
    @StateObject private var dictation = Dictation()
    @State private var presentedApproval: MuseApproval? = nil
    @State private var showSettings = false
    @State private var kbHeight: CGFloat = 0
    @State private var kbDuration: Double = 0.25
    @State private var lastKbTarget: CGFloat = -1
    @State private var atBottom = true
    @State private var wasAtBottomBeforeKeyboard = true
    @FocusState private var inputFocused: Bool
    @Namespace private var dockNS

    private var avatarState: AvatarState {
        if chat.sending { return .speaking }
        if inputFocused || dictation.listening { return .listening }
        return .idle
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Color(.systemBackground).ignoresSafeArea()

                // 隐藏网页层：只作登录态与头像探针，不露面、不抢触摸
                WebViewRepresentable(webView: web.webView)
                    .frame(width: 390, height: 700)
                    .opacity(0.001)
                    .allowsHitTesting(false)

                if tab == .chat {
                    messageList(geo: geo)
                } else {
                    tabPage(geo: geo)
                }

                if tab == .chat { floatingHeader }
                topBar
                bottomBar(geo: geo)
                if tab == .chat && !atBottom { backToBottomButton(geo: geo) }
                drawer(geo: geo)
            }
        }
        .ignoresSafeArea(.keyboard)
        .overlay(alignment: .bottom) {
            if let toast = chat.toast {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, kbHeight + 150)
                    .transition(.opacity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { note in
            applyKeyboard(target: 0, note: note)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[
                UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let h = max(0, UIScreen.main.bounds.height - frame.minY)
            applyKeyboard(target: h > 60 ? h : 0, note: note)
        }
        .onChange(of: chat.approvals.map { $0.id }) { _, _ in
            if presentedApproval == nil {
                presentedApproval = chat.approvals.first
            }
        }
        .sheet(item: $presentedApproval) { approval in
            approvalSheet(approval)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(avatar: avatar, chat: chat)
        }
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    pendingImage = img.jpegData(compressionQuality: 0.72)
                }
                pickedItem = nil
            }
        }
        .onChange(of: tab) { _, t in
            if t == .spaces { Task { await chat.loadSpaces() } }
        }
        .onAppear { dictation.onText = { text in chat.input = text } }
    }

    // MARK: 键盘：单一动画状态，系统时长 + 键盘曲线，重复通知去重。
    // 只动底部留白与输入框位置，不逐帧改消息区尺寸，防闪/压扁/回弹。
    private func applyKeyboard(target: CGFloat, note: Notification) {
        guard abs(target - lastKbTarget) > 0.5 else { return }
        if target > 10 && kbHeight < 10 { wasAtBottomBeforeKeyboard = atBottom }
        lastKbTarget = target
        var dur = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey]
                   as? NSNumber)?.doubleValue ?? 0.25
        if dur <= 0 { dur = 0.25 }
        kbDuration = dur
        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0, duration: dur)) {
            kbHeight = target
        }
    }

    // MARK: 悬浮头像 + 名字 + 任务提示（安全区下方，完整避开灵动岛）
    private var floatingHeader: some View {
        VStack(spacing: 5) {
            AvatarCircle(image: avatar.image, videoURL: avatar.videoURL,
                         size: 140, state: avatarState)
                .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
                .onTapGesture { showSettings = true }
            Text(avatar.name)
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
            if let hint = chat.hintText {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .transition(.opacity)
            }
        }
        .padding(.top, 6)
        .animation(.easeInOut(duration: 0.25), value: chat.hintText)
        .zIndex(5)
    }

    // MARK: 顶部功能键（安全区内，不进时间栏）
    private var topBar: some View {
        HStack {
            GlassCircleButton(icon: "line.3.horizontal") {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    drawerOpen = true
                }
                Task { await chat.refreshSessions() }
            }
            Spacer()
            if tab == .chat {
                GlassCircleButton(icon: "square.and.pencil") { chat.newSession() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .zIndex(6)
    }

    // MARK: 消息列表
    private func messageList(geo: GeometryProxy) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    Color.clear.frame(height: 216)
                    ForEach(Array(chat.messages.enumerated()),
                            id: \.element.id) { i, m in
                        if let label = timeLabel(at: i) {
                            Text(label)
                                .font(.caption2).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .background(Color(.secondarySystemBackground),
                                            in: Capsule())
                        }
                        MessageRow(message: m, chat: chat).id(m.id)
                        if m.mine && i == chat.messages.count - 1 && !m.failed {
                            Text(chat.sending ? "发送中…" : "已发送")
                                .font(.caption2).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    Color.clear.frame(height: 8)
                        .id("bottom")
                        .background(GeometryReader { g in
                            Color.clear.preference(
                                key: BottomMarkerKey.self,
                                value: g.frame(in: .global).minY)
                        })
                }
                .padding(.horizontal, 16)
                .padding(.bottom, kbHeight > 10 ? kbHeight + 84 : 164)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await chat.loadEarlier() }
            .onPreferenceChange(BottomMarkerKey.self) { y in
                atBottom = y <= geo.size.height - kbHeight - 84 + 90
            }
            .onChange(of: chat.messages.count) { _, _ in
                if atBottom {
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .onChange(of: chat.messages.last?.text) { _, _ in
                if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: kbHeight) { _, _ in
                // 键盘开合：打开前贴底才跟随，记录与输入框同步弹起/落回；
                // 上滑看历史不强抢。用键盘同曲线同长，一步到位不回弹。
                guard wasAtBottomBeforeKeyboard else { return }
                withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0,
                                           duration: kbDuration)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .scrollChatToBottom)) { _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    private func timeLabel(at i: Int) -> String? {
        guard let d = chat.messages[i].date else { return nil }
        if i > 0, let prev = chat.messages[i - 1].date,
           d.timeIntervalSince(prev) < 1800 { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M月d日 HH:mm"
        return f.string(from: d)
    }

    private func backToBottomButton(geo: GeometryProxy) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    NotificationCenter.default.post(
                        name: .scrollChatToBottom, object: nil)
                } label: {
                    Label("回到底部", systemImage: "arrow.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                }
                .padding(.trailing, 16)
            }
        }
        .padding(.bottom, kbHeight + (kbHeight > 10 ? 92 : 172))
        .zIndex(8)
    }

    // MARK: 底部输入框 + dock
    private func bottomBar(geo: GeometryProxy) -> some View {
        VStack(spacing: 8) {
            if tab == .chat { inputBar }
            if kbHeight < 10 { dockBar }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, kbHeight > 10
                 ? kbHeight + 6
                 : max(geo.safeAreaInsets.bottom - 6, 6))
        .zIndex(7)
    }

    private var inputBar: some View {
        VStack(spacing: 8) {
            if let pendingImage, let img = UIImage(data: pendingImage) {
                HStack {
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: img)
                            .resizable().scaledToFill()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        Button { self.pendingImage = nil } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                        }
                        .offset(x: 6, y: -6)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
            }
            HStack(alignment: .bottom, spacing: 10) {
                PhotosPicker(selection: $pickedItem, matching: .images) {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(Color(.secondarySystemBackground), in: Circle())
                }
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("消息", text: $chat.input, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($inputFocused)
                        .padding(.vertical, 9)
                    if chat.input.trimmingCharacters(in: .whitespaces).isEmpty
                        && pendingImage == nil {
                        Button { dictation.toggle() } label: {
                            Image(systemName: dictation.listening
                                  ? "stop.circle.fill" : "mic.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(dictation.listening
                                                 ? .red : .secondary)
                                .padding(.bottom, 8)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 22))
                if !chat.input.trimmingCharacters(in: .whitespaces).isEmpty
                    || pendingImage != nil {
                    Button {
                        if dictation.listening { dictation.stop() }
                        chat.send(imageJPEG: pendingImage)
                        pendingImage = nil
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(width: 38, height: 38)
                            .background(Color.primary, in: Circle())
                    }
                    .disabled(chat.sending)
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
    }

    // 超透明液态玻璃 dock：贴边、选中胶囊滑动
    private var dockBar: some View {
        HStack(spacing: 2) {
            ForEach(AppTab.allCases, id: \.self) { t in
                let selected = tab == t
                Button {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                        tab = t
                    }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: t.icon(selected: selected))
                            .font(.system(size: 19,
                                          weight: selected ? .semibold : .regular))
                            .symbolRenderingMode(.hierarchical)
                            .frame(height: 22)
                        Text(t.rawValue)
                            .font(.system(size: 10,
                                          weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(selected ? Color.primary : Color.secondary.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.primary.opacity(0.09))
                                .overlay(Capsule().stroke(
                                    .white.opacity(0.35), lineWidth: 0.6))
                                .matchedGeometryEffect(id: "dockPill", in: dockNS)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .liquidGlass(cornerRadius: 28)
        .padding(.horizontal, 20)
    }

    // MARK: 其他标签页
    @ViewBuilder
    private func tabPage(geo: GeometryProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(tab.rawValue)
                    .font(.system(size: 30, weight: .bold))
                    .padding(.top, 54)
                if tab == .spaces {
                    if chat.spaces.isEmpty {
                        emptyState(icon: "square.grid.2x2",
                                   text: chat.spacesLoaded
                                       ? "还没有空间" : "正在加载…")
                    } else {
                        ForEach(chat.spaces) { sp in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(sp.title).font(.headline)
                                if !sp.subtitle.isEmpty {
                                    Text(sp.subtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                } else {
                    emptyState(icon: tab.icon(selected: true), text: "这里还没有内容")
                }
                Color.clear.frame(height: 120)
            }
            .padding(.horizontal, 18)
        }
    }

    private func emptyState(icon: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 40)).foregroundStyle(.secondary)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 70)
    }

    // MARK: 会话抽屉：弹簧滑入 + 遮罩淡入 + 拖拽关闭，顶部留安全区
    private func drawer(geo: GeometryProxy) -> some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(drawerOpen ? 0.28 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(drawerOpen)
                .onTapGesture { closeDrawer() }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    AvatarCircle(image: avatar.image,
                                 videoURL: avatar.videoURL, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(avatar.name).font(.headline)
                        Text(chat.statusText)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 18)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)
                Button {
                    chat.newSession()
                    closeDrawer()
                } label: {
                    Label("新会话", systemImage: "square.and.pencil").font(.body)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider().padding(.horizontal, 16)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(chat.sessions) { sess in
                            Button {
                                chat.selectSession(sess.id)
                                closeDrawer()
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(sess.title)
                                            .font(.subheadline).lineLimit(1)
                                        if let d = sess.updatedAt {
                                            Text(relativeTime(d))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if sess.unread > 0 {
                                        Text("\(sess.unread)")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.red, in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 10)
                                .background(chat.selectedSessionId == sess.id
                                            ? Color(.secondarySystemBackground)
                                            : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                    .padding(8)
                }
                Divider().padding(.horizontal, 16)
                Button {
                    closeDrawer()
                    showSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16).padding(.top, 14)
                Button(role: .destructive) {
                    closeDrawer()
                    chat.logout()
                } label: {
                    Label("退出登录",
                          systemImage: "rectangle.portrait.and.arrow.right")
                }
                .padding(16)
            }
            .frame(width: 300)
            .frame(maxHeight: .infinity)
            .background(Color(.systemBackground).ignoresSafeArea(edges: .vertical))
            .shadow(color: .black.opacity(0.18), radius: 18, x: 4)
            .offset(x: (drawerOpen ? 0 : -330) + drawerDrag)
            .gesture(
                DragGesture()
                    .onChanged { v in
                        if drawerOpen { drawerDrag = min(0, v.translation.width) }
                    }
                    .onEnded { v in
                        if v.translation.width < -70
                            || v.predictedEndTranslation.width < -140 {
                            closeDrawer()
                        } else {
                            withAnimation(.spring(response: 0.4,
                                                  dampingFraction: 0.85)) {
                                drawerDrag = 0
                            }
                        }
                    })
        }
        .allowsHitTesting(drawerOpen)
        .zIndex(10)
    }

    private func closeDrawer() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.85)) {
            drawerOpen = false
            drawerDrag = 0
        }
    }

    private func relativeTime(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .abbreviated
        return f.localizedString(for: d, relativeTo: Date())
    }

    // MARK: 审批
    private func approvalSheet(_ approval: MuseApproval) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "hand.raised.fill")
                .font(.largeTitle).foregroundStyle(.orange)
            Text(approval.title).font(.headline)
                .multilineTextAlignment(.center)
            if !approval.detail.isEmpty {
                Text(approval.detail).font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 14) {
                Button("拒绝") {
                    chat.decide(approval, allow: false)
                    presentedApproval = nil
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(Color(.secondarySystemBackground))
                .clipShape(Capsule())
                Button("允许") {
                    chat.decide(approval, allow: true)
                    presentedApproval = nil
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(Color.primary)
                .foregroundStyle(Color(.systemBackground))
                .clipShape(Capsule())
            }
        }
        .padding(24)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}

extension Notification.Name {
    static let scrollChatToBottom = Notification.Name("scrollChatToBottom")
}
