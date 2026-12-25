// 小左实验版 (XiaozuoNativeExp) v0.1.0-exp
// 第一期：分屏（上浏览器/下对话框）+ 台前调度式侧边窗口 + 大头像状态机
//         + 浏览器指令队列执行器 + 原生协议聊天界面开关（传输层未接通，网页回退）
// 不含额度、不含视频窗口。独立 bundle id，不覆盖主力「小左窗口」。
import SwiftUI
import WebKit
import UIKit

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
    case split = "分屏"      // 上浏览器下对话框（默认前台）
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
        cfg.websiteDataStore = .default()   // 浏览器登录态与聊天隔离容器分开
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: cfg)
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

// MARK: - 聊天：网页回退 + 原生协议界面开关
protocol NativeChatTransport {
    /// 二期由 Rust 协议核心实现：auth/check→lease→token→Noise→chat/stream。
    /// 一期未接通，返回 nil 触发网页回退，绝不假装已连。
    func send(_ text: String, onDelta: @escaping (String) -> Void) -> Bool
}
struct UnconnectedTransport: NativeChatTransport {
    func send(_ text: String, onDelta: @escaping (String) -> Void) -> Bool { false }
}

struct ChatMessage: Identifiable {
    let id = UUID(); let mine: Bool; var text: String
}

final class ChatModel: ObservableObject {
    @Published var nativeMode = false          // 原生协议界面开关
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    var transport: NativeChatTransport = UnconnectedTransport()
    var avatar: AvatarStateMachine? = nil

    func send() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        input = ""
        messages.append(ChatMessage(mine: true, text: t))
        avatar?.set(.working)
        var reply = ChatMessage(mine: false, text: "")
        messages.append(reply)
        let idx = messages.count - 1
        let ok = transport.send(t) { [weak self] delta in
            guard let self else { return }
            self.messages[idx].text += delta
        }
        if !ok {
            messages[idx].text = "原生协议传输层一期未接通（Rust 核心裁剪中）。关掉右上角开关可切回网页版聊天，不影响使用。"
            avatar?.set(.idle)
        }
        _ = reply
    }
}

/// 聊天网页回退：独立隔离容器，与浏览器、与主力版互不串号。
final class ChatWebHolder {
    let webView: WKWebView
    init() {
        let cfg = WKWebViewConfiguration()
        // 固定 UUID 隔离容器：实验版专用登录态，重启保留
        let uuid = UUID(uuidString: "E7A1B2C3-0000-4000-8000-000000000001")!
        cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: uuid)
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.load(URLRequest(url: URL(string: "https://muse.ai")!))
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var avatar = AvatarStateMachine()
    @StateObject private var browser = BrowserController()
    @StateObject private var chat = ChatModel()
    private let chatWeb = ChatWebHolder()

    @State private var front: WindowKind = .split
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
        .onAppear { chat.avatar = avatar }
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
                Text(chat.nativeMode ? "对话框 · 原生协议（实验）" : "对话框 · 网页版")
                    .font(.subheadline).bold()
                Spacer()
                Toggle("原生", isOn: $chat.nativeMode).labelsHidden()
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
                }
                HStack(spacing: 8) {
                    TextField("跟小左说…", text: $chat.input, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: chat.input) { v in
                            avatar.set(v.isEmpty ? .idle : .listening)
                        }
                    Button("发送") { chat.send() }
                        .disabled(chat.input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(8)
            } else {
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
