import SwiftUI
import AVFoundation

enum AvatarState { case idle, listening, speaking }

/// 官方动态头像：本地缓存视频 AVPlayerLooper 无缝循环；
/// 无视频才退采样帧/静图，不用静图冒充动画。
struct AvatarCircle: View {
    let image: UIImage?
    var videoURL: URL? = nil
    var size: CGFloat = 140
    var state: AvatarState = .idle
    @State private var videoFailed = false

    private var ringColor: Color {
        switch state {
        case .speaking: return .orange.opacity(0.9)
        case .listening: return .cyan.opacity(0.9)
        case .idle: return .white.opacity(0.9)
        }
    }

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
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(ringColor, lineWidth: state == .idle ? 2.5 : 3.5))
        .animation(.easeInOut(duration: 0.3), value: state)
        .onChange(of: videoURL) { _, _ in videoFailed = false }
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
