// 小左实验版 (XiaozuoNativeExp) v0.2.1
// 分屏（上浏览器/下对话框）+ 台前调度式侧边窗口 + 大头像状态机
// + 浏览器指令队列执行器 + 原生协议直连（纯 Swift Noise_XX，失败自动回退网页）
// 不含额度、不含视频窗口。独立 bundle id，不覆盖主力「小左窗口」。
import SwiftUI
import WebKit
import UIKit

/// 单账号共用容器：浏览器与聊天必须用同一个 WKWebsiteDataStore 实例，
/// 否则两个 forIdentifier 实例之间 Cookie 可见性不一致，原生层会取不到登录态。
enum SharedWeb {
    static let store = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "E7A1B2C3-0000-4000-8000-000000000001")!)
    /// 与上游 iOS 插件一致的 Safari UA；网页登录与原生请求用同一个，避免指纹不一致。
    static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
}

@main
struct XiaozuoNativeExpApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

// MARK: - 头像状态机（实时联动接口）
// 协议事件/输入事件只改这个状态，头像动画据此切换；素材接入后替换 AvatarHeader 内部渲染即可。
enum AvatarState: String {
    case idle      // 待机
    case listening // 老板输入中
    case working   // 小左思考/流式回复中
    case speaking  // 朗读中
}

final class AvatarStateMachine: ObservableObject {
    @Published var state: AvatarState = .idle
    func set(_ s: AvatarState) { if state != s { state = s } }
}

// MARK: - 窗口模型（台前调度）
enum WindowKind: String, CaseIterable, Identifiable {
    case split = "分屏"      // 上浏览器下对话框（dock 手动点才开，默认不开）
    case browser = "浏览器"  // 浏览器独占
    case chat = "聊天"       // 对话框独占
    case files = "文件"      // 预留：协议 fs 浏览
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .split: return "rectangle.split.1x2"
        case .browser: return "safari"
        case .chat: return "bubble.left.and.bubble.right"
        case .files: return "folder"
        }
    }
}

// MARK: - 浏览器指令通道（小左操控接口）
// 指令来源一期为本地队列（界面按钮/调试注入）；二期由原生协议 /fs/read 轮询指令文件喂入同一队列。
// 执行结果经 snapshotHandler 回传（一期预留接口，二期经 /fs/write 写回工作区）。
struct BrowserCommand: Codable, Identifiable {
    var id: String = UUID().uuidString
    var action: String          // open / back / forward / reload / scroll / snapshot
    var url: String? = nil
    var dy: Double? = nil       // scroll 纵向像素
}

final class BrowserController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var urlText: String = "https://muse.ai"
    @Published var canBack = false
    @Published var canForward = false
    @Published var isLoading = false
    @Published var lastSnapshot: UIImage? = nil   // 侧边静态快照 + 回传预留
    var snapshotHandler: ((UIImage?, String) -> Void)? = nil  // (截图, 当前网址)
    private var queue: [BrowserCommand] = []
    private var executing = false

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = SharedWeb.store  // 单账号：与聊天共用同一隔离容器实例，只需登录一个账号
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = SharedWeb.safariUA
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        load("https://muse.ai")
    }

    func load(_ s: String) {
        var t = s.trimmingCharacters(in: .whitespaces)
        if !t.contains("://") { t = "https://" + t }
        if let u = URL(string: t) { webView.load(URLRequest(url: u)) }
    }
    func back() { if webView.canGoBack { webView.goBack() } }
    func forward() { if webView.canGoForward { webView.goForward() } }
    func reload() { webView.reload() }
    func scroll(dy: Double) {
        webView.evaluateJavaScript("window.scrollBy(0,\(dy))", completionHandler: nil)
    }
    func takeSnapshot() {
        let cfg = WKSnapshotConfiguration()
        webView.takeSnapshot(with: cfg) { [weak self] img, _ in
            guard let self else { return }
            self.lastSnapshot = img
            self.snapshotHandler?(img, self.webView.url?.absoluteString ?? "")
        }
    }

    /// 指令队列入口：老板手动操作优先——手动触摸时调用 cancelPending() 清空未执行指令。
    func enqueue(_ cmd: BrowserCommand) { queue.append(cmd); pump() }
    func enqueueJSON(_ data: Data) {
        if let cmds = try? JSONDecoder().decode([BrowserCommand].self, from: data) {
            cmds.forEach { enqueue($0) }
        }
    }
    func cancelPending() { queue.removeAll() }
    private func pump() {
        guard !executing, !queue.isEmpty else { return }
        executing = true
        let cmd = queue.removeFirst()
        switch cmd.action {
        case "open": if let u = cmd.url { load(u) }
        case "back": back()
        case "forward": forward()
        case "reload": reload()
        case "scroll": scroll(dy: cmd.dy ?? 400)
        case "snapshot": takeSnapshot()
        default: break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.executing = false; self?.pump()
        }
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { isLoading = true }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        isLoading = false
        canBack = w.canGoBack; canForward = w.canGoForward
        if let u = w.url?.absoluteString { urlText = u }
        takeSnapshot()   // 更新侧边静态快照
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { isLoading = false }
}

struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 聊天：网页回退 + 原生协议直连
struct ChatMessage: Identifiable {
    let id = UUID(); let mine: Bool; var text: String
}

@MainActor
final class ChatModel: ObservableObject {
    @Published var nativeMode = false          // 原生协议界面开关
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    @Published var nativeStatus = "未连接"
    @Published var connecting = false
    @Published var sessions: [MuseSessionInfo] = []
    @Published var selectedSessionId: String? = nil
    @Published var fallbackReason: String? = nil   // 回退网页时在网页上方明示原因
    var avatar: AvatarStateMachine? = nil
    var cookieProvider: (() async -> (header: String, names: [String]))? = nil
    private var client: MuseProtocolClient? = nil
    private var sending = false

    func setNativeMode(_ on: Bool) {
        nativeMode = on
        if on {
            fallbackReason = nil
            Task { await connectNative() }
        } else {
            client?.disconnect()
            client = nil
            nativeStatus = "未连接"
        }
    }

    private func fallbackToWeb(_ reason: String) {
        client?.disconnect()
        client = nil
        connecting = false
        nativeMode = false
        nativeStatus = "未连接"
        fallbackReason = reason
        avatar?.set(.idle)
    }

    func connectNative() async {
        guard !connecting else { return }
        connecting = true
        nativeStatus = "连接中…（验登录、租 VM、Noise 握手）"
        let snap = await cookieProvider?() ?? (header: "", names: [])
        let c = MuseProtocolClient(cookieHeader: snap.header, cookieNames: snap.names)
        do {
            try await c.connect()
            client = c
            nativeStatus = "已连接（原生协议）"
            connecting = false
            await refreshSessions()
            if let first = sessions.first {
                await selectSession(first.id)
            } else {
                await loadHistory()
            }
        } catch {
            fallbackToWeb(error.localizedDescription)
        }
    }

    func refreshSessions() async {
        guard let client else { return }
        if let list = try? await client.sessionList() {
            sessions = list
        }
    }

    func selectSession(_ id: String) async {
        selectedSessionId = id
        await loadHistory()
    }

    func newSession() async {
        guard let client else { return }
        do {
            let id = try await client.startSession()
            await refreshSessions()
            selectedSessionId = id
            messages = []
            nativeStatus = "已连接（原生协议）· 新会话"
        } catch {
            fallbackToWeb(error.localizedDescription)
        }
    }

    func loadHistory() async {
        guard let client else { return }
        do {
            let hist = try await client.history(sessionId: selectedSessionId, limit: 30)
            messages = hist.map { ChatMessage(mine: $0.mine, text: $0.text) }
        } catch {
            nativeStatus = "已连接，但拉历史失败：\(error.localizedDescription)"
        }
    }

