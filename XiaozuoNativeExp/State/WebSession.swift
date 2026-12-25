import Foundation
import WebKit

// 登录态与头像探针：隐藏网页层，只作登录与头像/名字同步，不露浏览器痕迹。
enum SharedWeb {
    static let store = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "E7A1B2C3-0000-4000-8000-000000000001")!)
    static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
}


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


// MARK: - 头像同步（缓存 + 定时 + 回前台刷新）
