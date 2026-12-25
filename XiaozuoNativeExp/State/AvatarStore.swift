import Foundation
import UIKit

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
