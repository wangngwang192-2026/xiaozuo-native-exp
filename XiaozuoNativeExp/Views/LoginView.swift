import SwiftUI
import WebKit

/// 原生风登录页：平时无浏览器痕迹，点登录才露网页，登完自动进。
struct LoginView: View {
    let web: WebHolder
    @ObservedObject var avatar: AvatarStore
    @ObservedObject var chat: ChatModel
    @State private var showWeb = false
    @State private var checking = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            AvatarCircle(image: avatar.image, videoURL: avatar.videoURL, size: 132)
                .shadow(color: .black.opacity(0.15), radius: 16, y: 6)
            Text(avatar.name)
                .font(.system(size: 28, weight: .bold))
                .padding(.top, 18)
            Text("登录后就可以聊天了")
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(.top, 6)
            Spacer()
            Button { showWeb = true } label: {
                Text("登录")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color.primary)
                    .foregroundStyle(Color(.systemBackground))
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        .fullScreenCover(isPresented: $showWeb) {
            ZStack(alignment: .topLeading) {
                WebViewRepresentable(webView: web.webView)
                    .ignoresSafeArea(edges: .bottom)
                GlassCircleButton(icon: "xmark") { showWeb = false }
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
                let c = MuseProtocolClient(cookieHeader: snap.header,
                                           cookieNames: snap.names)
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

struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