    func send() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !sending else { return }
        guard let client else {
            fallbackToWeb("原生连接未建立，已回退网页版")
            return
        }
        input = ""
        sending = true
        messages.append(ChatMessage(mine: true, text: t))
        messages.append(ChatMessage(mine: false, text: "…"))
        let idx = messages.count - 1
        avatar?.set(.working)
        nativeStatus = "已连接（原生协议）· 等回复…"
        let sid = selectedSessionId
        Task {
            do {
                let final = try await client.sendChat(
                    text: t, sessionId: sid,
                    onDelta: { [weak self] cumulative in
                        Task { @MainActor in
                            guard let self, idx < self.messages.count else { return }
                            self.messages[idx].text = cumulative
                        }
                    },
                    onStatus: { [weak self] code in
                        Task { @MainActor in
                            self?.nativeStatus = "已连接（原生协议）· \(code)"
                        }
                    })
                if idx < messages.count { messages[idx].text = final }
                nativeStatus = "已连接（原生协议）"
            } catch {
                if idx < messages.count {
                    messages[idx].text = "原生发送失败：\(error.localizedDescription)"
                }
                fallbackToWeb(error.localizedDescription)
            }
            sending = false
            avatar?.set(.idle)
        }
    }
}

/// 聊天网页回退：单账号隔离容器（与浏览器共用同一登录态），与主力版互不串号；无多账号切换。
final class ChatWebHolder {
    let webView: WKWebView
    init() {
        let cfg = WKWebViewConfiguration()
        // 与浏览器共用同一隔离容器实例：实验版专用登录态，重启保留，只登一个账号
        cfg.websiteDataStore = SharedWeb.store
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = SharedWeb.safariUA
        webView.load(URLRequest(url: URL(string: "https://muse.ai")!))
    }

