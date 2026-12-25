import Foundation
import UIKit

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

