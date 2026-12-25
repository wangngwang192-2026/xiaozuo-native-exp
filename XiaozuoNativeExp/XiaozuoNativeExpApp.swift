// 小左 v0.3.0 — 真 App 级界面：全屏单聊天、悬浮大头像、原生登录页
// 打开自动连接、断线自动重连；浏览器/分屏/开关等第三方痕迹全部隐藏。
// 头像同步：上游叠号同款思路——从官方页面头像元素
// ([data-hatch-avatar-host] video/img) 提取画面帧，定时+回前台刷新。
import SwiftUI
import WebKit
import UIKit
import AVFoundation
import PhotosUI
import Speech

enum SharedWeb {
    static let store = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "E7A1B2C3-0000-4000-8000-000000000001")!)
    static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
}

@main
struct XiaozuoNativeExpApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

// MARK: - 隐藏网页层：只作登录与头像同步，不露浏览器痕迹
final class WebHolder: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var pageLoaded = false
    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = SharedWeb.store
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700),
                            configuration: cfg)
        webView.customUserAgent = SharedWeb.safariUA
        super.init()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: URL(string: "https://muse.ai")!))
    }
    func reload() { webView.load(URLRequest(url: URL(string: "https://muse.ai")!)) }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { pageLoaded = true }

    func cookieSnapshot() async -> (header: String, names: [String]) {
        let store = SharedWeb.store.httpCookieStore
        func fetch() async -> [HTTPCookie] {
            await withCheckedContinuation { cont in
                store.getAllCookies { cont.resume(returning: $0) }
            }
        }
        var cookies = await fetch()
        if cookies.isEmpty {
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
            .sorted { $0.path.count > $1.path.count }
            .filter { c in
                let key = c.name + "|" + c.domain.lowercased() + "|" + c.path
                return seen.insert(key).inserted
            }
        return (picked.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                picked.map { $0.name })
    }

    func clearCookies() async {
        let store = SharedWeb.store
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                             modifiedSince: .distantPast) { cont.resume() }
        }
        reload()
    }

    /// 头像+名字探针：选择器与上游叠号 webview_scripts.rs extractAvatar 一致；
    /// video 采样 6 帧做动画，img 采样 1 帧；canvas 被污染时回退返回 src URL。
    func probeIdentity() async -> (name: String, frames: [Data], url: String)? {
        let js = """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        let name = '';
        try {
          const bad = /^(Meta|Muse|Hark|Hatch|Home|Chat|Settings|Profile|Account|User|Avatar|Loading|Unknown)$/i;
          const re = /\\\\?"(?:display_name|displayName|full_name|fullName|preferred_username)\\\\?"\\s*:\\s*\\\\?"([^"\\\\]{2,60})\\\\?"/g;
          const nf = Array.isArray(self.__next_f) ? self.__next_f : [];
          for (const e of nf) {
            const s = Array.isArray(e) && typeof e[1] === 'string' ? e[1]
                    : (typeof e === 'string' ? e : '');
            if (!s || s.length > 200000) continue;
            let m; re.lastIndex = 0;
            while ((m = re.exec(s)) !== null) {
              const v = (m[1] || '').trim();
              if (v && !bad.test(v) && !v.includes('@')) { name = v; break; }
            }
            if (name) break;
          }
        } catch (_) {}
        const sels = [
          '[data-hatch-media-owner="avatar-layer"]',
          '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) video',
          '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) img',
          '[data-hatch-avatar-host] video',
          '[data-hatch-avatar-host] img',
          '[data-hatch-avatar-media-static] video',
          '[data-hatch-avatar-media-static] img',
          '[class*="hatch-avatar"] video',
          '[class*="hatch-avatar"] img',
          '[data-avatar-parity-side] img',
          '[data-testid*="avatar" i] img',
          'header [class*="avatar" i] img',
          '[class*="avatar" i] img',
          'img[alt*="avatar" i]'
        ];
        let target = null;
        for (const sel of sels) {
          for (const el of document.querySelectorAll(sel)) {
            if (el.closest && el.closest('.landing-rebus-avatar-slot')) continue;
            const r = el.getBoundingClientRect();
            if (r.width > 520) continue;
            if (el.tagName === 'IMG' && el.complete && el.naturalWidth >= 24) { target = el; break; }
            if (el.tagName === 'VIDEO' && el.readyState >= 2 && el.videoWidth >= 24) { target = el; break; }
          }
          if (target) break;
        }
        if (!target) return JSON.stringify({name, frames: [], url: ''});
        const src = target.currentSrc || target.src || target.poster || '';
        const sw = target.tagName === 'VIDEO' ? target.videoWidth : target.naturalWidth;
        const sh = target.tagName === 'VIDEO' ? target.videoHeight : target.naturalHeight;
        const draw = () => {
          const size = 240;
          const c = document.createElement('canvas');
          c.width = size; c.height = size;
          const ctx = c.getContext('2d');
          const side = Math.min(sw, sh);
          ctx.drawImage(target, (sw - side) / 2, (sh - side) / 2, side, side, 0, 0, size, size);
          return c.toDataURL('image/png');
        };
        try {
          if (target.tagName === 'VIDEO') {
            const frames = [];
            for (let i = 0; i < 6; i++) { frames.push(draw()); await sleep(280); }
            return JSON.stringify({name, frames, url: src.startsWith('http') ? src : ''});
          }
          return JSON.stringify({name, frames: [draw()], url: src.startsWith('http') ? src : ''});
        } catch (_) {
          return JSON.stringify({name, frames: [], url: src.startsWith('http') ? src : ''});
        }
        """
        guard let result = try? await webView.callAsyncJavaScript(
                js, arguments: [:], in: nil, contentWorld: .page),
              let json = result as? String,
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return nil }
        let name = (obj["name"] as? String) ?? ""
        let url = (obj["url"] as? String) ?? ""
        var frames: [Data] = []
        for f in (obj["frames"] as? [String]) ?? [] {
            if let comma = f.firstIndex(of: ","),
               let d = Data(base64Encoded: String(f[f.index(after: comma)...])) {
                frames.append(d)
            }
        }
        if name.isEmpty && frames.isEmpty && url.isEmpty { return nil }
        return (name, frames, url)
    }
}

struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 头像同步（缓存 + 定时 + 回前台刷新）
@MainActor
final class AvatarStore: ObservableObject {
    @Published var image: UIImage? = nil
    @Published var name: String = "小左"
    private var lastKey = ""
    private let cacheURL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("avatar.png")

    init() {
        if let d = try? Data(contentsOf: cacheURL), let img = UIImage(data: d) {
            image = img
        }
        if let n = UserDefaults.standard.string(forKey: "avatarName"), !n.isEmpty {
            name = n
        }
    }

    func refresh(from web: WebHolder) async {
        guard let probe = await web.probeIdentity() else { return }
        if !probe.name.isEmpty, probe.name != name {
            name = probe.name
            UserDefaults.standard.set(probe.name, forKey: "avatarName")
        }
        var frameData = probe.frames
        if frameData.isEmpty, !probe.url.isEmpty,
           let u = URL(string: probe.url),
           let (d, _) = try? await URLSession.shared.data(from: u),
           UIImage(data: d) != nil {
            frameData = [d]
        }
        guard let first = frameData.first else { return }
        let key = "\(frameData.count)-\(first.count)-\(probe.url)"
        if key == lastKey, image != nil { return }
        lastKey = key
        let imgs = frameData.compactMap { UIImage(data: $0) }
        guard !imgs.isEmpty else { return }
        if imgs.count > 1 {
            // 往返序列更顺：1 2 3 4 5 6 5 3（上游同款）
            var seq = imgs
            if imgs.count >= 6 { seq = [imgs[0], imgs[1], imgs[2], imgs[3], imgs[4], imgs[5], imgs[4], imgs[2]] }
            image = UIImage.animatedImage(with: seq, duration: Double(seq.count) * 0.28)
        } else {
            image = imgs[0]
        }
        try? first.write(to: cacheURL)
    }
}

