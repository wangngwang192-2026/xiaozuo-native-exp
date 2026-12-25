import SwiftUI
import AVFoundation
import AVKit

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

/// 远程/协议文件图片：经 ChatModel.mediaFile 落本地缓存后显示。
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
                        Image(systemName: "photo").foregroundStyle(.secondary)
                        Text("图片加载失败").font(.caption).foregroundStyle(.secondary)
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
            if let file = await chat.mediaFile(
                    source: source, name: name.isEmpty ? "image.jpg" : name),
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
                        } label: {
                            Label("保存 / 分享", systemImage: "square.and.arrow.up")
                        }
                    }
            case "video":
                VideoMediaView(name: name, source: source, chat: chat)
            case "audio":
                AudioMediaView(name: name, source: source, chat: chat)
            default:
                fileCard
            }
        }
        .fullScreenCover(isPresented: $showFull) {
            FullImageView(source: source, name: name, chat: chat)
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
    }

    private var fileCard: some View {
        Button {
            Task {
                if let f = await chat.mediaFile(source: source, name: name) {
                    shareItem = ShareItem(url: f)
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.fill")
                    .font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline).lineLimit(1)
                    Text(((name as NSString).pathExtension).uppercased())
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 16))
        }
        .foregroundStyle(.primary)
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
                    GlassCircleButton(icon: "xmark") { dismiss() }
                    Spacer()
                    GlassCircleButton(icon: "square.and.arrow.up") {
                        Task {
                            if let f = await chat.mediaFile(source: source, name: name) {
                                shareItem = ShareItem(url: f)
                            }
                        }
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
    @State private var player: AVPlayer? = nil
    @State private var cover: UIImage? = nil
    @State private var failed = false
    @State private var loading = false
    @State private var playing = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            if playing, let player {
                VideoPlayer(player: player)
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
                            .foregroundStyle(.secondary)
                        Text("视频加载失败，点按重试")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 54))
                            .foregroundStyle(.white)
                            .shadow(radius: 6)
                    }
                    Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(10)
            }
        }
        .onTapGesture {
            if failed { attempt += 1 }
            else if player != nil { playing = true; player?.play() }
        }
        .onDisappear { player?.pause() }
        .task(id: attempt) { await load() }
    }

    private func load() async {
        loading = true
        failed = false
        let url: URL?
        if source.hasPrefix("http") {
            url = URL(string: source)   // http 直链流式播放，不整段下载
        } else {
            url = await chat.mediaFile(source: source, name: name)
        }
        guard let url else { loading = false; failed = true; return }
        if player == nil { player = AVPlayer(url: url) }
        cover = await Self.coverImage(url)
        loading = false
    }

    private static func coverImage(_ url: URL) async -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 400)
        guard let cg = try? await gen.image(
            at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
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
                    .foregroundStyle(failed ? .red : .primary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(failed ? "音频加载失败，点按重试" : name)
                    .font(.subheadline).lineLimit(1)
                ProgressView(value: progress).frame(width: 180)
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
                timer?.invalidate()
                timer = Timer.scheduledTimer(withTimeInterval: 0.25,
                                             repeats: true) { _ in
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
