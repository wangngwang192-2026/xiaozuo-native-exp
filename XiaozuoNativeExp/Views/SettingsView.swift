import SwiftUI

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
                        AvatarCircle(image: avatar.image,
                                     videoURL: avatar.videoURL, size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(avatar.name).font(.headline)
                            Text(chat.statusText)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Button { chat.refreshAvatarNow() } label: {
                        Label("重新同步头像",
                              systemImage: "arrow.triangle.2.circlepath")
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
                        Label("退出登录",
                              systemImage: "rectangle.portrait.and.arrow.right")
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
                        Text(chat.statusText).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("连接失败次数")
                        Spacer()
                        Text("\(chat.connFailureCount)").foregroundStyle(.secondary)
                    }
                    if let err = chat.lastError, !err.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最后错误")
                            Text(err).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(version).foregroundStyle(.secondary)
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