// MARK: - 语音输入（系统听写）
@MainActor
final class Dictation: ObservableObject {
    @Published var listening = false
    var onText: ((String) -> Void)? = nil
    private let engine = AVAudioEngine()
    private var task: SFSpeechRecognitionTask? = nil
    private var request: SFSpeechAudioBufferRecognitionRequest? = nil
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    func toggle() { listening ? stop() : start() }
    private func start() {
        SFSpeechRecognizer.requestAuthorization { [weak self] st in
            guard st == .authorized else { return }
            AVAudioApplication.requestRecordPermission { ok in
                guard ok else { return }
                Task { @MainActor in self?.begin() }
            }
        }
    }
    private func begin() {
        guard let recognizer, recognizer.isAvailable else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in
            req.append(buf)
        }
        engine.prepare()
        guard (try? engine.start()) != nil else { return }
        listening = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.onText?(result.bestTranscription.formattedString)
                    if result.isFinal { self.stop() }
                }
                if error != nil { self.stop() }
            }
        }
    }
    func stop() {
        guard listening else { return }
        listening = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - 聊天模型
struct ChatMessage: Identifiable {
    let id = UUID()
    let mine: Bool
    var text: String
    var imageData: Data? = nil
}

enum ConnPhase { case checking, loggedOut, connecting, connected, reconnecting }

@MainActor
final class ChatModel: ObservableObject {
    @Published var phase: ConnPhase = .checking
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    @Published var sessions: [MuseSessionInfo] = []
    @Published var selectedSessionId: String? = nil
    @Published var toast: String? = nil
    @Published var approvals: [MuseApproval] = []
    @Published var sending = false
    var web: WebHolder? = nil
    var avatar: AvatarStore? = nil
    private var client: MuseProtocolClient? = nil
    private var connectTask: Task<Void, Never>? = nil
    private var approvalTask: Task<Void, Never>? = nil
    private var started = false

    var statusText: String {
        switch phase {
        case .connected: return "已连接"
        case .connecting, .checking: return "连接中"
        case .reconnecting: return "重连中"
        case .loggedOut: return "未登录"
        }
    }

    func start() {
        guard !started else { return }
        started = true
        connectTask = Task { await connectLoop(first: true) }
        Task { await avatarLoop() }
    }

    private func avatarLoop() async {
        while !Task.isCancelled {
            if phase == .connected, let web, let avatar {
                await avatar.refresh(from: web)
            }
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }

    func refreshAvatarNow() {
        Task {
            if phase == .connected, let web, let avatar {
                await avatar.refresh(from: web)
            }
        }
    }

    /// 登录成功后调用：关登录层、自动连接。
    func afterLogin() {
        phase = .connecting
        connectTask?.cancel()
        connectTask = Task { await connectLoop(first: true) }
    }

    func logout() {
        connectTask?.cancel()
        approvalTask?.cancel()
        client?.disconnect()
        client = nil
        messages = []
        sessions = []
        selectedSessionId = nil
        Task {
            await web?.clearCookies()
            phase = .loggedOut
        }
    }

    private func connectLoop(first: Bool) async {
        var delay: UInt64 = 2
        var isFirst = first
        while !Task.isCancelled {
            phase = isFirst ? .connecting : .reconnecting
            let snap = await web?.cookieSnapshot() ?? (header: "", names: [])
            if snap.header.isEmpty {
                phase = .loggedOut
                return
            }
            let c = MuseProtocolClient(cookieHeader: snap.header, cookieNames: snap.names)
            do {
                try await c.connect()
                client = c
                phase = .connected
                toast = nil
                startApprovalPolling()
                await refreshSessions()
                if selectedSessionId == nil { selectedSessionId = sessions.first?.id }
                await loadHistory()
                refreshAvatarNow()
                return
            } catch let e as MuseProtoError {
                if case .needsAuth = e {
                    phase = .loggedOut
                    return
                }
                if e.isCVM {
                    phase = .loggedOut
                    toast = "这个账号暂时用不了，请换个账号登录"
                    return
                }
                toast = "连接不稳，正在重试"
            } catch {
                toast = "连接不稳，正在重试"
            }
            isFirst = false
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            delay = min(delay * 2, 20)
        }
    }

    private func reconnect() {
        approvalTask?.cancel()
        client?.disconnect()
        client = nil
        connectTask?.cancel()
        connectTask = Task { await connectLoop(first: false) }
    }

    private func startApprovalPolling() {
        approvalTask?.cancel()
        approvalTask = Task {
            while !Task.isCancelled {
                if let client, phase == .connected {
                    let list = await client.pendingApprovals()
                    if list.map({ $0.id }) != approvals.map({ $0.id }) {
                        approvals = list
                    }
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func decide(_ approval: MuseApproval, allow: Bool) {
        approvals.removeAll { $0.id == approval.id }
        Task {
            do { try await client?.decideApproval(id: approval.id, allow: allow) }
            catch { toast = "操作失败，请重试" }
        }
    }

    func refreshSessions() async {
        guard let client else { return }
        if let list = try? await client.sessionList() { sessions = list }
    }

    func selectSession(_ id: String) {
        selectedSessionId = id
        Task { await loadHistory() }
    }

    func newSession() {
        Task {
            guard let client else { return }
            do {
                let id = try await client.startSession()
                await refreshSessions()
                selectedSessionId = id
                messages = []
            } catch {
                toast = "新建会话失败，请重试"
            }
        }
    }

    func loadHistory() async {
        guard let client else { return }
        if let hist = try? await client.history(sessionId: selectedSessionId, limit: 40) {
            messages = hist.map { ChatMessage(mine: $0.mine, text: $0.text) }
        }
    }

    func fetchFile(_ relPath: String) async -> Data? {
        guard let client else { return nil }
        return try? await client.fetchRaw(relPath: relPath)
    }

    func send(imageJPEG: Data? = nil) {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!t.isEmpty || imageJPEG != nil), !sending else { return }
        guard let client, phase == .connected else {
            toast = "还没连上，稍等一下"
            return
        }
        input = ""
        sending = true
        messages.append(ChatMessage(mine: true, text: t, imageData: imageJPEG))
        messages.append(ChatMessage(mine: false, text: "…"))
        let idx = messages.count - 1
        let sid = selectedSessionId
        Task {
            do {
                let final = try await client.sendChat(
                    text: t, sessionId: sid, imageJPEG: imageJPEG,
                    onDelta: { [weak self] cumulative in
                        Task { @MainActor in
                            guard let self, idx < self.messages.count else { return }
                            self.messages[idx].text = cumulative
                        }
                    },
                    onStatus: { _ in })
                if idx < messages.count { messages[idx].text = final }
                await refreshSessions()
            } catch {
                if idx < messages.count {
                    messages[idx].text = "没发出去，正在重连，好了再发一次"
                }
                reconnect()
            }
            sending = false
        }
    }

    func sendOption(_ text: String) {
        input = text
        send()
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var web = WebHolder()
    @StateObject private var avatar = AvatarStore()
    @StateObject private var chat = ChatModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if chat.phase == .loggedOut {
                LoginView(web: web, avatar: avatar, chat: chat)
            } else {
                ChatView(web: web, avatar: avatar, chat: chat)
            }
        }
        .onAppear {
            chat.web = web
            chat.avatar = avatar
            chat.start()
        }
        .onChange(of: scenePhase) { p in
            if p == .active { chat.refreshAvatarNow() }
        }
    }
}

// MARK: - 原生登录页
struct LoginView: View {
    let web: WebHolder
    @ObservedObject var avatar: AvatarStore
    @ObservedObject var chat: ChatModel
    @State private var showWeb = false
    @State private var checking = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            AvatarCircle(image: avatar.image, size: 120)
                .shadow(color: .black.opacity(0.15), radius: 16, y: 6)
            Text(avatar.name)
                .font(.system(size: 28, weight: .bold))
                .padding(.top, 18)
            Text("登录后就可以聊天了")
                .font(.subheadline).foregroundColor(.secondary)
                .padding(.top, 6)
            Spacer()
            Button {
                showWeb = true
            } label: {
                Text("登录")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color.primary)
                    .foregroundColor(Color(.systemBackground))
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .fullScreenCover(isPresented: $showWeb) {
            ZStack(alignment: .topLeading) {
                WebViewRepresentable(webView: web.webView)
                    .ignoresSafeArea(edges: .bottom)
                Button {
                    showWeb = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(.leading, 16).padding(.top, 8)
            }
            .task { await pollLogin() }
        }
    }

    /// 登录成功自动关闭、自动连接：轮询验登录态，不用再点任何地方。
    private func pollLogin() async {
        while showWeb && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard showWeb, !checking else { continue }
            checking = true
            let snap = await web.cookieSnapshot()
            if !snap.header.isEmpty {
                let c = MuseProtocolClient(cookieHeader: snap.header, cookieNames: snap.names)
                if (try? await c.authCheck()) != nil {
                    checking = false
                    showWeb = false
                    chat.afterLogin()
                    return
                }
            }
            checking = false
        }
    }
}

struct AvatarCircle: View {
    let image: UIImage?
    var size: CGFloat = 110
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(
                colors: [Color.pink.opacity(0.55), Color.purple.opacity(0.55)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            if let image {
                Image(uiImage: image)
                    .resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.42))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Color.white, lineWidth: 3))
    }
}

// MARK: - 聊天界面（全屏，头像悬浮固定）
struct ChatView: View {
    let web: WebHolder
    @ObservedObject var avatar: AvatarStore
    @ObservedObject var chat: ChatModel
    @State private var drawerOpen = false
    @State private var pickedItem: PhotosPickerItem? = nil
    @State private var pendingImage: Data? = nil
    @StateObject private var dictation = Dictation()
    @State private var presentedApproval: MuseApproval? = nil
    @FocusState private var inputFocused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            // 隐藏网页层保活（头像同步用），不露痕迹、不挡触摸
            WebViewRepresentable(webView: web.webView)
                .frame(width: 390, height: 700)
                .opacity(0.001)
                .allowsHitTesting(false)

            messageList

            // 悬浮大头像：固定大小、不占布局，消息从其下方穿过
            VStack(spacing: 4) {
                AvatarCircle(image: avatar.image, size: 110)
                    .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
                HStack(spacing: 5) {
                    Text(avatar.name).font(.system(size: 15, weight: .semibold))
                    Circle()
                        .fill(chat.phase == .connected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(chat.statusText).font(.caption).foregroundColor(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .padding(.top, 6)

            // 左上会话、右上新会话（都是真能用的）
            HStack {
                floatingButton("line.3.horizontal") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        drawerOpen = true
                    }
                    Task { await chat.refreshSessions() }
                }
                Spacer()
                floatingButton("square.and.pencil") { chat.newSession() }
            }
            .padding(.horizontal, 14).padding(.top, 10)

            if drawerOpen { drawer }
        }
        .background(Color(.systemBackground))
        .safeAreaInset(edge: .bottom) { inputBar }
        .overlay(alignment: .bottom) {
            if let toast = chat.toast {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 84)
            }
        }
        .onChange(of: chat.approvals.map { $0.id }) { _ in
            if presentedApproval == nil { presentedApproval = chat.approvals.first }
        }
        .sheet(item: $presentedApproval) { approval in
            VStack(spacing: 16) {
                Image(systemName: "hand.raised.fill")
                    .font(.largeTitle).foregroundColor(.orange)
                Text(approval.title).font(.headline)
                    .multilineTextAlignment(.center)
                if !approval.detail.isEmpty {
                    Text(approval.detail).font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 14) {
                    Button("拒绝") { chat.decide(approval, allow: false); presentedApproval = nil }
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(Capsule())
                    Button("允许") { chat.decide(approval, allow: true); presentedApproval = nil }
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color.primary)
                        .foregroundColor(Color(.systemBackground))
                        .clipShape(Capsule())
                }
            }
            .padding(24)
            .presentationDetents([.medium])
            .interactiveDismissDisabled()
        }
        .onChange(of: pickedItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    pendingImage = img.jpegData(compressionQuality: 0.72)
                }
                pickedItem = nil
            }
        }
        .onAppear {
            dictation.onText = { text in chat.input = text }
        }
    }

    private func floatingButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.primary)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    Color.clear.frame(height: 168)  // 初始让位悬浮头像，滚动时消息穿到头像下
                    ForEach(chat.messages) { m in
                        MessageRow(message: m, chat: chat)
                            .id(m.id)
                    }
                    Color.clear.frame(height: 8).id("bottom")
                }
                .padding(.horizontal, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.messages.count) { _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: chat.messages.last?.text) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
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
                                .foregroundColor(.white)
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
                        .lineLimit(1...5)
                        .focused($inputFocused)
                        .padding(.vertical, 9)
                    if chat.input.trimmingCharacters(in: .whitespaces).isEmpty && pendingImage == nil {
                        Button { dictation.toggle() } label: {
                            Image(systemName: dictation.listening ? "stop.circle.fill" : "mic.fill")
                                .font(.system(size: 18))
                                .foregroundColor(dictation.listening ? .red : .secondary)
                                .padding(.bottom, 8)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 22))
                if !chat.input.trimmingCharacters(in: .whitespaces).isEmpty || pendingImage != nil {
                    Button {
                        if dictation.listening { dictation.stop() }
                        chat.send(imageJPEG: pendingImage)
                        pendingImage = nil
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(Color(.systemBackground))
                            .frame(width: 38, height: 38)
                            .background(Color.primary, in: Circle())
                    }
                    .disabled(chat.sending)
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var drawer: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        drawerOpen = false
                    }
                }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    AvatarCircle(image: avatar.image, size: 44)
                    Text(avatar.name).font(.headline)
                    Spacer()
                }
                .padding(16)
                Button {
                    chat.newSession()
                    withAnimation { drawerOpen = false }
                } label: {
                    Label("新会话", systemImage: "square.and.pencil")
                        .font(.body)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider().padding(.horizontal, 16)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(chat.sessions) { sess in
                            Button {
                                chat.selectSession(sess.id)
                                withAnimation { drawerOpen = false }
                            } label: {
                                Text(sess.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12).padding(.vertical, 10)
                                    .background(chat.selectedSessionId == sess.id
                                                ? Color(.secondarySystemBackground)
                                                : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .foregroundColor(.primary)
                        }
                    }
                    .padding(8)
                }
                Divider().padding(.horizontal, 16)
                Button(role: .destructive) {
                    withAnimation { drawerOpen = false }
                    chat.logout()
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .padding(16)
            }
            .frame(width: 300)
            .frame(maxHeight: .infinity)
            .background(Color(.systemBackground))
            .transition(.move(edge: .leading))
        }
        .ignoresSafeArea()
    }
}