    /// 从共用隔离容器取 muse.ai 的 Cookie 头（只进内存、只发 muse.ai，不写日志）。
    /// 返回名字清单仅供失败横幅诊断（只名字不值）。
    func cookieSnapshot() async -> (header: String, names: [String]) {
        let store = SharedWeb.store.httpCookieStore
        func fetch() async -> [HTTPCookie] {
            await withCheckedContinuation { cont in
                store.getAllCookies { cont.resume(returning: $0) }
            }
        }
        var cookies = await fetch()
        if cookies.isEmpty {
            // 上游 iOS 插件同款：首次取空时等 0.25 秒重试（容器刚写入时可见性有延迟）
            try? await Task.sleep(nanoseconds: 250_000_000)
            cookies = await fetch()
        }
        let now = Date()
        var seen = Set<String>()
        let picked = cookies
            .filter { c in
                let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard d == "muse.ai" || d.hasSuffix(".muse.ai") else { return false }
                if let exp = c.expiresDate, exp <= now { return false }
                return true
            }
            .sorted { $0.path.count > $1.path.count }   // 长路径优先，与上游拼接顺序一致
            .filter { c in
                let key = c.name + "|" + c.domain.lowercased() + "|" + c.path
                return seen.insert(key).inserted
            }
        let header = picked.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return (header, picked.map { $0.name })
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var avatar = AvatarStateMachine()
    @StateObject private var browser = BrowserController()
    @StateObject private var chat = ChatModel()
    private let chatWeb = ChatWebHolder()

    @State private var front: WindowKind = .chat   // 默认单窗口：打开就是单个对话框，不要上下两个
    @State private var splitRatio: CGFloat = 0.55   // 浏览器占比
    @State private var fullscreen: WindowKind? = nil // .browser / .chat 全屏
    @State private var sideVisible = true

    var body: some View {
        VStack(spacing: 0) {
            AvatarHeader(state: avatar.state)
            HStack(spacing: 0) {
                if sideVisible { sideStrip }
                frontWindow
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            dock
        }
        .background(Color(.systemGroupedBackground))
        .onAppear {
            chat.avatar = avatar
            chat.cookieProvider = { await chatWeb.cookieSnapshot() }
        }
    }

    // 顶部大头像（状态机驱动；原生头像素材接入点）
    // TODO(二期素材): 用官方原生头像动画替换占位渲染，状态映射 idle/listening/working/speaking。
    struct AvatarHeader: View {
        let state: AvatarState
        var body: some View {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(LinearGradient(colors: [.pink.opacity(0.7), .purple.opacity(0.7)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text("左").font(.system(size: 44, weight: .bold)).foregroundColor(.white)
                    Circle().stroke(ringColor, lineWidth: 4)
                        .scaleEffect(state == .idle ? 1.0 : 1.06)
                        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: state)
                }
                .frame(width: 96, height: 96)
                VStack(alignment: .leading, spacing: 4) {
                    Text("小左 · 实验版").font(.headline)
                    Text(stateLabel).font(.subheadline).foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        var ringColor: Color {
            switch state {
            case .idle: return .green
            case .listening: return .blue
            case .working: return .orange
            case .speaking: return .pink
            }
        }
        var stateLabel: String {
            switch state {
            case .idle: return "待机"
            case .listening: return "听你说…"
            case .working: return "干活中…"
            case .speaking: return "说话中…"
            }
        }
    }

    // 台前调度侧边：斜着露一截、静态快照、点跳前台
    var sideStrip: some View {
        VStack(spacing: 14) {
            ForEach(WindowKind.allCases.filter { $0 != front }) { kind in
                Button { bringToFront(kind) } label: {
                    VStack(spacing: 4) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground))
                            if kind == .browser || kind == .split, let img = browser.lastSnapshot {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 54, height: 84).clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            } else {
                                Image(systemName: kind.icon).font(.title3).foregroundColor(.secondary)
                            }
                        }
                        .frame(width: 54, height: 84)
                        .shadow(radius: 3, y: 2)
                        Text(kind.rawValue).font(.caption2).foregroundColor(.secondary)
                    }
                    .rotation3DEffect(.degrees(18), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                    .offset(x: -6)   // 没完全收住，斜着露一截
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.top, 16)
        .frame(width: 72)
    }

    func bringToFront(_ kind: WindowKind) {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
            front = kind
            fullscreen = nil
        }
        browser.takeSnapshot()
    }

    @ViewBuilder var frontWindow: some View {
        switch front {
        case .split: splitView
        case .browser: browserPane(full: true)
        case .chat: chatPane(full: true)
        case .files:
            VStack(spacing: 8) {
                Image(systemName: "folder").font(.largeTitle).foregroundColor(.secondary)
                Text("文件窗口预留\n二期经原生协议 /fs/list 浏览工作区")
                    .multilineTextAlignment(.center).foregroundColor(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // 分屏：上浏览器下对话框，分隔条可拖，可全屏任一
    var splitView: some View {
        GeometryReader { geo in
            let total = geo.size.height
            let browserH = fullscreen == .browser ? total
                : fullscreen == .chat ? 0 : total * splitRatio
            VStack(spacing: 0) {
                if fullscreen != .chat {
                    browserPane(full: fullscreen == .browser)
                        .frame(height: max(browserH - 14, 0))
                }
                if fullscreen == nil {
                    divider(total: total)
                }
                if fullscreen != .browser {
                    chatPane(full: fullscreen == .chat)
                        .frame(maxHeight: .infinity)
                }
            }
        }
    }

    func divider(total: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color(.separator)).frame(height: 28)
            Capsule().fill(Color.secondary).frame(width: 44, height: 5)
        }
        .gesture(DragGesture().onChanged { v in
            let r = splitRatio + v.translation.height / max(total, 1)
            splitRatio = min(max(r, 0.15), 0.85)
        })
    }

    func browserPane(full: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { browser.back() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canBack)
                Button { browser.forward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!browser.canForward)
                TextField("网址", text: $browser.urlText)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none).disableAutocorrection(true)
                    .keyboardType(.URL)
                    .onSubmit { browser.load(browser.urlText) }
                Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        fullscreen = full ? nil : .browser
                        if front != .split { front = .split }
                    }
                } label: {
                    Image(systemName: full ? "arrow.down.right.and.arrow.up.left"
                                           : "arrow.up.left.and.arrow.down.right")
                }
            }
            .padding(8)
            if browser.isLoading { ProgressView().frame(height: 2) }
            WebViewRepresentable(webView: browser.webView)
                .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in
                    browser.cancelPending()   // 老板手动操作优先，打断小左指令队列
                })
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6).padding(.top, 6)
    }

    func chatPane(full: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(chat.nativeMode ? "对话框 · 原生协议" : "对话框 · 网页版")
                    .font(.subheadline).bold()
                Spacer()
                Toggle("原生", isOn: Binding(
                    get: { chat.nativeMode },
                    set: { chat.setNativeMode($0) }
                )).labelsHidden()
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        fullscreen = full ? nil : .chat
                        if front != .split { front = .split }
                    }
                } label: {
                    Image(systemName: full ? "arrow.down.right.and.arrow.up.left"
                                           : "arrow.up.left.and.arrow.down.right")
                }
            }
            .padding(8)
            if chat.nativeMode {
                // 状态行：连接中/已连/失败原因都在这明示，不假装
                HStack(spacing: 6) {
                    Circle().fill(chat.connecting ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                    Text(chat.nativeStatus).font(.caption).foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("刷新会话") { Task { await chat.refreshSessions() } }
                        .font(.caption)
                    Button("新会话") { Task { await chat.newSession() } }
                        .font(.caption)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                if !chat.sessions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(chat.sessions) { sess in
                                Button(sess.title) {
                                    Task { await chat.selectSession(sess.id) }
                                }
                                .font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(chat.selectedSessionId == sess.id
                                            ? Color.accentColor.opacity(0.25)
                                            : Color(.secondarySystemBackground))
                                .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(chat.messages) { m in
                                HStack {
                                    if m.mine { Spacer() }
                                    Text(m.text)
                                        .padding(10)
                                        .background(m.mine ? Color.accentColor : Color(.secondarySystemBackground))
                                        .foregroundColor(m.mine ? .white : .primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 14))
                                    if !m.mine { Spacer() }
                                }.id(m.id)
                            }
                        }.padding(10)
                    }
                    .onChange(of: chat.messages.count) { _ in
                        if let last = chat.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                    .onChange(of: chat.messages.last?.text) { _ in
                        if let last = chat.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                HStack(spacing: 8) {
                    TextField("跟小左说…", text: $chat.input, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: chat.input) { v in
                            avatar.set(v.isEmpty ? .idle : .listening)
                        }
                    Button("发送") { chat.send() }
                        .disabled(chat.input.trimmingCharacters(in: .whitespaces).isEmpty
                                  || chat.connecting)
                }
                .padding(8)
            } else {
                if let reason = chat.fallbackReason {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(reason).font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("知道了") { chat.fallbackReason = nil }.font(.caption)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
                WebViewRepresentable(webView: chatWeb.webView)
            }
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6).padding(.bottom, 6)
    }

    // 底部 dock 贴边
    var dock: some View {
        HStack(spacing: 28) {
            ForEach(WindowKind.allCases) { kind in
                Button { bringToFront(kind) } label: {
                    VStack(spacing: 2) {
                        Image(systemName: kind.icon).font(.title3)
                        Text(kind.rawValue).font(.caption2)
                    }
                    .foregroundColor(front == kind ? .accentColor : .secondary)
                }
            }
            Button { withAnimation { sideVisible.toggle() } } label: {
                VStack(spacing: 2) {
                    Image(systemName: "sidebar.left").font(.title3)
                    Text("侧边").font(.caption2)
                }.foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }
}
