// 小左实验版 v0.4.0 — 界面层推翻重写，协议核心保留。
// 结构：State/（登录态、头像同步、听写、聊天状态）+ Views/（界面组件），
// MuseProtocol.swift / NoiseXX.swift 为协议核心，未动。
import SwiftUI

@main
struct XiaozuoNativeExpApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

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
        .onChange(of: scenePhase) { _, p in
            if p == .active { chat.foregroundCheck() }
        }
    }
}