// MARK: - 消息行（气泡 / Markdown / 选项按钮 / 文件图片卡片）
struct MessageRow: View {
    let message: ChatMessage
    @ObservedObject var chat: ChatModel
    @State private var shareItem: ShareItem? = nil

    var body: some View {
        HStack(alignment: .top) {
            if message.mine { Spacer(minLength: 48) }
            VStack(alignment: message.mine ? .trailing : .leading, spacing: 8) {
                if let data = message.imageData, let img = UIImage(data: data) {
                    Image(uiImage: img)
                        .resizable().scaledToFit()
                        .frame(maxWidth: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    segmentView(seg)
                }
            }
            if !message.mine { Spacer(minLength: 24) }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    enum Segment {
        case text(String)
        case options([String])
        case image(String, String)   // alt, url/path
        case file(String, String)    // name, path
    }

    private var segments: [Segment] {
        var out: [Segment] = []
        var rest = message.text
        while !rest.isEmpty {
            if let s = rest.range(of: "[[muse_options]]"),
               let e = rest.range(of: "[[/muse_options]]", range: s.upperBound..<rest.endIndex) {
                let before = String(rest[..<s.lowerBound])
                out.append(contentsOf: textSegments(before))
                let body = String(rest[s.upperBound..<e.lowerBound])
                let opts = body.split(separator: "\n").compactMap { line -> String? in
                    var t = line.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("- ") { t = String(t.dropFirst(2)) }
                    return t.isEmpty ? nil : t
                }
                if !opts.isEmpty { out.append(.options(opts)) }
                rest = String(rest[e.upperBound...])
            } else {
                out.append(contentsOf: textSegments(rest))
                rest = ""
            }
        }
        return out
    }

    private func textSegments(_ raw: String) -> [Segment] {
        var out: [Segment] = []
        var text = raw
        // Markdown 图片 ![alt](url)
        while let m = text.range(of: #"!\[([^\]]*)\]\(([^)\s]+)\)"#,
                                 options: .regularExpression) {
            let before = String(text[..<m.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(before))
            }
            let inner = String(text[m])
            let alt = inner.dropFirst(2).prefix { $0 != "]" }
            let url = inner.split(separator: "(").last?.dropLast() ?? ""
            out.append(.image(String(alt), String(url)))
            text = String(text[m.upperBound...])
        }
        // sandbox:// 文件链接
        while let m = text.range(of: #"sandbox://[^\s\)\]]+"#,
                                 options: .regularExpression) {
            let before = String(text[..<m.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(before))
            }
            let link = String(text[m])
            let path = String(link.dropFirst("sandbox://".count))
            let name = (path as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension.lowercased()
            if ["jpg", "jpeg", "png", "webp", "gif"].contains(ext) {
                out.append(.image(name, path))
            } else {
                out.append(.file(name, path))
            }
            text = String(text[m.upperBound...])
        }
        let tail = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            // 整段就是一个文件名 -> 文件卡片
            let exts = ["md", "txt", "pdf", "zip", "mp3", "mp4", "mov", "docx", "xlsx", "pptx"]
            let ext = (tail as NSString).pathExtension.lowercased()
            if !tail.contains(" ") && !tail.contains("\n") && exts.contains(ext) {
                out.append(.file(tail, tail))
            } else {
                out.append(.text(tail))
            }
        }
        return out
    }

    @ViewBuilder
    private func segmentView(_ seg: Segment) -> some View {
        switch seg {
        case .text(let t):
            if message.mine {
                MarkdownText(text: t)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(.systemGray5),
                                in: RoundedRectangle(cornerRadius: 20))
            } else {
                MarkdownText(text: t)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .options(let opts):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(opts, id: \.self) { opt in
                    Button { chat.sendOption(opt) } label: {
                        Text(opt)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .overlay(RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                                .foregroundColor(.secondary))
                    }
                }
            }
        case .image(let alt, let url):
            RemoteImageView(source: url, chat: chat)
                .frame(maxWidth: 260)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .accessibilityLabel(alt)
        case .file(let name, let path):
            Button {
                Task {
                    let rel = path.hasPrefix("workspace/") ? path : "workspace/" + path
                    if let data = await chat.fetchFile(rel) {
                        let tmp = FileManager.default.temporaryDirectory
                            .appendingPathComponent(name)
                        try? data.write(to: tmp)
                        shareItem = ShareItem(url: tmp)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.fill")
                        .font(.title3).foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.subheadline).lineLimit(1)
                        Text(((name as NSString).pathExtension).uppercased())
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 16))
            }
            .foregroundColor(.primary)
        }
    }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct RemoteImageView: View {
    let source: String
    @ObservedObject var chat: ChatModel
    @State private var image: UIImage? = nil
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 160)
                    .overlay(ProgressView())
            }
        }
        .task {
            if source.hasPrefix("http"), let u = URL(string: source),
               let (d, _) = try? await URLSession.shared.data(from: u) {
                image = UIImage(data: d)
            } else {
                var rel = source
                if rel.hasPrefix("/fs/raw/") { rel = String(rel.dropFirst("/fs/raw/".count)) }
                if !rel.hasPrefix("workspace/") { rel = "workspace/" + rel }
                if let d = await chat.fetchFile(rel) { image = UIImage(data: d) }
            }
        }
    }
}

