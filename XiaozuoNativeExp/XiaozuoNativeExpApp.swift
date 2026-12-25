// Muse v0.3.8 — 汲取主力版:键盘系统同曲线+消息区冻结不重排/头像三态光环/少重绘
// 打开自动连接、断线自动重连；浏览器/分屏/开关等第三方痕迹全部隐藏。
// 头像同步：上游叠号同款思路——从官方页面头像元素
// ([data-hatch-avatar-host] video/img) 提取画面帧，定时+回前台刷新。
import SwiftUI
import WebKit
import UIKit
import AVFoundation
import AVKit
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
    /// 头像动画优先直链 video 交 AVPlayer 无缝循环；无直链才采样完整循环 60 帧。
    /// knownURL 命中时跳过重采样，避免每分钟采样把动画卡住。
    func probeIdentity(knownURL: String = "")
        async -> (name: String, frames: [Data], url: String, isVideo: Bool, loop: Double)? {
        let js = """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        let name = '';
        const badName = /^(Meta|Hark|Hatch|Home|Chat|Settings|Profile|Account|User|Avatar|Loading|Unknown|New Chat|Log in|Sign up|设置|通用|待登录账号|已登录账号)$/i;
        const badNamePart = /分享|虚拟形象|更换头像|编辑资料|点击|按钮|查看大图|保存图片|share|button/i;
        const cleanName = (v) => {
          if (typeof v !== 'string') return '';
          let t = v.replace(/\\\\+u([0-9a-fA-F]{4})/g, (_, h) => String.fromCharCode(parseInt(h, 16)))
                   .replace(/\\"/g, '"').replace(/\\s+/g, ' ').trim();
          if (t.length < 1 || t.length > 40) return '';
          if (badName.test(t) || badNamePart.test(t) || t.includes('@') || /^https?:\\/\\//i.test(t) || /^\\d+$/.test(t)) return '';
          return t;
        };
        try {
          // 1) __next_f 里 Muse 本体名字段优先，其次通用 display_name
          const keyGroups = [
            'muse_name|museName|agent_name|agentName|assistant_name|assistantName|persona_name|personaName|hatch_name|hatchName|bot_name|botName|character_name|characterName',
            'display_name|displayName|full_name|fullName|preferred_username|nickname|nick_name'
          ];
          const nf = Array.isArray(self.__next_f) ? self.__next_f : [];
          const chunks = [];
          for (const e of nf) {
            const t = Array.isArray(e) && typeof e[1] === 'string' ? e[1]
                    : (typeof e === 'string' ? e : '');
            if (t && t.length <= 400000) chunks.push(t);
          }
          for (const keys of keyGroups) {
            const re = new RegExp('\\\\\\\\?\"(?:' + keys + ')\\\\\\\\?\"\\\\s*:\\\\s*\\\\\\\\?\"((?:[^\"\\\\\\\\]|\\\\\\\\u[0-9a-fA-F]{4}){1,60})\\\\\\\\?\"', 'g');
            for (const t of chunks) {
              let m; re.lastIndex = 0;
              while ((m = re.exec(t)) !== null) {
                const v = cleanName(m[1]);
                if (v) { name = v; break; }
              }
              if (name) break;
            }
            if (name) break;
          }
          // 2) identity/persona/agent 对象里的 name
          if (!name) {
            const re2 = /\\?"(?:identity|persona|agent|muse|assistant)\\?"\\s*:\\s*\\{[^{}]{0,300}?\\?"name\\?"\\s*:\\s*\\?"((?:[^"\\]|\\u[0-9a-fA-F]{4}){1,60})\\?"/g;
            for (const t of chunks) {
              let m; re2.lastIndex = 0;
              while ((m = re2.exec(t)) !== null) {
                const v = cleanName(m[1]);
                if (v) { name = v; break; }
              }
              if (name) break;
            }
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
        const candidates = [];
        for (const sel of sels) {
          for (const el of document.querySelectorAll(sel)) {
            if (el.closest && el.closest('.landing-rebus-avatar-slot')) continue;
            const r = el.getBoundingClientRect();
            if (r.width > 520) continue;
            if (!candidates.includes(el)) candidates.push(el);
          }
        }
        // 优先 video（动画），且多段 video 逐个试
        candidates.sort((a, b) => (b.tagName === 'VIDEO') - (a.tagName === 'VIDEO'));
        // 3) 头像 host 及其祖先的属性/附近短文本（官方顶部名字就在头像旁）
        if (!name) {
          outer: for (const el of candidates.slice(0, 4)) {
            let node = el;
            for (let depth = 0; node && depth < 5; depth++, node = node.parentElement) {
              for (const attr of ['data-name', 'data-display-name', 'aria-label', 'title', 'alt']) {
                const v = cleanName(node.getAttribute && node.getAttribute(attr) || '');
                if (v && !/avatar|profile|photo|image|picture/i.test(v)) { name = v; break outer; }
              }
              if (depth >= 1 && depth <= 3) {
                for (const kid of node.querySelectorAll(':scope > *')) {
                  if (kid.contains(el) || kid.querySelector('video,img')) continue;
                  const v = cleanName(kid.textContent || '');
                  if (v && v.length <= 24 && !/[。！？.!?，,；;：:]/.test(v)) { name = v; break outer; }
                }
              }
            }
          }
        }
        // 4) 页面标题（如「名字 · Muse」）
        if (!name && document.title) {
          const parts = document.title.split(/[·|—–-]/).map(x => cleanName(x)).filter(Boolean);
          const cand = parts.find(x => !/^Muse$/i.test(x));
          if (cand && cand.length <= 24) name = cand;
        }

        const drawFrame = (el) => {
          const sw = el.tagName === 'VIDEO' ? el.videoWidth : el.naturalWidth;
          const sh = el.tagName === 'VIDEO' ? el.videoHeight : el.naturalHeight;
          const size = 280;
          const c = document.createElement('canvas');
          c.width = size; c.height = size;
          const ctx = c.getContext('2d');
          const side = Math.min(sw, sh);
          ctx.drawImage(el, (sw - side) / 2, (sh - side) / 2, side, side, 0, 0, size, size);
          const sig = ctx.getImageData(60, 60, 120, 120).data;
          let sum = 0;
          for (let i = 0; i < sig.length; i += 16) sum += sig[i] + sig[i + 1] * 2 + sig[i + 2] * 3;
          return {url: c.toDataURL('image/jpeg', 0.78), sum};
        };
        for (const el of candidates) {
          const src = el.currentSrc || el.src || el.poster || '';
          const httpSrc = src.startsWith('http') ? src : '';
          try {
            if (el.tagName === 'VIDEO') {
              // 同一个头像已同步过：不重采样，直接报缓存命中
              if (knownURL && src && src === knownURL) {
                return JSON.stringify({name, frames: [], url: src, animated: true,
                                       video: /^https?:/i.test(src), cached: true});
              }
              // 直链可播视频优先：原生播放器无缝循环，最顺滑
              if (httpSrc && /\\.(mp4|mov|m4v)([?#]|$)/i.test(httpSrc)) {
                const d = (isFinite(el.duration) && el.duration > 0.5) ? el.duration : 5;
                return JSON.stringify({name, frames: [], url: httpSrc, animated: true,
                                       video: true, loop: d});
              }
              el.muted = true; el.playsInline = true; el.loop = true;
              el.style.visibility = 'visible'; el.style.opacity = '1';
              try { await el.play(); } catch (_) {}
              const t0 = el.currentTime;
              for (let i = 0; i < 20 && el.currentTime - t0 < 0.15; i++) {
                try { await el.play(); } catch (_) {}
                await sleep(120);
              }
              if (el.readyState < 2 || el.videoWidth < 24) continue;
              // 采样完整一个循环 60 帧：能 seek 就按时间点精确取帧，
              // 帧间隔均匀、首尾相接，循环无停顿无跳帧
              const dur = (isFinite(el.duration) && el.duration > 0.5) ? el.duration : 5;
              const N = 60;
              const frames = []; const sums = [];
              if (isFinite(el.duration) && el.duration > 0.5) {
                try { el.pause(); } catch (_) {}
                for (let i = 0; i < N; i++) {
                  const t = (i / N) * dur;
                  await new Promise(res => {
                    let done = false;
                    const fin = () => { if (!done) { done = true; res(); } };
                    el.addEventListener('seeked', fin, {once: true});
                    try { el.currentTime = t; } catch (_) { fin(); }
                    setTimeout(fin, 260);
                  });
                  const f = drawFrame(el);
                  frames.push(f.url); sums.push(f.sum);
                }
                try { el.currentTime = 0; await el.play(); } catch (_) {}
              } else {
                for (let i = 0; i < N; i++) {
                  const f = drawFrame(el);
                  frames.push(f.url); sums.push(f.sum);
                  await sleep(Math.round(dur * 1000 / N));
                }
              }
              const spread = Math.max(...sums) - Math.min(...sums);
              const distinct = new Set(sums).size;
              if (spread > 500 && distinct >= 8) {
                return JSON.stringify({name, frames, url: src, animated: true, loop: dur});
              }
              continue;
            }
            if (el.complete && el.naturalWidth >= 24) {
              const f = drawFrame(el);
              return JSON.stringify({name, frames: [f.url], url: httpSrc, animated: false});
            }
          } catch (_) {
            if (httpSrc) return JSON.stringify({name, frames: [], url: httpSrc, animated: false, video: /\\.(mp4|mov|webm)(\\?|$)/i.test(httpSrc)});
          }
        }
        return JSON.stringify({name, frames: [], url: '', animated: false});
        """
        guard let result = try? await webView.callAsyncJavaScript(
                js, arguments: ["knownURL": knownURL], in: nil, contentWorld: .page),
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
        let loop = (obj["loop"] as? NSNumber)?.doubleValue ?? 0
        return (name, frames, url, (obj["video"] as? Bool) ?? false, loop)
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
    @Published var videoURL: URL? = nil
    @Published var name: String = "Muse"
    private var lastKey = ""
    private var lastSrc = ""
    private let cacheURL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("avatar.png")
    private let videoCacheURL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("avatar.mp4")

    /// 名字合理性门：分享按钮文案（「分享这个虚拟形象」等）不是名字，拒绝。
    static func isPlausibleName(_ n: String) -> Bool {
        let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count > 40 { return false }
        let bad = ["分享", "虚拟形象", "更换头像", "编辑资料", "点击", "按钮",
                   "查看大图", "保存图片", "设置", "通用"]
        return !bad.contains { t.contains($0) }
    }

    init() {
        // 旧缓存可能存了错名（如分享按钮文案），全部弃用换 V3
        UserDefaults.standard.removeObject(forKey: "avatarName")
        UserDefaults.standard.removeObject(forKey: "avatarNameV2")
        if let d = try? Data(contentsOf: cacheURL), let img = UIImage(data: d) {
            image = img
        }
        // 上次下载的官方动态头像本地文件：重启立刻真动画，不等探针
        if FileManager.default.fileExists(atPath: videoCacheURL.path) {
            videoURL = videoCacheURL
            lastSrc = UserDefaults.standard.string(forKey: "avatarVideoSrc") ?? ""
        }
        if let n = UserDefaults.standard.string(forKey: "avatarNameV3"),
           Self.isPlausibleName(n) {
            name = n
        }
    }

    func clearCache() {
        image = nil
        videoURL = nil
        name = "Muse"
        lastKey = ""
        lastSrc = ""
        try? FileManager.default.removeItem(at: cacheURL)
        try? FileManager.default.removeItem(at: videoCacheURL)
        UserDefaults.standard.removeObject(forKey: "avatarNameV3")
        UserDefaults.standard.removeObject(forKey: "avatarVideoSrc")
    }

    /// 协议侧（session/list 等）提取到的名字，与页面探针同一同步周期更新。
    func applyProtocolName(_ n: String) {
        let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausibleName(t), t != name else { return }
        name = t
        UserDefaults.standard.set(t, forKey: "avatarNameV3")
    }

    func refresh(from web: WebHolder) async {
        guard let probe = await web.probeIdentity(knownURL: lastSrc) else { return }
        if Self.isPlausibleName(probe.name), probe.name != name {
            name = probe.name
            UserDefaults.standard.set(probe.name, forKey: "avatarNameV3")
        }
        if probe.isVideo, let u = URL(string: probe.url) {
            // 带登录态下载到本地再播：直链需 Cookie/blob 时远程播会静图，
            // 本地文件 AVPlayerLooper 无缝循环且重启即动。
            if probe.url != lastSrc
                || !FileManager.default.fileExists(atPath: videoCacheURL.path) {
                var req = URLRequest(url: u)
                let snap = await web.cookieSnapshot()
                if !snap.header.isEmpty,
                   (u.host ?? "").hasSuffix("muse.ai") {
                    req.setValue(snap.header, forHTTPHeaderField: "Cookie")
                }
                if let (d, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   d.count > 10_000,
                   d.range(of: Data("ftyp".utf8)) != nil {
                    try? d.write(to: videoCacheURL, options: .atomic)
                    UserDefaults.standard.set(probe.url, forKey: "avatarVideoSrc")
                    videoURL = videoCacheURL
                    lastSrc = probe.url
                    return
                }
                // 下载失败才退远程直链试播，不静图冒充
                if videoURL != u { videoURL = u }
            } else if videoURL != videoCacheURL {
                videoURL = videoCacheURL
            }
            lastSrc = probe.url
            return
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
        if !probe.url.isEmpty { lastSrc = probe.url }
        // 预解码全部帧，播放时不边解码边掉帧
        let imgs = frameData.compactMap { d -> UIImage? in
            guard let img = UIImage(data: d) else { return nil }
            let r = UIGraphicsImageRenderer(size: img.size)
            return r.image { _ in img.draw(at: .zero) }
        }
        guard !imgs.isEmpty else { return }
        if imgs.count > 1, Set(frameData.map { $0.count }).count >= 4 {
            // 60 帧完整循环，时长按原视频一个 loop，首尾相接无停顿
            let dur = probe.loop > 0.5 ? probe.loop : Double(imgs.count) / 12.0
            image = UIImage.animatedImage(with: imgs, duration: dur)
            videoURL = nil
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
    var date: Date? = nil
    var failed: Bool = false
    var retryText: String? = nil
    var retryImage: Data? = nil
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
    /// 头像下任务提示（思考中/生成图片中…），无任务为 nil，不显示已连接。
    @Published var taskText: String? = nil
    /// 连接提示只在连接中/失败且持续一会儿后才露面（原生风），正常不显示。
    @Published var showConnHint = false
    /// 最近一次连接/发送错误（脱敏，只含状态码/错误类型），设置页诊断可看。
    @Published var lastError: String? = nil
    @Published var connFailureCount = 0
    private var connHintTask: Task<Void, Never>? = nil
    private var connFailures = 0
    @Published var spaces: [MuseSpaceInfo] = []
    @Published var spacesLoaded = false
    private var historyLimit = 40
    var web: WebHolder? = nil
    var avatar: AvatarStore? = nil
    private var client: MuseProtocolClient? = nil
    private var connectTask: Task<Void, Never>? = nil
    private var approvalTask: Task<Void, Never>? = nil
    private var started = false

    /// 诊断串脱敏：抹掉 token/cookie 类参数值，只留状态码与错误类型。
    static func sanitizeDiag(_ raw: String) -> String {
        var t = raw
        for key in ["auth_token", "notary_token", "token", "cookie"] {
            t = t.replacingOccurrences(
                of: "(?i)\(key)=[^&\\s,)]+", with: "\(key)=***",
                options: .regularExpression)
        }
        return String(t.prefix(240))
    }

    var statusText: String {
        switch phase {
        case .connected: return "已连接"
        case .connecting, .checking: return "正在连接…"
        case .reconnecting: return "连接失败，正在重试"
        case .loggedOut: return "未登录"
        }
    }

    /// 头像下小提示：任务优先，其次连接异常；都正常时 nil（什么都不显示）。
    var hintText: String? {
        if !approvals.isEmpty { return "等待审批" }
        if let taskText { return taskText }
        if showConnHint && phase != .connected && phase != .loggedOut {
            return statusText
        }
        return nil
    }

    private func armConnHint() {
        connHintTask?.cancel()
        // 首次连接 1.5 秒内连上就不露面；失败过就立刻显示重试提示
        if connFailures > 0 { showConnHint = true; return }
        connHintTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled, phase != .connected { showConnHint = true }
        }
    }

    /// 活动码/工具名 -> 中文任务提示（活动码分类与上游一致）
    static func taskLabel(for code: String) -> String? {
        let c = code.lowercased()
        if c.hasPrefix("tool:") {
            let tool = String(c.dropFirst(5))
            return toolLabel(tool)
        }
        if ["", "idle", "ready", "done", "completed", "finished", "stopped",
            "available", "standby", "online", "sleeping",
            "waiting_for_user", "waiting_input"].contains(c) { return nil }
        if c.contains("approv") || c.contains("permission") || c.contains("consent")
            || c.contains("confirm") || c.contains("requires_action") {
            return "等待审批"
        }
        if c.contains("image") || c.contains("picture") || c.contains("photo") {
            return "生成图片中"
        }
        if c.contains("video") { return "生成视频中" }
        if c.contains("search") || c.contains("browse") || c.contains("web") {
            return "搜索中"
        }
        if c.contains("respond") || c.contains("reply") || c.contains("stream")
            || c.contains("generating_text") || c.contains("writing") {
            return "正在回复"
        }
        if c.contains("think") || c.contains("reason") || c.contains("planning") {
            return "思考中"
        }
        if c.contains("subagent") { return "工作中" }
        if c.contains("tool") || c.contains("execut") || c.contains("running") {
            return "工作中"
        }
        if c.contains("error") || c.contains("failed") { return nil }
        return "工作中"
    }

    static func toolLabel(_ tool: String) -> String {
        let t = tool.lowercased()
        if t.contains("image") || t.contains("avatar") || t.contains("picture")
            || t.contains("photo") || t.contains("media") && t.contains("generat") {
            return "生成图片中"
        }
        if t.contains("video") { return "生成视频中" }
        if t.contains("search") { return "搜索中" }
        if t.contains("browser") || t.contains("browse") || t.contains("web")
            || t.contains("fetch") || t.contains("url") { return "浏览网页中" }
        if t.contains("exec") || t.contains("shell") || t.contains("command")
            || t.contains("terminal") || t.contains("bash") { return "执行命令中" }
        if t.contains("read") || t.contains("open") || t.contains("list")
            || t.contains("cat") { return "读取文件中" }
        if t.contains("write") || t.contains("edit") || t.contains("create")
            || t.contains("save") { return "写入文件中" }
        if t.contains("subagent") || t.contains("spawn") || t.contains("delegate") {
            return "工作中"
        }
        return "工作中"
    }

    private func handleStatusCode(_ code: String) {
        taskText = Self.taskLabel(for: code)
    }

    /// 常驻订阅事件：不在发送中也能显示后台任务状态。
    private func handlePersistentEvent(_ ev: [String: Any]) {
        let name = ((ev["event"] as? String) ?? (ev["event_name"] as? String) ?? "")
            .lowercased()
        let payload = ev["payload"] as? [String: Any]
        let lane = (ev["stream_lane"] as? String) ?? (payload?["stream_lane"] as? String)
        if lane == "subagent" { return }
        if name == "agent.status" {
            handleStatusCode(MuseProtocolClient.activityCode(payload))
        } else if name.hasPrefix("tool.") || name == "message.tool" {
            let terminal = ["result", "done", "complete", "finish", "end",
                            "error", "fail", "cancel"].contains { name.contains($0) }
            if !terminal {
                taskText = Self.toolLabel(MuseProtocolClient.toolName(ev, payload))
            }
        } else if name == "delta.text_append" {
            if taskText == nil || taskText == "思考中" { taskText = "正在回复" }
        } else if name == "delta.message_done" || name == "message.assistant" {
            if !sending { taskText = nil }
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
        avatar?.clearCache()  // 换号：清旧名字/头像缓存，重新同步当前账号
        connFailures = 0; connFailureCount = 0
        showConnHint = false
        taskText = nil
        phase = .connecting
        connectTask?.cancel()
        connectTask = Task { await connectLoop(first: true) }
    }

    func logout() {
        avatar?.clearCache()
        taskText = nil
        showConnHint = false
        connFailures = 0; connFailureCount = 0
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
            armConnHint()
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
                connFailures = 0; connFailureCount = 0
                showConnHint = false
                connHintTask?.cancel()
                toast = nil
                c.persistentEventHandler = { [weak self] ev in
                    Task { @MainActor in self?.handlePersistentEvent(ev) }
                }
                c.onDisconnect = { [weak self] in
                    Task { @MainActor in self?.handleDrop() }
                }
                // 连接后常驻订阅：状态事件与保活都靠它，不用等发消息
                try? await c.subscribe(sessionId: selectedSessionId)
                startApprovalPolling()
                await refreshSessions()
                if selectedSessionId == nil { selectedSessionId = sessions.first?.id }
                await loadHistory()
                refreshAvatarNow()
                return
            } catch let e as MuseProtoError {
                lastError = Self.sanitizeDiag(e.localizedDescription)
                if case .needsAuth = e {
                    phase = .loggedOut
                    return
                }
                if e.isCVM {
                    phase = .loggedOut
                    toast = "这个账号暂时用不了，请换个账号登录"
                    return
                }
                connFailures += 1; connFailureCount = connFailures
                showConnHint = true
            } catch {
                lastError = Self.sanitizeDiag(error.localizedDescription)
                connFailures += 1; connFailureCount = connFailures
                showConnHint = true
            }
            isFirst = false
            let jitter = UInt64.random(in: 0...800_000_000)
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000 + jitter)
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

    /// WS 真断开：静默重连，不弹窗不刷屏；提示只在头像下小字。
    private func handleDrop() {
        guard phase == .connected || phase == .connecting else { return }
        connFailures += 1; connFailureCount = connFailures
        reconnect()
    }

    /// 回前台：连接标志还在就不动它（ping 无 pong 不等于断开，别自己掐）；
    /// 已在重连中才立刻再试，不等退避。
    func foregroundCheck() {
        refreshAvatarNow()
        if phase == .connected, let client, client.connected { return }
        if phase == .reconnecting || phase == .connected { reconnect() }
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
                try? await Task.sleep(nanoseconds: 10_000_000_000)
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
        if let list = try? await client.sessionList() {
            sessions = list
            if let n = client.agentDisplayName { avatar?.applyProtocolName(n) }
        }
    }

    func selectSession(_ id: String) {
        historyLimit = 40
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
        if let hist = try? await client.history(sessionId: selectedSessionId,
                                                limit: historyLimit) {
            messages = hist.map { ChatMessage(mine: $0.mine, text: $0.text, date: $0.date) }
        }
    }

    /// 下拉加载更早历史：扩大窗口重拉（协议只有 limit）
    func loadEarlier() async {
        guard historyLimit < 400 else { return }
        historyLimit = min(historyLimit * 2, 400)
        await loadHistory()
    }

    func loadSpaces() async {
        guard let client else { spacesLoaded = true; return }
        spaces = await client.spacesList()
        spacesLoaded = true
    }

    var activityText: String { hintText ?? "" }

    /// 重置账号：只清本机登录态与缓存，不删服务器账号
    func resetAccount() {
        avatar?.clearCache()
        logout()
    }

    func clearLocalCache() {
        avatar?.clearCache()
        toast = "缓存已清除"
        refreshAvatarNow()
    }

    func checkUpdate() {
        Task {
            let cur = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            guard let u = URL(string: "https://raw.githubusercontent.com/wangngwang192-2026/xiaozuo-native-exp/main/project.yml"),
                  let (d, _) = try? await URLSession.shared.data(from: u),
                  let text = String(data: d, encoding: .utf8) else {
                toast = "检查更新失败，稍后再试"
                return
            }
            var latest = ""
            for line in text.split(whereSeparator: \.isNewline) where line.contains("MARKETING_VERSION") {
                latest = line.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
            }
            toast = (!latest.isEmpty && latest != cur)
                ? "有新版本 \(latest)，当前 \(cur)" : "已是最新版本 \(cur)"
        }
    }

    func fetchFile(_ relPath: String) async -> Data? {
        guard let client else { return nil }
        return try? await client.fetchRaw(relPath: relPath)
    }

    /// 媒体源 -> 本地文件（缓存）：http 直下、data 解码、其余经 /fs/raw/ 拉取。
    func mediaFile(source: String, name: String) async -> URL? {
        var src = source.trimmingCharacters(in: .whitespaces)
        if src.hasPrefix("sandbox://") { src = String(src.dropFirst("sandbox://".count)) }
        let ext = (name as NSString).pathExtension.isEmpty
            ? ((src.split(separator: "?").first.map(String.init) ?? src) as NSString).pathExtension
            : (name as NSString).pathExtension
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = String(abs(src.hashValue), radix: 16)
        let file = dir.appendingPathComponent(ext.isEmpty ? key : "\(key).\(ext)")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let data: Data?
        if src.hasPrefix("data:"), let comma = src.firstIndex(of: ",") {
            data = Data(base64Encoded: String(src[src.index(after: comma)...]))
        } else if src.hasPrefix("http"), let u = URL(string: src) {
            data = try? await URLSession.shared.data(from: u).0
        } else {
            var rel = src
            if let r = rel.range(of: "/fs/raw/") { rel = String(rel[r.upperBound...]) }
            if let r = rel.range(of: "/media/raw/") { rel = String(rel[r.upperBound...]) }
            if rel.hasPrefix("/home/hatch/") { rel = String(rel.dropFirst("/home/hatch/".count)) }
            if rel.hasPrefix("/") { rel = String(rel.dropFirst()) }
            if !rel.hasPrefix("workspace/") { rel = "workspace/" + rel }
            data = await fetchFile(rel)
        }
        guard let data, !data.isEmpty else { return nil }
        try? data.write(to: file)
        return file
    }

    /// 发送前确保连接真通：没连上就触发重连并等它连上（最多约 25 秒）。
    private func ensureConnected() async -> MuseProtocolClient? {
        if phase == .connected, let client, client.connected { return client }
        if phase == .loggedOut { return nil }
        if phase != .connecting && phase != .reconnecting { reconnect() }
        for _ in 0..<80 {
            if phase == .connected, let client, client.connected { return client }
            if phase == .loggedOut { return nil }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return (phase == .connected) ? client : nil
    }

    func send(imageJPEG: Data? = nil) {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!t.isEmpty || imageJPEG != nil), !sending else { return }
        if phase == .loggedOut {
            toast = "还没登录，先登录一下"
            return
        }
        input = ""
        sending = true
        taskText = "思考中"
        messages.append(ChatMessage(mine: true, text: t, imageData: imageJPEG, date: Date()))
        messages.append(ChatMessage(mine: false, text: "…"))
        let idx = messages.count - 1
        let sid = selectedSessionId
        Task {
            var gotDelta = false
            var lastErr: Error? = nil
            // 最多两轮：首发失败且还没收到任何回复增量时，重连后自动重发一次
            for attempt in 0..<2 {
                guard let client = await ensureConnected() else {
                    lastErr = MuseProtoError.fallback("连接失败，正在重试")
                    break
                }
                do {
                    let final = try await client.sendChat(
                        text: t, sessionId: sid, imageJPEG: imageJPEG,
                        onDelta: { [weak self] cumulative in
                            Task { @MainActor in
                                gotDelta = true
                                guard let self, idx < self.messages.count else { return }
                                self.messages[idx].text = cumulative
                            }
                        },
                        onStatus: { [weak self] code in
                            Task { @MainActor in self?.handleStatusCode(code) }
                        })
                    if idx < messages.count { messages[idx].text = final }
                    lastError = nil
                    await refreshSessions()
                    lastErr = nil
                    break
                } catch {
                    lastErr = error
                    lastError = Self.sanitizeDiag(
                        client.lastDiagnostic ?? error.localizedDescription)
                    if gotDelta || attempt == 1 { break }
                    // 连接可能已死：拆掉重连，下一轮 ensureConnected 等新连接
                    taskText = "正在连接…"
                    reconnect()
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
            }
            if let lastErr {
                _ = lastErr
                if idx < messages.count, !gotDelta {
                    messages[idx].text = "没发出去"
                    messages[idx].failed = true
                    messages[idx].retryText = t
                    messages[idx].retryImage = imageJPEG
                }
                if let client, !client.connected { handleDrop() }
            }
            sending = false
            taskText = nil
        }
    }

    func sendOption(_ text: String) {
        input = text
        send()
    }

    func retry(_ message: ChatMessage) {
        messages.removeAll { $0.id == message.id }
        input = message.retryText ?? ""
        send(imageJPEG: message.retryImage)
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
            if p == .active { chat.foregroundCheck() }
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

struct AvatarVideoView: UIViewRepresentable {
    let url: URL
    var onFail: (() -> Void)? = nil

    final class PlayerUIView: UIView {
        let playerLayer = AVPlayerLayer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspectFill
            layer.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            playerLayer.frame = bounds
        }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        context.coordinator.attach(url: url, to: v, onFail: onFail)
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.attach(url: url, to: uiView, onFail: onFail)
        } else if context.coordinator.player?.timeControlStatus == .paused {
            context.coordinator.player?.play()
        }
    }
    static func dismantleUIView(_ uiView: PlayerUIView, coordinator: Coordinator) {
        coordinator.teardown()
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var url: URL? = nil
        var player: AVQueuePlayer? = nil
        private var looper: AVPlayerLooper? = nil
        private var statusObs: NSKeyValueObservation? = nil

        func attach(url: URL, to view: PlayerUIView, onFail: (() -> Void)?) {
            teardown()
            self.url = url
            let item = AVPlayerItem(url: url)
            item.preferredForwardBufferDuration = 2
            let q = AVQueuePlayer()
            q.isMuted = true
            q.actionAtItemEnd = .advance
            // AVPlayerLooper 模板项无缝循环，首尾不黑不卡
            looper = AVPlayerLooper(player: q, templateItem: item)
            player = q
            view.playerLayer.player = q
            statusObs = item.observe(\.status, options: [.new]) { it, _ in
                if it.status == .failed {
                    DispatchQueue.main.async { onFail?() }
                }
            }
            q.play()
        }
        func teardown() {
            statusObs?.invalidate(); statusObs = nil
            looper = nil
            player?.pause()
            player = nil
            url = nil
        }
    }
}

struct AvatarCircle: View {
    let image: UIImage?
    var videoURL: URL? = nil
    var size: CGFloat = 110
    @State private var videoFailed = false
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(
                colors: [Color.pink.opacity(0.55), Color.purple.opacity(0.55)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            if let videoURL, !videoFailed {
                AvatarVideoView(url: videoURL) { videoFailed = true }
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if let image {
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
        .onChange(of: videoURL) { _ in videoFailed = false }
    }
}

// MARK: - 聊天界面（全屏，头像悬浮固定，透明 dock）
enum AppTab: String, CaseIterable {
    case chat = "聊天", spaces = "空间", feed = "动态", ideas = "想法", goals = "目标"
    var icon: String { icon(selected: true) }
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

struct BottomMarkerKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// ignoresSafeArea(.all) 后 geo.safeAreaInsets.top 不可靠(接近0)，
/// 直接读 key window 真实安全区，兜底灵动岛机型 59。
func windowTopInset(_ geo: GeometryProxy) -> CGFloat {
    let win = UIApplication.shared.connectedScenes
        .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    return max(geo.safeAreaInsets.top, win?.safeAreaInsets.top ?? 0, 59)
}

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
    @State private var lastKbTarget: CGFloat = -1
    @State private var atBottom = true
    @State private var wasAtBottomBeforeKeyboard = true
    @FocusState private var inputFocused: Bool
    @Namespace private var dockNS

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                WebViewRepresentable(webView: web.webView)
                    .frame(width: 390, height: 700)
                    .opacity(0.001)
                    .allowsHitTesting(false)

                if tab == .chat {
                    // 主力版汲取：消息区尺寸冻结不随键盘逐帧重排(防压扁/重影)，
                    // 只动底部留白，输入框贴键盘，头像悬浮不动。
                    messageList(geo: geo)
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    tabPage(geo: geo)
                }

                // 悬浮大头像：锚定顶部安全区，键盘开合纹丝不动
                if tab == .chat {
                    VStack(spacing: 4) {
                        // 主力版三态汲取：待机/倾听/说话。实验版头像是账号本人
                        // 同步的，不套主力版固定三段视频(那是另一个人)，用状态
                        // 光环切换：倾听=聚焦或听写青圈，说话干活=橙圈呼吸。
                        AvatarCircle(image: avatar.image, videoURL: avatar.videoURL, size: 140)
                            .overlay(
                                Circle().stroke(
                                    chat.sending ? Color.orange.opacity(0.85)
                                    : (inputFocused || dictation.listening)
                                        ? Color.cyan.opacity(0.85)
                                        : Color.white.opacity(0.9),
                                    lineWidth: (chat.sending || inputFocused
                                                || dictation.listening) ? 3 : 2))
                            .scaleEffect(chat.sending ? 1.03 : 1.0)
                            .animation(chat.sending
                                       ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                                       : .default, value: chat.sending)
                            .animation(.easeInOut(duration: 0.25),
                                       value: inputFocused || dictation.listening)
                            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
                            .onTapGesture { showSettings = true }
                        Text(avatar.name).font(.system(size: 15, weight: .semibold))
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                        if let hint = chat.hintText {
                            HStack(spacing: 6) {
                                Circle().fill(Color.orange).frame(width: 7, height: 7)
                                    .opacity(0.9)
                                Text(hint).font(.caption).foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                        }
                    }
                    .padding(.top, windowTopInset(geo) + 8)
                    .zIndex(5)
                }

                HStack {
                    floatingButton("line.3.horizontal") {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            drawerOpen = true
                        }
                        Task { await chat.refreshSessions() }
                    }
                    Spacer()
                    if tab == .chat {
                        floatingButton("square.and.pencil") { chat.newSession() }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, windowTopInset(geo) + 8)
                .zIndex(6)

                // 底部：输入框 + 透明 dock，整体随键盘丝滑上移
                VStack(spacing: 8) {
                    if tab == .chat { inputBar }
                    if kbHeight < 10 { dockBar }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, kbHeight > 10
                         ? kbHeight + 6
                         : max(geo.safeAreaInsets.bottom - 6, 6))
                .zIndex(7)

                if tab == .chat && !atBottom {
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

                drawer(geo: geo).zIndex(10)
            }
            .background(Color(.systemBackground))
        }
        .ignoresSafeArea(.all)
        .overlay(alignment: .bottom) {
            if let toast = chat.toast {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, kbHeight + 150)
            }
        }
        // 主力版汲取：键盘自己的时长+系统曲线(0.38,0.7,0.125,1.0)，
        // 重复通知去重，开合镜像丝滑，不二次布局。
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { note in
            applyKeyboard(target: 0, note: note)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                    as? CGRect else { return }
            let h = max(0, UIScreen.main.bounds.height - frame.minY)
            applyKeyboard(target: h > 60 ? h : 0, note: note)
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
        .sheet(isPresented: $showSettings) {
            SettingsView(avatar: avatar, chat: chat)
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
        .onChange(of: tab) { t in
            if t == .spaces { Task { await chat.loadSpaces() } }
        }
        .onAppear { dictation.onText = { text in chat.input = text } }
    }

    private func applyKeyboard(target: CGFloat, note: Notification) {
        guard abs(target - lastKbTarget) > 0.5 else { return }
        if target > 10 && kbHeight < 10 { wasAtBottomBeforeKeyboard = atBottom }
        lastKbTarget = target
        var dur = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey]
                   as? NSNumber)?.doubleValue ?? 0.25
        if dur <= 0 { dur = 0.25 }
        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0, duration: dur)) {
            kbHeight = target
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

    // 液态玻璃 dock：超透明、细描边、柔和阴影，选中胶囊滑动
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
                    .foregroundColor(selected ? .primary : .secondary.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.primary.opacity(0.09))
                                .overlay(Capsule().stroke(
                                    Color.white.opacity(0.35), lineWidth: 0.6))
                                .matchedGeometryEffect(id: "dockPill", in: dockNS)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .opacity(0.62)
                .overlay(Capsule().fill(
                    LinearGradient(colors: [.white.opacity(0.16),
                                            .white.opacity(0.02)],
                                   startPoint: .top, endPoint: .bottom)))
                .overlay(Capsule().stroke(
                    LinearGradient(colors: [.white.opacity(0.45),
                                            .white.opacity(0.10),
                                            .black.opacity(0.06)],
                                   startPoint: .topLeading,
                                   endPoint: .bottomTrailing),
                    lineWidth: 0.7))
                .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
                .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func tabPage(geo: GeometryProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(tab.rawValue)
                    .font(.system(size: 30, weight: .bold))
                    .padding(.top, windowTopInset(geo) + 54)
                if tab == .spaces {
                    if chat.spaces.isEmpty {
                        emptyState(icon: "square.grid.2x2",
                                   text: chat.spacesLoaded ? "还没有空间" : "正在加载…")
                    } else {
                        ForEach(chat.spaces) { sp in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(sp.title).font(.headline)
                                if !sp.subtitle.isEmpty {
                                    Text(sp.subtitle).font(.subheadline)
                                        .foregroundColor(.secondary).lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                } else {
                    emptyState(icon: tab.icon, text: "这里还没有内容")
                }
                Color.clear.frame(height: 120)
            }
            .padding(.horizontal, 18)
        }
    }

    private func emptyState(icon: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 40)).foregroundColor(.secondary)
            Text(text).font(.subheadline).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 70)
    }

    private func messageList(geo: GeometryProxy) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    Color.clear.frame(height: windowTopInset(geo) + 196)
                    ForEach(Array(chat.messages.enumerated()), id: \.element.id) { i, m in
                        if let label = timeLabel(at: i) {
                            Text(label)
                                .font(.caption2).foregroundColor(.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        MessageRow(message: m, chat: chat)
                            .id(m.id)
                        if m.mine && i == chat.messages.count - 1 && !m.failed {
                            Text(chat.sending ? "发送中…" : "已发送")
                                .font(.caption2).foregroundColor(.secondary)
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
            .coordinateSpace(name: "chatScroll")
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await chat.loadEarlier() }
            .onPreferenceChange(BottomMarkerKey.self) { y in
                // 贴底判定按输入框上方可见底边，不再宽松误判
                atBottom = y <= geo.size.height - kbHeight - 84 + 90
            }
            .onChange(of: chat.messages.count) { _ in
                if atBottom {
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .onChange(of: chat.messages.last?.text) { _ in
                if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: kbHeight) { _ in
                // 键盘打开前贴底才跟随：底部留白动画期间分段同步滚底，
                // 记录跟着输入框一起弹起来；上滑看历史不强抢。
                guard wasAtBottomBeforeKeyboard else { return }
                for delay in [0.0, 0.12, 0.26, 0.42] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0,
                                                   duration: 0.25)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .scrollChatToBottom)) { _ in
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
                        .lineLimit(1...6)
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
    }

    // 会话抽屉：弹簧滑入 + 遮罩淡入 + 拖拽关闭，顶部留安全区
    private func drawer(geo: GeometryProxy) -> some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(drawerOpen ? 0.28 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(drawerOpen)
                .onTapGesture { closeDrawer() }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    AvatarCircle(image: avatar.image, videoURL: avatar.videoURL, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(avatar.name).font(.headline)
                        Text(chat.statusText).font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 18)).foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, geo.safeAreaInsets.top + 14)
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
                                                .font(.caption2).foregroundColor(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if sess.unread > 0 {
                                        Text("\(sess.unread)")
                                            .font(.caption2.weight(.bold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Color.red, in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 10)
                                .background(chat.selectedSessionId == sess.id
                                            ? Color(.secondarySystemBackground) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .foregroundColor(.primary)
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
                .foregroundColor(.primary)
                .padding(.horizontal, 16).padding(.top, 14)
                Button(role: .destructive) {
                    closeDrawer()
                    chat.logout()
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .padding(16)
                .padding(.bottom, max(geo.safeAreaInsets.bottom - 8, 0))
            }
            .frame(width: 300)
            .frame(maxHeight: .infinity)
            .background(Color(.systemBackground))
            .shadow(color: .black.opacity(0.18), radius: 18, x: 4)
            .offset(x: (drawerOpen ? 0 : -330) + drawerDrag)
            .gesture(
                DragGesture()
                    .onChanged { v in
                        if drawerOpen { drawerDrag = min(0, v.translation.width) }
                    }
                    .onEnded { v in
                        if v.translation.width < -70 || v.predictedEndTranslation.width < -140 {
                            closeDrawer()
                        } else {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                drawerDrag = 0
                            }
                        }
                    })
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .allowsHitTesting(drawerOpen)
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
}

extension Notification.Name {
    static let scrollChatToBottom = Notification.Name("scrollChatToBottom")
}

// MARK: - 设置
struct SettingsView: View {
    @ObservedObject var avatar: AvatarStore
    @ObservedObject var chat: ChatModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReset = false
    @State private var confirmLogout = false

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        AvatarCircle(image: avatar.image, videoURL: avatar.videoURL, size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(avatar.name).font(.headline)
                            Text(chat.statusText).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Button { chat.refreshAvatarNow() } label: {
                        Label("重新同步头像", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button { chat.clearLocalCache() } label: {
                        Label("清除缓存", systemImage: "trash")
                    }
                    Button { chat.checkUpdate() } label: {
                        Label("检查更新", systemImage: "arrow.down.circle")
                    }
                }
                Section {
                    Button(role: .destructive) { confirmLogout = true } label: {
                        Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    Button(role: .destructive) { confirmReset = true } label: {
                        Label("重置账号", systemImage: "arrow.counterclockwise")
                    }
                } footer: {
                    Text("重置只清除这台手机上的登录状态和缓存，不会删除你的账号和聊天记录。")
                }
                Section("诊断") {
                    HStack {
                        Text("连接状态")
                        Spacer()
                        Text(chat.statusText).foregroundColor(.secondary)
                    }
                    HStack {
                        Text("连接失败次数")
                        Spacer()
                        Text("\(chat.connFailureCount)").foregroundColor(.secondary)
                    }
                    if let err = chat.lastError, !err.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最后错误")
                            Text(err).font(.caption).foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(version).foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("重置账号？", isPresented: $confirmReset,
                                titleVisibility: .visible) {
                Button("重置并回到登录页", role: .destructive) {
                    dismiss()
                    chat.resetAccount()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除本机登录状态、头像和本地缓存，回到登录页。服务器上的账号和聊天记录不会被删除。")
            }
            .confirmationDialog("退出登录？", isPresented: $confirmLogout,
                                titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    dismiss()
                    chat.logout()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

// MARK: - 消息行（气泡 / Markdown / 选项按钮 / 文件图片卡片）
/// AI 思考占位：三圆点依次缩放/透明度真动画，首个增量到达即被正文替换。
struct TypingDots: View {
    @State private var phase = 0
    @State private var timer: Timer? = nil
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(Color.secondary)
                    .frame(width: 8, height: 8)
                    .scaleEffect(phase == i ? 1.35 : 0.8)
                    .opacity(phase == i ? 1 : 0.35)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 18))
        .onAppear {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { _ in
                withAnimation(.easeInOut(duration: 0.24)) { phase = (phase + 1) % 3 }
            }
        }
        .onDisappear { timer?.invalidate(); timer = nil }
    }
}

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
                if !message.mine && message.text == "…" {
                    TypingDots()
                } else {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        segmentView(seg)
                    }
                }
                if message.failed {
                    Button { chat.retry(message) } label: {
                        Label("发送失败，点按重试", systemImage: "exclamationmark.circle.fill")
                            .font(.caption).foregroundColor(.red)
                    }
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
        case imageOptions([(label: String, source: String)])
        case media(kind: String, name: String, source: String)
        case placeholder
        case image(String, String)   // alt, url/path
        case file(String, String)    // name, path
    }

    private var segments: [Segment] {
        var out: [Segment] = []
        var rest = message.text
        while !rest.isEmpty {
            if let s = rest.range(of: "[[muse_media]]"),
               let e = rest.range(of: "[[/muse_media]]", range: s.upperBound..<rest.endIndex) {
                let before = String(rest[..<s.lowerBound])
                out.append(contentsOf: textSegments(before))
                let body = String(rest[s.upperBound..<e.lowerBound])
                for line in body.split(separator: "\n") {
                    let parts = line.split(separator: "\t", maxSplits: 2)
                    if parts.count == 3 {
                        out.append(.media(kind: String(parts[0]),
                                          name: String(parts[1]),
                                          source: String(parts[2])))
                    }
                }
                rest = String(rest[e.upperBound...])
            } else if let s = rest.range(of: "[[muse_image_options]]"),
               let e = rest.range(of: "[[/muse_image_options]]", range: s.upperBound..<rest.endIndex) {
                let before = String(rest[..<s.lowerBound])
                out.append(contentsOf: textSegments(before))
                let body = String(rest[s.upperBound..<e.lowerBound])
                let cands: [(label: String, source: String)] = body
                    .split(separator: "\n").enumerated().map { i, line in
                        let parts = line.split(separator: "\t", maxSplits: 1)
                        let label = parts.first.map(String.init) ?? "选项 \(i + 1)"
                        let source = parts.count > 1 ? String(parts[1]) : ""
                        return (label.isEmpty ? "选项 \(i + 1)" : label, source)
                    }
                if !cands.isEmpty { out.append(.imageOptions(cands)) }
                rest = String(rest[e.upperBound...])
            } else if let s = rest.range(of: "[[muse_widget_placeholder]]") {
                let before = String(rest[..<s.lowerBound])
                out.append(contentsOf: textSegments(before))
                out.append(.placeholder)
                rest = String(rest[s.upperBound...])
            } else if let s = rest.range(of: "[[muse_options]]"),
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
        // UI 层去重：同一图不同表示只渲染一次；候选卡图不重复进附件
        var candKeys = Set<String>()
        for seg in out {
            if case .imageOptions(let cands) = seg {
                for c in cands { candKeys.insert(MuseProtocolClient.canonicalMediaKey(c.source)) }
            }
        }
        var seenMedia = Set<String>()
        return out.filter { seg in
            let src: String?
            switch seg {
            case .media(_, _, let s): src = s
            case .image(_, let s): src = s
            default: src = nil
            }
            guard let src else { return true }
            let key = MuseProtocolClient.canonicalMediaKey(src)
            if candKeys.contains(key) { return false }
            return seenMedia.insert(key).inserted
        }
    }

    private func textSegments(_ raw: String) -> [Segment] {
        var out: [Segment] = []
        var text = MuseProtocolClient.cleanImageMarkers(raw)
        // Markdown 图片 ![alt](url)
        while let m = text.range(of: #"!\[([^\]]*)\]\(([^)\s]+)\)"#,
                                 options: .regularExpression) {
            let before = String(text[..<m.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(before))
            }
            let inner = String(text[m])
            let alt = inner.dropFirst(2).prefix { $0 != "]" }
            let url = String(inner.split(separator: "(").last?.dropLast() ?? "")
            out.append(mediaSegment(name: String(alt), source: url))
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
            _ = ext
            out.append(mediaSegment(name: name, source: path))
            text = String(text[m.upperBound...])
        }
        let tail = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            // 整段就是一个文件名 -> 文件卡片
            let exts = ["md", "txt", "pdf", "zip", "mp3", "m4a", "wav", "mp4", "mov",
                        "m4v", "webm", "jpg", "jpeg", "png", "webp", "gif",
                        "docx", "xlsx", "pptx"]
            let ext = (tail as NSString).pathExtension.lowercased()
            if !tail.contains(" ") && !tail.contains("\n") && exts.contains(ext) {
                out.append(mediaSegment(name: tail, source: tail))
            } else {
                out.append(.text(tail))
            }
        }
        return out
    }

    private func mediaSegment(name: String, source: String) -> Segment {
        let kind = MuseProtocolClient.mediaKind(source: source, mime: nil, type: nil)
        let nm = name.isEmpty ? (source as NSString).lastPathComponent : name
        return .media(kind: kind, name: nm, source: source)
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
        case .imageOptions(let cands):
            ImageOptionsGrid(cands: cands, chat: chat)
        case .placeholder:
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundColor(.secondary)
                Text("这里有一张卡片，暂时显示不出来")
                    .font(.subheadline).foregroundColor(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 16))
        case .media(let kind, let name, let source):
            MediaView(kind: kind, name: name, source: source, chat: chat)
        case .image(let alt, let url):
            MediaView(kind: "image", name: alt, source: url, chat: chat)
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

/// 头像候选等图片选择卡：网格渲染，点选后发送选择。
struct ImageOptionsGrid: View {
    let cands: [(label: String, source: String)]
    @ObservedObject var chat: ChatModel
    @State private var picked: String? = nil
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(Array(cands.enumerated()), id: \.offset) { _, cand in
                Button {
                    picked = cand.label
                    chat.sendOption(cand.label)
                } label: {
                    VStack(spacing: 6) {
                        if cand.source.isEmpty {
                            RoundedRectangle(cornerRadius: 14)
                                .fill(Color(.secondarySystemBackground))
                                .frame(height: 170)
                                .overlay(Image(systemName: "photo")
                                    .foregroundColor(.secondary))
                        } else {
                            RemoteImageView(source: cand.source, chat: chat)
                                .frame(height: 170)
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        Text(cand.label)
                            .font(.caption)
                            .foregroundColor(picked == cand.label ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .padding(6)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16)
                        .stroke(picked == cand.label ? Color.primary : Color.clear,
                                lineWidth: 2))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 340)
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
    var name: String = ""
    @State private var image: UIImage? = nil
    @State private var failed = false
    @State private var attempt = 0
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 160)
                    .overlay(VStack(spacing: 8) {
                        Image(systemName: "photo").foregroundColor(.secondary)
                        Text("图片加载失败").font(.caption).foregroundColor(.secondary)
                        Button("重试") { attempt += 1 }
                            .font(.caption.weight(.semibold))
                    })
            } else {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 160)
                    .overlay(ProgressView())
            }
        }
        .task(id: attempt) {
            failed = false
            if let file = await chat.mediaFile(source: source,
                                               name: name.isEmpty ? "image.jpg" : name),
               let d = try? Data(contentsOf: file),
               let img = UIImage(data: d) {
                image = img
            } else {
                failed = true
            }
        }
    }
}

/// 消息媒体：图片内联预览点按全屏、视频封面点按播放、音频内联播放、文件卡。
struct MediaView: View {
    let kind: String
    let name: String
    let source: String
    @ObservedObject var chat: ChatModel
    @State private var showFull = false
    @State private var shareItem: ShareItem? = nil

    var body: some View {
        Group {
            switch kind {
            case "image":
                RemoteImageView(source: source, chat: chat, name: name)
                    .frame(maxWidth: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .onTapGesture { showFull = true }
                    .contextMenu {
                        Button {
                            Task {
                                if let f = await chat.mediaFile(source: source, name: name) {
                                    shareItem = ShareItem(url: f)
                                }
                            }
                        } label: { Label("保存 / 分享", systemImage: "square.and.arrow.up") }
                    }
            case "video":
                VideoMediaView(name: name, source: source, chat: chat)
            case "audio":
                AudioMediaView(name: name, source: source, chat: chat)
            default:
                Button {
                    Task {
                        if let f = await chat.mediaFile(source: source, name: name) {
                            shareItem = ShareItem(url: f)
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
        .fullScreenCover(isPresented: $showFull) {
            FullImageView(source: source, name: name, chat: chat)
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
    }
}

struct FullImageView: View {
    let source: String
    let name: String
    @ObservedObject var chat: ChatModel
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var shareItem: ShareItem? = nil
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteImageView(source: source, chat: chat, name: name)
                .scaleEffect(scale)
                .gesture(MagnificationGesture()
                    .onChanged { scale = max(1, min(5, lastScale * $0)) }
                    .onEnded { _ in lastScale = scale })
                .onTapGesture(count: 2) {
                    withAnimation { scale = scale > 1 ? 1 : 2.5; lastScale = scale }
                }
            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Spacer()
                    Button {
                        Task {
                            if let f = await chat.mediaFile(source: source, name: name) {
                                shareItem = ShareItem(url: f)
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.horizontal, 16).padding(.top, 10)
                Spacer()
            }
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
    }
}

struct VideoMediaView: View {
    let name: String
    let source: String
    @ObservedObject var chat: ChatModel
    @State private var fileURL: URL? = nil
    @State private var cover: UIImage? = nil
    @State private var failed = false
    @State private var loading = false
    @State private var playing = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            if playing, let fileURL {
                VideoPlayer(player: AVPlayer(url: fileURL))
                    .frame(width: 300, height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                Group {
                    if let cover {
                        Image(uiImage: cover).resizable().scaledToFill()
                    } else {
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Color(.secondarySystemBackground))
                    }
                }
                .frame(width: 300, height: 200)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 16))
                VStack(spacing: 8) {
                    if loading {
                        ProgressView()
                    } else if failed {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.secondary)
                        Text("视频加载失败，点按重试")
                            .font(.caption).foregroundColor(.secondary)
                    } else {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 54))
                            .foregroundColor(.white)
                            .shadow(radius: 6)
                    }
                    Text(name).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
                .padding(10)
            }
        }
        .onTapGesture {
            if failed { attempt += 1 }
            else if fileURL != nil { playing = true }
        }
        .task(id: attempt) { await load() }
    }

    private func load() async {
        loading = true
        failed = false
        // http 直链可直接流式播放，不必整段下载
        if source.hasPrefix("http"), let u = URL(string: source) {
            fileURL = u
            cover = await Self.coverImage(u)
            loading = false
            return
        }
        guard let f = await chat.mediaFile(source: source, name: name) else {
            loading = false
            failed = true
            return
        }
        fileURL = f
        cover = await Self.coverImage(f)
        loading = false
    }

    private static func coverImage(_ url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 400)
        guard let cg = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct AudioMediaView: View {
    let name: String
    let source: String
    @ObservedObject var chat: ChatModel
    @State private var player: AVAudioPlayer? = nil
    @State private var playing = false
    @State private var failed = false
    @State private var progress: Double = 0
    @State private var timer: Timer? = nil

    var body: some View {
        HStack(spacing: 12) {
            Button { toggle() } label: {
                Image(systemName: failed ? "exclamationmark.circle.fill"
                      : (playing ? "pause.circle.fill" : "play.circle.fill"))
                    .font(.system(size: 38))
                    .foregroundColor(failed ? .red : .primary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(failed ? "音频加载失败，点按重试" : name)
                    .font(.subheadline).lineLimit(1)
                ProgressView(value: progress)
                    .frame(width: 180)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .onDisappear { stop() }
    }

    private func toggle() {
        if playing { stop(); return }
        Task {
            failed = false
            let url: URL?
            if source.hasPrefix("http") { url = URL(string: source) }
            else { url = await chat.mediaFile(source: source, name: name) }
            guard let url else { failed = true; return }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback)
                try AVAudioSession.sharedInstance().setActive(true)
                if url.isFileURL {
                    player = try AVAudioPlayer(contentsOf: url)
                } else {
                    let (d, _) = try await URLSession.shared.data(from: url)
                    player = try AVAudioPlayer(data: d)
                }
                player?.play()
                playing = true
                timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                    Task { @MainActor in
                        guard let player else { return }
                        progress = player.duration > 0
                            ? player.currentTime / player.duration : 0
                        if !player.isPlaying && progress >= 0.99 { stop() }
                    }
                }
            } catch {
                failed = true
            }
        }
    }

    private func stop() {
        player?.pause()
        playing = false
        timer?.invalidate()
        timer = nil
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