// MARK: - 轻量 Markdown（标题/粗斜体/链接/代码块/列表）
struct MarkdownText: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .textSelection(.enabled)
    }

    private enum Block { case para(String), code(String), heading(String) }
    private var blocks: [Block] {
        var out: [Block] = []
        let parts = text.components(separatedBy: "```")
        for (i, part) in parts.enumerated() {
            if i % 2 == 1 {
                var code = part
                if let nl = code.firstIndex(of: "\n") {
                    code = String(code[code.index(after: nl)...])
                }
                out.append(.code(code.trimmingCharacters(in: .newlines)))
            } else {
                for para in part.components(separatedBy: "\n\n") {
                    let t = para.trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.isEmpty { continue }
                    if t.hasPrefix("#") {
                        out.append(.heading(t.trimmingCharacters(in: CharacterSet(charactersIn: "# "))))
                    } else {
                        out.append(.para(t))
                    }
                }
            }
        }
        return out
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case .heading(let t):
            Text(inline(t)).font(.headline)
        case .code(let t):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(t).font(.system(.footnote, design: .monospaced))
                    .padding(10)
            }
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12))
        case .para(let t):
            Text(inline(t)).font(.body)
        }
    }

    private func inline(_ t: String) -> AttributedString {
        var s = t
        // 列表符号换成圆点（行内 Markdown 不处理块级列表）
        s = s.replacingOccurrences(of: "\n- ", with: "\n• ")
        if s.hasPrefix("- ") { s = "• " + String(s.dropFirst(2)) }
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}
