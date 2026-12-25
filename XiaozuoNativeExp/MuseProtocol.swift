// Muse 原生协议客户端（第二期，纯 Swift 自写）
// 引导链：隔离 WKWebView 登录 Cookie → auth/check → vm/wake → lease-vm → token
//         →（noise-notary-token，delegation. 开头 = CVM 回退网页）
//         → wss Noise_XX → Protobuf 分片/服务帧/应用帧
//         → /chat/subscribe、/chat/stream、/chat/history、/api/session/list、/session/start
// 帧字段布局与端点依据逆向研究报告，参考 Apache-2.0 开源项目
// ldjx7/multi-agent-account-manager 的公开协议描述（见 NOTICE），未复制其源码。
// Cookie 只存内存、只发 muse.ai，绝不写日志。
import Foundation

enum MuseProtoError: Error, LocalizedError {
    case needsAuth(String)
    case cvm(String)
    case fallback(String)
    var errorDescription: String? {
        switch self {
        case .needsAuth(let m), .cvm(let m), .fallback(let m): return m
        }
    }
    var isCVM: Bool { if case .cvm = self { return true }; return false }
}

struct MuseSessionInfo: Identifiable, Hashable {
    let id: String
    var title: String
    var updatedAt: Date? = nil
    var unread: Int = 0
}

struct MuseSpaceInfo: Identifiable, Hashable {
    let id: String
    var title: String
    var subtitle: String = ""
}

struct MuseHistoryMessage: Identifiable {
    let id: String
    let mine: Bool
    var text: String
    var date: Date? = nil
}

// MARK: - Protobuf 最小编解码（varint + length-delimited）

struct PbWriter {
    private(set) var data = Data()
    private mutating func varint(_ v: UInt64) {
        var x = v
        while x > 0x7f {
            data.append(UInt8(x & 0x7f) | 0x80)
            x >>= 7
        }
        data.append(UInt8(x))
    }
    mutating func uint(_ field: Int, _ v: UInt64) {
        varint(UInt64(field << 3))
        varint(v)
    }
    mutating func bool(_ field: Int, _ v: Bool) { uint(field, v ? 1 : 0) }
    mutating func bytes(_ field: Int, _ v: Data) {
        varint(UInt64((field << 3) | 2))
        varint(UInt64(v.count))
        data.append(v)
    }
    mutating func string(_ field: Int, _ v: String) { bytes(field, Data(v.utf8)) }
}

struct PbField {
    let field: Int
    let int: UInt64?
    let bytes: Data?
}

func pbDecode(_ buf: Data) -> [PbField]? {
    var out: [PbField] = []
    var pos = 0
    let bytes = [UInt8](buf)
    func readVarint() -> UInt64? {
        var res: UInt64 = 0
        var shift: UInt64 = 0
        while pos < bytes.count {
            let b = bytes[pos]
            pos += 1
            res |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return res }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
    while pos < bytes.count {
        guard let key = readVarint() else { return nil }
        let field = Int(key >> 3)
        let wire = Int(key & 7)
        if field == 0 { return nil }
        switch wire {
        case 0:
            guard let v = readVarint() else { return nil }
            out.append(PbField(field: field, int: v, bytes: nil))
        case 2:
            guard let len = readVarint(), pos + Int(len) <= bytes.count else { return nil }
            out.append(PbField(field: field, int: nil,
                               bytes: Data(bytes[pos..<(pos + Int(len))])))
            pos += Int(len)
        case 1:
            pos = min(pos + 8, bytes.count)
        case 5:
            pos = min(pos + 4, bytes.count)
        default:
            return nil
        }
    }
    return out
}

func pbGet(_ fields: [PbField], _ n: Int) -> PbField? { fields.first { $0.field == n } }

// MARK: - 客户端

final class MuseProtocolClient {
    /// session/list 等协议响应里提取到的当前 Muse 名字（提取不到为 nil）。
    private(set) var agentDisplayName: String? = nil
    private static let origin = "https://muse.ai"
    private static let defaultGateway = "wss://hatch.metaaivm.com/v1/noise"
    private static let maxChunk = 60_000

    private let cookieHeader: String
    private let cookieNames: [String]   // 仅诊断用（只名字不值）
    private var ws: URLSessionWebSocketTask? = nil
    private var wsSession: URLSession? = nil  // 保活：session 被释放会取消 task
    private var transport: NoiseTransport? = nil
    private let queue = DispatchQueue(label: "xiaozuo.muse.proto")
    private var nextStreamId: UInt64 = 2
    private var assemblies: [UInt64: [Int: Data]] = [:]
    private var lineBuffers: [UInt64: Data] = [:]
    private var unaryHandlers: [UInt64: (Int, Data, Bool, String?) -> Void] = [:]
    private var subscribeAck: ((String?) -> Void)? = nil
    private var chatEventHandler: (([String: Any]) -> Void)? = nil
    /// 常驻事件通道：连接后就订阅，任务状态/后台进展不用等发消息才有。
    var persistentEventHandler: (([String: Any]) -> Void)? = nil
    /// WS 真断开时回调（静默重连用），只触发一次。
    var onDisconnect: (() -> Void)? = nil
    private var pingTimer: DispatchSourceTimer? = nil
    private var disconnectNotified = false
    private(set) var connected = false
    /// 最近一次连接/发送诊断（只含状态码与错误类型，绝不含凭据值），设置页可看。
    private(set) var lastDiagnostic: String? = nil
    /// 已订阅的 session key（nil=未订阅，""=无 session 订阅）。
    /// 常驻订阅与发送订阅共用 stream 1，重复订阅会把服务端订阅流重置，
    /// 是 0.3.2 后「连接一直失败、消息发不过去」的嫌疑之一：同 session 只订一次。
    private var subscribedKey: String? = nil

    init(cookieHeader: String, cookieNames: [String] = []) {
        self.cookieHeader = cookieHeader
        self.cookieNames = cookieNames
    }

    /// 失败诊断串：状态码 + Cookie 数量/名字（绝不含值），供横幅截图定位。
    private func diag(_ status: Int) -> String {
        let names = cookieNames.isEmpty ? "无" : cookieNames.joined(separator: ",")
        return "HTTP \(status)，Cookie \(cookieNames.count) 个[\(names)]"
    }

    // MARK: HTTPS 引导

    private func postJSON(_ path: String, _ body: [String: Any],
                          timeout: TimeInterval) async throws -> (Int, Data) {
        var req = URLRequest(url: URL(string: Self.origin + path)!)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        // 关键：关掉 URLSession 自动 Cookie 处理，否则它会用空 storage 覆盖手动 Cookie 头，
        // 服务端收到无登录态请求直接 401（真机首测「登录已过期」根因）。
        req.httpShouldHandleCookies = false
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue(Self.origin + "/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 与网页登录同一个 Safari UA（SharedWeb.safariUA），指纹一致
        req.setValue(SharedWeb.safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private static func looksLikeWAF(_ data: Data) -> Bool {
        let s = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        return s.trimmingCharacters(in: .whitespaces).hasPrefix("<")
            || s.contains("<!doctype html") || s.contains("just a moment")
            || s.contains("cloudflare") || s.contains("attention required")
            || s.contains("captcha") || s.contains("access denied")
    }

    func authCheck() async throws {
        if cookieHeader.trimmingCharacters(in: .whitespaces).isEmpty {
            throw MuseProtoError.needsAuth("还没登录：请先登录")
        }
        let (status, data) = try await postJSON("/api/auth/check", [:], timeout: 15)
        if status == 401 {
            throw MuseProtoError.needsAuth("鉴权未通过（\(diag(status))）。请重新登录")
        }
        if status == 403 {
            if Self.looksLikeWAF(data) {
                throw MuseProtoError.fallback("鉴权被风控拦截（\(diag(status))），请稍后重试")
            }
            throw MuseProtoError.needsAuth("鉴权未通过（\(diag(status))），请重新登录")
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["ok"] as? Bool) == true {
            return
        }
        throw MuseProtoError.needsAuth("会话未登录（\(diag(status))）：请先登录")
    }

    private struct Creds {
        let vmId: String
        let gatewayUrl: String
        let authToken: String
        let notaryToken: String?
    }
    // 凭据缓存 60 秒：短暂断线重连不用重新租 VM，
    // 少一轮 wake/lease/token，恢复快也不容易把 VM 租约搅乱。
    private static var credsCache: (key: Int, creds: Creds, at: Date)? = nil
    private static let credsLock = NSLock()

    /// 连接失败/断开后作废凭据缓存，下次重连重新租 VM 换新 token，
    /// 不复用可能已过期的 auth/notary token（0.3.2 缓存 240 秒嫌疑项）。
    static func invalidateCredsCache() {
        credsLock.lock(); credsCache = nil; credsLock.unlock()
    }

    private func fetchCreds(forceFresh: Bool = false) async throws -> Creds {
        let key = cookieHeader.hashValue
        if !forceFresh {
            Self.credsLock.lock()
            let cached = Self.credsCache
            Self.credsLock.unlock()
            if let cached, cached.key == key,
               Date().timeIntervalSince(cached.at) < 60 {
                return cached.creds
            }
        }
        var leased: (vmId: String, vmName: String, gateway: String)? = nil
        var fatalStatus: String? = nil
        var lastErr: String? = nil
        let deadline = Date().addingTimeInterval(50)
        var netErrs = 0

        outer: for round in 0..<14 {
            let remain = deadline.timeIntervalSinceNow
            if remain < 2 { break }
            if round % 3 == 0 {
                _ = try? await postJSON("/api/hatch/vm/wake", ["retry_count": round],
                                        timeout: min(remain, 4))
            }
            for vmType in ["standard", "hatch_vm"] {
                let stepRemain = deadline.timeIntervalSinceNow
                if stepRemain < 2 { break outer }
                do {
                    let (status, data) = try await postJSON(
                        "/api/hatch/lease-vm", ["vmType": vmType],
                        timeout: min(stepRemain, 15))
                    netErrs = 0
                    if status == 401 || status == 403 {
                        throw MuseProtoError.needsAuth("鉴权未通过（\(diag(status))），请重新登录")
                    }
                    guard (200..<300).contains(status),
                          let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { continue }
                    let st = v["status"] as? String ?? ""
                    let gw = v["gatewayUrl"] as? String ?? ""
                    let vmName = v["vmName"] as? String ?? ""
                    let vmIdRaw = v["vmId"] as? String ?? ""
                    let vmId = vmIdRaw.isEmpty ? vmName : vmIdRaw
                    if st == "assigned" && !gw.isEmpty && !vmId.isEmpty {
                        leased = (vmId, vmName.isEmpty ? vmId : vmName, gw)
                        break outer
                    }
                    if ["error", "failed", "disconnected", "suspended",
                        "banned", "denied", "disabled"].contains(st.lowercased()) {
                        fatalStatus = st
                        break outer
                    }
                } catch let e as MuseProtoError {
                    throw e
                } catch {
                    netErrs += 1
                    lastErr = error.localizedDescription
                    if netErrs >= 3 { break outer }
                }
            }
            if round < 13 {
                let rem = deadline.timeIntervalSinceNow
                if rem <= 0.2 { break }
                try? await Task.sleep(nanoseconds: UInt64(min(rem, 1.8) * 1_000_000_000))
            }
        }

        guard let lease = leased else {
            if let fatalStatus {
                throw MuseProtoError.fallback("VM 状态异常（\(fatalStatus)）")
            }
            throw MuseProtoError.fallback(lastErr.map { "租 VM 失败：\($0)" }
                                          ?? "VM 暂未分配，稍后再试")
        }

        let (tokStatus, tokData) = try await postJSON(
            "/api/hatch/token",
            ["vmAddress": lease.gateway, "vmName": lease.vmName], timeout: 30)
        if tokStatus == 401 { throw MuseProtoError.needsAuth("鉴权未通过（\(diag(tokStatus))），请重新登录") }
        if tokStatus == 403 {
            if Self.looksLikeWAF(tokData) {
                throw MuseProtoError.fallback("获取 token 触发风控（403）")
            }
            throw MuseProtoError.needsAuth("鉴权未通过（\(diag(tokStatus))），请重新登录")
        }
        guard (200..<300).contains(tokStatus),
              let tok = try? JSONSerialization.jsonObject(with: tokData) as? [String: Any],
              let authToken = tok["token"] as? String, !authToken.isEmpty
        else {
            throw MuseProtoError.fallback("获取 gateway token 失败（HTTP \(tokStatus)）")
        }

        var notary = tok["notary_token"] as? String
        if notary == nil {
            if let (_, nd) = try? await postJSON("/api/hatch/noise-notary-token",
                                                  ["vmName": lease.vmName], timeout: 15),
               let nv = try? JSONSerialization.jsonObject(with: nd) as? [String: Any] {
                notary = (nv["notaryToken"] as? String) ?? (nv["notary_token"] as? String)
            }
        }
        if let notary, notary.hasPrefix("delegation.") {
            throw MuseProtoError.cvm("这个账号是机密 VM（CVM），原生协议不可用")
        }
        let creds = Creds(vmId: lease.vmId, gatewayUrl: lease.gateway,
                          authToken: authToken, notaryToken: notary)
        Self.credsLock.lock()
        Self.credsCache = (key, creds, Date())
        Self.credsLock.unlock()
        return creds
    }

    /// Noise WS 固定连 hatch.metaaivm.com（BotArk/muse2api 均如此；叠号重试也回落此地址）。
    /// lease-vm 的 gatewayUrl 是 wss://<vm>.metaaivm.com/ 形式的每 VM 子域名，
    /// 只作 token 接口的 vmAddress 与 vmId 来源，不能直接连：其 TLS 证书与主机名
    /// 不匹配，真机报 "A TLS error caused the secure connection to fail"（0.2.1 首测）。
    private static func resolveWsURL(_ gateway: String) -> URL {
        _ = gateway
        return URL(string: defaultGateway)!
    }

    // MARK: 连接 + Noise 握手

    func connect() async throws {
        try await authCheck()
        var lastError: Error? = nil
        // 两次尝试：失败后重新租 VM 换新 token 再连（与叠号重试刷新凭据一致）
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            do {
                let creds = try await fetchCreds(forceFresh: attempt > 0)
                try await connectOnce(creds)
                connected = true
                disconnectNotified = false
                subscribedKey = nil
                lastDiagnostic = nil
                if let task = ws { receiveLoop(task) }
                startPing()
                return
            } catch let e as MuseProtoError {
                lastDiagnostic = e.localizedDescription
                Self.invalidateCredsCache()
                if e.isCVM { throw e }
                if case .needsAuth = e { throw e }
                lastError = e
            } catch {
                lastDiagnostic = error.localizedDescription
                Self.invalidateCredsCache()
                lastError = error
            }
        }
        throw lastError ?? MuseProtoError.fallback("Noise 连接失败")
    }

    private func connectOnce(_ creds: Creds) async throws {
        var comps = URLComponents(url: Self.resolveWsURL(creds.gatewayUrl),
                                  resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "vm_id", value: creds.vmId),
            URLQueryItem(name: "auth_token", value: creds.authToken),
        ]
        if let nt = creds.notaryToken {
            items.append(URLQueryItem(name: "notary_token", value: nt))
        }
        items.append(URLQueryItem(name: "app_id", value: "hatch-web"))
        items.append(URLQueryItem(name: "request_id", value: UUID().uuidString.lowercased()))
        comps.queryItems = items
        let url = comps.url!
        let diagTarget = "\(url.host ?? "?")\(url.path)"

        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.httpShouldHandleCookies = false
        // BotArk/muse2api 的 WS 握手都带 Origin + 与登录一致的 UA
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue(SharedWeb.safariUA, forHTTPHeaderField: "User-Agent")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: req)
        wsSession = session
        ws = task
        task.resume()

        let initiator = NoiseXXInitiator()
        do {
            try await task.send(.data(try initiator.writeMessage1()))
            let msg2 = try await receiveData(task, timeout: 15)
            let payload = try initiator.readMessage2(msg2)
            if payload.range(of: Data("confidential".utf8)) != nil {
                throw MuseProtoError.cvm("这个账号是机密 VM（CVM），原生协议不可用")
            }
            let (msg3, trans) = try initiator.writeMessage3()
            try await task.send(.data(msg3))
            transport = trans
        } catch let e as MuseProtoError {
            task.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
            wsSession = nil
            throw e
        } catch {
            let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
            task.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
            wsSession = nil
            let ns = error as NSError
            var diag = "目标 \(diagTarget)，错误码 \(ns.domain) \(ns.code)"
            if let httpStatus { diag += "，HTTP \(httpStatus)" }
            throw MuseProtoError.fallback(
                "Noise 连接失败：\(error.localizedDescription)（\(diag)）")
        }
    }

    /// WS ping 保活：25 秒一次，只为让 NAT/代理别掐空闲连接。
    /// 关键：ping 失败/无 pong 绝不判死连接——Noise 网关未必回 pong，
    /// 0.3.2 把 ping 失败当断开，连接每 25 秒被自己掐一次、消息发不过去。
    /// 真断开由 receiveLoop 失败判定（0.3.0 能发的基线路径）。
    private func startPing() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 25, repeating: 25)
        timer.setEventHandler { [weak self] in
            guard let self, self.connected, let ws = self.ws else { return }
            ws.sendPing { _ in /* 忽略：无 pong 不等于断开 */ }
        }
        timer.resume()
        pingTimer = timer
    }

    /// 回前台探活：只看连接标志，不用 ping 判死（理由同上）。
    func pingNow(_ done: @escaping (Bool) -> Void) {
        done(connected)
    }

    private func noteDisconnected() {
        queue.async {
            guard self.connected, !self.disconnectNotified else { return }
            self.disconnectNotified = true
            self.connected = false
            self.subscribedKey = nil
            self.lastDiagnostic = "连接已断开（receive 失败）"
            Self.invalidateCredsCache()
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.failAllPendingLocked("原生连接已断开")
            let cb = self.onDisconnect
            DispatchQueue.main.async { cb?() }
        }
    }

    func disconnect() {
        pingTimer?.cancel()
        pingTimer = nil
        connected = false
        subscribedKey = nil
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        wsSession?.finishTasksAndInvalidate()
        wsSession = nil
        transport = nil
        queue.sync {
            unaryHandlers.removeAll()
            subscribeAck = nil
            chatEventHandler = nil
            assemblies.removeAll()
            lineBuffers.removeAll()
        }
    }

    private func receiveData(_ task: URLSessionWebSocketTask,
                             timeout: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                while true {
                    let msg = try await task.receive()
                    switch msg {
                    case .data(let d): return d
                    case .string(let s): return Data(s.utf8)
                    @unknown default: continue
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw MuseProtoError.fallback("Noise 握手超时")
            }
            guard let first = try await group.next() else {
                throw MuseProtoError.fallback("Noise 握手无响应")
            }
            group.cancelAll()
            return first
        }
    }

    // MARK: 帧收发

    private func sendRequest(streamId: UInt64, verb: String, path: String,
                             body: Data, service: UInt64 = 0) throws {
        guard let ws, var trans = transport else {
            throw MuseProtoError.fallback("原生连接未建立")
        }
        var app = PbWriter()
        app.string(1, verb)
        app.string(2, path)
        var h1 = PbWriter(); h1.string(1, "Accept-Encoding"); h1.string(2, "identity")
        app.bytes(3, h1.data)
        if verb != "GET" || !body.isEmpty {
            var h2 = PbWriter(); h2.string(1, "content-type"); h2.string(2, "application/json")
            app.bytes(3, h2.data)
        }
        if !body.isEmpty { app.bytes(4, body) }
        app.bool(5, true)

        var serviceFrame = PbWriter()
        serviceFrame.uint(1, streamId)
        serviceFrame.bytes(2, app.data)
        var serviceReq = PbWriter()
        if service != 0 { serviceReq.uint(1, service) } // 1=sentinel 审批服务
        serviceReq.bytes(2, serviceFrame.data)
        let payload = serviceReq.data

        let total = max(1, (payload.count + Self.maxChunk - 1) / Self.maxChunk)
        let chunkId = UInt64.random(in: 1...UInt64.max)
        for i in 0..<total {
            let start = i * Self.maxChunk
            let end = min(start + Self.maxChunk, payload.count)
            var plain = PbWriter()
            plain.uint(1, chunkId)
            plain.uint(2, UInt64(i))
            plain.uint(3, UInt64(total))
            plain.bytes(4, payload.subdata(in: start..<end))
            let cipher = try trans.encrypt(plain.data)
            ws.send(.data(cipher)) { _ in }
        }
        transport = trans
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.noteDisconnected()
            case .success(let msg):
                if case .data(let d) = msg { self.handleFrame(d) }
                if self.connected { self.receiveLoop(task) }
            }
        }
    }

    /// 必须在 queue 上调用。
    private func failAllPendingLocked(_ reason: String) {
        let handlers = unaryHandlers
        unaryHandlers.removeAll()
        handlers.values.forEach { $0(0, Data(), true, reason) }
        subscribeAck?(reason)
        subscribeAck = nil
    }

    private func handleFrame(_ raw: Data) {
        queue.async {
            guard var trans = self.transport,
                  let plain = try? trans.decrypt(raw) else { return }
            self.transport = trans
            guard let nf = pbDecode(plain) else { return }
            let chunkId = pbGet(nf, 1)?.int ?? 0
            let idx = Int(pbGet(nf, 2)?.int ?? 0)
            let total = Int(pbGet(nf, 3)?.int ?? 1)
            let part = pbGet(nf, 4)?.bytes ?? Data()
            let whole: Data
            if total <= 1 {
                whole = part
            } else {
                var entry = self.assemblies[chunkId] ?? [:]
                entry[idx] = part
                self.assemblies[chunkId] = entry
                if entry.count < total { return }
                var joined = Data()
                for i in 0..<total { if let p = entry[i] { joined.append(p) } }
                self.assemblies.removeValue(forKey: chunkId)
                whole = joined
            }
            guard let sr = pbDecode(whole),
                  let sfBytes = pbGet(sr, 1)?.bytes,
                  let sf = pbDecode(sfBytes) else { return }
            let streamId = pbGet(sf, 1)?.int ?? 0
            if let rBytes = pbGet(sf, 3)?.bytes, let rf = pbDecode(rBytes) {
                let status = Int(pbGet(rf, 1)?.int ?? 200)
                let body = pbGet(rf, 3)?.bytes ?? Data()
                let end = (pbGet(rf, 4)?.int ?? 0) != 0
                self.dispatch(streamId: streamId, status: status, body: body,
                              end: end, error: nil)
            } else if let bcBytes = pbGet(sf, 4)?.bytes, let bf = pbDecode(bcBytes) {
                let data = pbGet(bf, 1)?.bytes ?? Data()
                let end = (pbGet(bf, 2)?.int ?? 0) != 0
                self.dispatch(streamId: streamId, status: 200, body: data,
                              end: end, error: nil)
            } else if let rstBytes = pbGet(sf, 5)?.bytes, let rst = pbDecode(rstBytes) {
                let code = pbGet(rst, 1)?.int ?? 0
                let reason = String(decoding: pbGet(rst, 2)?.bytes ?? Data(), as: UTF8.self)
                self.dispatch(streamId: streamId, status: 0, body: Data(), end: true,
                              error: "连接重置（\(code)）：\(reason)")
            }
        }
    }

    /// 必须在 queue 上调用。
    private func dispatch(streamId: UInt64, status: Int, body: Data,
                          end: Bool, error: String?) {
        if streamId == 1, let ack = subscribeAck {
            subscribeAck = nil
            if let error {
                ack(error)
            } else if !(200..<300).contains(status) {
                ack("订阅失败（HTTP \(status)）")
            } else {
                ack(nil)
            }
            if !body.isEmpty { pushLines(streamId: streamId, bytes: body, end: end) }
            return
        }
        if let handler = unaryHandlers[streamId] {
            handler(status, body, end, error)
            if end { unaryHandlers.removeValue(forKey: streamId) }
            return
        }
        if let error {
            emitEvent(["event": "_stream_error", "reason": error])
            return
        }
        if !(200..<300).contains(status) && status != 0 {
            emitEvent(["event": "_stream_error",
                       "reason": "请求失败（HTTP \(status)）"])
            return
        }
        pushLines(streamId: streamId, bytes: body, end: end)
    }

    /// 必须在 queue 上调用。订阅/流式事件是逐行 JSON（可能带 data: 前缀）。
    private func pushLines(streamId: UInt64, bytes: Data, end: Bool) {
        var buf = lineBuffers[streamId] ?? Data()
        buf.append(bytes)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = buf.subdata(in: buf.startIndex..<nl)
            buf = buf.subdata(in: buf.index(after: nl)..<buf.endIndex)
            emitLine(line)
        }
        // 无换行但已是完整 JSON 对象时也发出（与上游一致）
        if let s = String(data: buf, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespaces)
            let cleaned = t.hasPrefix("data:") ? String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces) : t
            if cleaned.hasSuffix("}"),
               (try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) != nil {
                emitLine(Data(cleaned.utf8))
                buf = Data()
            }
        }
        if end {
            if !buf.isEmpty { emitLine(buf) }
            lineBuffers.removeValue(forKey: streamId)
        } else {
            lineBuffers[streamId] = buf
        }
    }

    private func emitLine(_ line: Data) {
        var s = String(decoding: line, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("data:") {
            s = String(s.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
        else { return }
        emitEvent(obj)
    }

    /// 必须在 queue 上调用。
    private func emitEvent(_ obj: [String: Any]) {
        persistentEventHandler?(obj)
        chatEventHandler?(obj)
    }

    // MARK: unary 请求

    private final class ResumeOnce {
        private var done = false
        private let lock = NSLock()
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    func unary(verb: String, path: String, body: Data = Data(),
               timeout: TimeInterval = 15, service: UInt64 = 0) async throws -> (Int, Data) {
        let streamId: UInt64 = queue.sync {
            let id = nextStreamId
            nextStreamId += 1
            return id
        }
        return try await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce()
            var status = 200
            var collected = Data()
            let timer = DispatchWorkItem { [weak self] in
                guard once.claim() else { return }
                self?.queue.async { self?.unaryHandlers.removeValue(forKey: streamId) }
                cont.resume(throwing: MuseProtoError.fallback("原生请求超时：\(path)"))
            }
            queue.async {
                self.unaryHandlers[streamId] = { st, chunk, end, error in
                    if let error {
                        timer.cancel()
                        if once.claim() {
                            cont.resume(throwing: MuseProtoError.fallback(error))
                        }
                        return
                    }
                    if st != 0 { status = st }
                    collected.append(chunk)
                    if end {
                        timer.cancel()
                        if once.claim() { cont.resume(returning: (status, collected)) }
                    }
                }
                do {
                    try self.sendRequest(streamId: streamId, verb: verb, path: path, body: body, service: service)
                } catch {
                    timer.cancel()
                    self.unaryHandlers.removeValue(forKey: streamId)
                    if once.claim() { cont.resume(throwing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        }
    }

    private func unaryJSON(verb: String, path: String, body: Data = Data(),
                           timeout: TimeInterval = 15, service: UInt64 = 0) async throws -> (Int, Any) {
        let (status, data) = try await unary(verb: verb, path: path, body: body, timeout: timeout, service: service)
        if data.isEmpty { return (status, NSNull()) }
        let obj = (try? JSONSerialization.jsonObject(with: data))
            ?? String(decoding: data, as: UTF8.self)
        return (status, obj)
    }

    private static func unwrapResult(_ val: Any) throws -> Any {
        if let d = val as? [String: Any] {
            if (d["ok"] as? Bool) == false {
                throw MuseProtoError.fallback(Self.errorDetail(d))
            }
            return d["result"] ?? val
        }
        return val
    }

    private static func errorDetail(_ d: [String: Any]) -> String {
        for key in ["error", "message", "detail", "reason"] {
            if let s = d[key] as? String, !s.isEmpty { return s }
            if let sub = d[key] as? [String: Any] {
                let inner = errorDetail(sub)
                if !inner.isEmpty && inner != "服务端返回错误" { return inner }
            }
        }
        return "服务端返回错误"
    }

    // MARK: 会话 / 历史

    /// 递归找 Muse 本体名字段（不拿用户 display_name 冒充，除非在 agent/identity 对象内）。
    static func extractAgentName(_ v: Any, depth: Int = 0) -> String? {
        guard depth < 6 else { return nil }
        let agentKeys = ["muse_name", "museName", "agent_name", "agentName",
                         "assistant_name", "assistantName", "persona_name", "personaName"]
        if let d = v as? [String: Any] {
            for k in agentKeys {
                if let s = (d[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty, s.count <= 40 { return s }
            }
            for k in ["identity", "persona", "agent", "muse", "assistant"] {
                if let sub = d[k] as? [String: Any],
                   let s = (sub["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty, s.count <= 40 { return s }
            }
            for val in d.values {
                if let r = extractAgentName(val, depth: depth + 1) { return r }
            }
        } else if let a = v as? [Any] {
            for val in a {
                if let r = extractAgentName(val, depth: depth + 1) { return r }
            }
        }
        return nil
    }

    func sessionList() async throws -> [MuseSessionInfo] {
        let (status, val) = try await unaryJSON(verb: "GET", path: "/api/session/list",
                                                timeout: 12)
        guard (200..<300).contains(status) else {
            throw MuseProtoError.fallback("拉会话列表失败（HTTP \(status)）")
        }
        let root = try Self.unwrapResult(val)
        if let n = Self.extractAgentName(root) { agentDisplayName = n }
        var rows: [[String: Any]] = []
        if let d = root as? [String: Any] {
            if let s = d["sessions"] as? [[String: Any]] { rows = s }
            else if let inner = d["data"] as? [String: Any],
                    let s = inner["sessions"] as? [[String: Any]] { rows = s }
        } else if let arr = root as? [[String: Any]] {
            rows = arr
        }
        return rows.compactMap { row in
            if (row["archived"] as? Bool) == true || (row["deleted"] as? Bool) == true {
                return nil
            }
            guard let id = (row["session_id"] as? String) ?? (row["id"] as? String),
                  !id.isEmpty else { return nil }
            let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespaces)
            let updated = Self.parseDate(row["updated_at"] ?? row["last_message_at"]
                                         ?? row["modified_at"] ?? row["created_at"])
            let unread = (row["unread_count"] as? NSNumber)?.intValue
                ?? (row["unread"] as? NSNumber)?.intValue ?? 0
            return MuseSessionInfo(id: id,
                                   title: (title?.isEmpty == false) ? title! : "未命名会话",
                                   updatedAt: updated, unread: unread)
        }
    }

    static func parseDate(_ v: Any?) -> Date? {
        if let n = v as? NSNumber {
            let t = n.doubleValue
            return Date(timeIntervalSince1970: t > 1e12 ? t / 1000 : t)
        }
        if let str = v as? String, !str.isEmpty {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: str) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: str)
        }
        return nil
    }

    /// 空间列表（协议 /spaces，拉不到返回空，界面显示干净空状态）
    func spacesList() async -> [MuseSpaceInfo] {
        guard let (status, val) = try? await unaryJSON(verb: "GET", path: "/spaces",
                                                       timeout: 12),
              (200..<300).contains(status),
              let root = try? Self.unwrapResult(val) else { return [] }
        var rows: [[String: Any]] = []
        if let d = root as? [String: Any] {
            for key in ["spaces", "items", "data", "results"] {
                if let a = d[key] as? [[String: Any]] { rows = a; break }
            }
        } else if let a = root as? [[String: Any]] { rows = a }
        return rows.compactMap { row in
            guard let id = (row["id"] as? String) ?? (row["space_id"] as? String)
                    ?? (row["slug"] as? String), !id.isEmpty else { return nil }
            let title = ((row["title"] as? String) ?? (row["name"] as? String) ?? "")
                .trimmingCharacters(in: .whitespaces)
            let sub = ((row["description"] as? String) ?? (row["subtitle"] as? String) ?? "")
                .trimmingCharacters(in: .whitespaces)
            return MuseSpaceInfo(id: id, title: title.isEmpty ? "未命名空间" : title,
                                 subtitle: sub)
        }
    }

    func startSession() async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "method": "/api/session/start",
            "params": ["origin": "fresh", "lifecycle": "persistent"],
        ])
        let (status, val) = try await unaryJSON(verb: "POST", path: "/session/start",
                                                body: body, timeout: 15)
        guard (200..<300).contains(status) else {
            throw MuseProtoError.fallback("新建会话失败（HTTP \(status)）")
        }
        _ = try Self.unwrapResult(val)
        if let id = Self.extractSessionId(val) { return id }
        throw MuseProtoError.fallback("新建会话未返回 session_id")
    }

    private static func extractSessionId(_ val: Any) -> String? {
        var candidates: [[String: Any]] = []
        if let d = val as? [String: Any] {
            candidates.append(d)
            if let r = d["result"] as? [String: Any] {
                candidates.append(r)
                if let s = r["session"] as? [String: Any] { candidates.append(s) }
                if let s = r["data"] as? [String: Any] { candidates.append(s) }
            }
            if let s = d["session"] as? [String: Any] { candidates.append(s) }
            if let s = d["data"] as? [String: Any] { candidates.append(s) }
        }
        for obj in candidates {
            if let id = (obj["session_id"] as? String) ?? (obj["id"] as? String),
               !id.trimmingCharacters(in: .whitespaces).isEmpty {
                return id
            }
        }
        return nil
    }

    static func extractText(_ val: Any?) -> String? {
        if let s = val as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let arr = val as? [Any] {
            var parts: [String] = []
            for item in arr {
                if let obj = item as? [String: Any] {
                    let type = (obj["type"] as? String ?? "").lowercased()
                    if ["thinking", "reasoning", "tool_call", "tool_use"].contains(type) {
                        continue
                    }
                    if let t = obj["text"] as? String,
                       !t.trimmingCharacters(in: .whitespaces).isEmpty {
                        parts.append(t.trimmingCharacters(in: .whitespaces))
                    }
                } else if let s = item as? String,
                          !s.trimmingCharacters(in: .whitespaces).isEmpty {
                    parts.append(s.trimmingCharacters(in: .whitespaces))
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    private static func entryText(_ entry: [String: Any]) -> String? {
        let payload = entry["payload"] as? [String: Any]
        return extractText(entry["display_text"])
            ?? extractText(payload?["display_text"])
            ?? extractText(entry["content"])
            ?? extractText(payload?["content"])
            ?? extractText(entry["text"])
            ?? extractText(payload?["text"])
    }

    private static func entryRole(_ entry: [String: Any]) -> String {
        let event = (entry["event"] as? String) ?? (entry["event_name"] as? String) ?? ""
        let role = ((entry["role"] as? String)
                    ?? (event.isEmpty ? nil : event)
                    ?? (entry["type"] as? String) ?? "").lowercased()
        if event.lowercased() == "message.user" || role.hasSuffix(".user") { return "user" }
        if role.hasSuffix(".assistant") { return "assistant" }
        return role
    }

    func history(sessionId: String?, limit: Int = 30) async throws -> [MuseHistoryMessage] {
        var path = "/chat/history?limit=\(max(1, limit))"
        if let sid = sessionId, !sid.isEmpty {
            let enc = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
            path += "&session_id=\(enc)"
        }
        let (status, val) = try await unaryJSON(verb: "GET", path: path, timeout: 12)
        guard (200..<300).contains(status) else {
            throw MuseProtoError.fallback("拉历史失败（HTTP \(status)）")
        }
        let root = try Self.unwrapResult(val)
        var entries: [[String: Any]] = []
        if let d = root as? [String: Any] {
            if let e = d["chat_events"] as? [[String: Any]] { entries = e }
            else if let inner = d["data"] as? [String: Any],
                    let e = inner["chat_events"] as? [[String: Any]] { entries = e }
            else if let e = d["messages"] as? [[String: Any]] { entries = e }
            else if let e = d["items"] as? [[String: Any]] { entries = e }
        } else if let arr = root as? [[String: Any]] {
            entries = arr
        }
        let seqs = entries.compactMap { ($0["seq"] as? NSNumber)?.intValue }
        if seqs.count >= 2, let first = seqs.first, let last = seqs.last, first > last {
            entries.sort {
                (($0["seq"] as? NSNumber)?.intValue ?? Int.max)
                    < (($1["seq"] as? NSNumber)?.intValue ?? Int.max)
            }
        }
        let widgets = Self.collectWidgets(entries)
        // 已被正文标记引用的 widget 不再单独成卡，避免候选卡重复出现
        var referenced = Set<String>()
        for entry in entries {
            if let t = Self.entryText(entry) {
                for wid in widgets.keys where t.contains("[[hatch_widget:\(wid)]]") {
                    referenced.insert(wid)
                }
            }
        }
        var out: [MuseHistoryMessage] = []
        var seen = Set<String>()
        for entry in entries {
            var role = Self.entryRole(entry)
            if role != "user" && role != "assistant" {
                // 纯 widget 条目角色可能不是 assistant，有卡就按助手消息显示
                if Self.collectWidgets([entry]).isEmpty
                    && Self.collectMedia([entry]).isEmpty { continue }
                role = "assistant"
            }
            // 子代理事件不进主对话框
            let payload = entry["payload"] as? [String: Any]
            let lane = (entry["stream_lane"] as? String) ?? (payload?["stream_lane"] as? String)
            if lane == "subagent" { continue }
            var rawText = Self.entryText(entry)
            if rawText == nil {
                // 纯 widget 条目（如头像候选卡）没有正文，也要成卡显示，不能吞
                let own = Self.collectWidgets([entry]).keys
                    .filter { !referenced.contains($0) }.sorted()
                if !own.isEmpty {
                    rawText = own.map { "[[hatch_widget:\($0)]]" }.joined(separator: "\n")
                    own.forEach { referenced.insert($0) }
                } else if !Self.collectMedia([entry]).isEmpty {
                    rawText = ""
                }
            }
            guard let rawText else { continue }
            var text = Self.cleanImageMarkers(Self.applyWidgets(rawText, widgets))
            text = Self.appendMedia(text, Self.collectMedia([entry]))
            let mid = (entry["message_id"] as? String) ?? (entry["id"] as? String)
                ?? UUID().uuidString
            if seen.contains(mid) { continue }
            seen.insert(mid)
            let date = Self.parseDate(entry["created_at"] ?? entry["timestamp"]
                                      ?? entry["ts"] ?? payload?["created_at"]
                                      ?? payload?["timestamp"])
            out.append(MuseHistoryMessage(id: mid, mine: role == "user", text: text, date: date))
        }
        return out
    }

    /// 用户消息里的 [image:image/jpeg workspace/...] 原始标记转 sandbox 链接，
    /// UI 渲染成图片；没路径的标记直接删掉，不露原始代码。
    static func cleanImageMarkers(_ text: String) -> String {
        var out = text
        while let m = out.range(of: #"\[image:[^\]]*\]"#, options: .regularExpression) {
            let inner = String(out[m])
            if let pm = inner.range(of: #"(workspace/[^\]\s]+|sandbox://[^\]\s]+)"#,
                                    options: .regularExpression) {
                let path = String(inner[pm])
                let link = path.hasPrefix("sandbox://") ? path : "sandbox://\(path)"
                out.replaceSubrange(m, with: "\n\(link)\n")
            } else {
                out.replaceSubrange(m, with: "")
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func activityCode(_ payload: [String: Any]?) -> String {
        ((payload?["activity_code"] as? String)
         ?? (payload?["status"] as? String)
         ?? (payload?["state"] as? String)
         ?? (payload?["phase"] as? String)
         ?? (payload?["activity"] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func toolName(_ ev: [String: Any], _ payload: [String: Any]?) -> String {
        for c in [payload, ev] {
            for key in ["tool_name", "toolName", "name", "tool", "action_type"] {
                if let v = c?[key] as? String, !v.isEmpty { return v.lowercased() }
                if let sub = c?[key] as? [String: Any],
                   let v = sub["name"] as? String, !v.isEmpty { return v.lowercased() }
            }
        }
        return ""
    }

    // MARK: 订阅 + 发消息流式

    func subscribe(sessionId: String?) async throws {
        let key = sessionId ?? ""
        // 同 session 已常驻订阅就不再重复订（重复订阅 stream 1 会重置订阅流）
        if connected, subscribedKey == key { return }
        var obj: [String: Any] = ["delta_stream": true]
        if let sid = sessionId, !sid.isEmpty { obj["session_id"] = sid }
        let body = try JSONSerialization.data(withJSONObject: obj)
        // 与上游一致：订阅 ack 等 1.2 秒，超时视为已订阅（事件照常从 stream 1 来）
        let err: String? = await withCheckedContinuation { cont in
            let once = ResumeOnce()
            queue.async {
                self.subscribeAck = { e in
                    if once.claim() { cont.resume(returning: e) }
                }
                do {
                    try self.sendRequest(streamId: 1, verb: "POST",
                                         path: "/chat/subscribe", body: body)
                } catch {
                    self.subscribeAck = nil
                    if once.claim() { cont.resume(returning: error.localizedDescription) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.queue.async { self?.subscribeAck = nil }
                if once.claim() { cont.resume(returning: nil) }
            }
        }
        if let err {
            lastDiagnostic = "订阅失败：\(err)"
            throw MuseProtoError.fallback("订阅失败：\(err)")
        }
        subscribedKey = key
    }

    /// 发一句话，流式回调累计文本；返回最终文本。失败抛错，调用方回退网页。
    func sendChat(text: String, sessionId: String?,
                  imageJPEG: Data? = nil,
                  onDelta: @escaping (String) -> Void,
                  onStatus: @escaping (String) -> Void) async throws -> String {
        // 基线：发送前已有助手文本集合，超时兜底时靠历史找新回复
        let baselineTexts = Set(((try? await history(sessionId: sessionId, limit: 30)) ?? [])
            .filter { !$0.mine }.map { $0.text })

        try await subscribe(sessionId: sessionId)

        let nodeId = UUID().uuidString.lowercased()
        var items: [[String: Any]] = [["type": "text", "text": text]]
        if let imageJPEG {
            // 上游同款：图片内联 data_base64（protocol_muse.rs upload_muse_attachments）
            items.append(["type": "image", "mime_type": "image/jpeg",
                          "data_base64": imageJPEG.base64EncodedString(),
                          "filename": "photo.jpg"])
        }
        var chatObj: [String: Any] = [
            "items": items,
            "node_id": nodeId,
            "capabilities": ["delta_stream"],
        ]
        if let sid = sessionId, !sid.isEmpty { chatObj["session_id"] = sid }
        let chatBody = try JSONSerialization.data(withJSONObject: chatObj)
        let streamId: UInt64 = queue.sync {
            let id = nextStreamId
            nextStreamId += 1
            return id
        }

        let result: String = try await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce()
            var reply = ""
            var bubble = ""
            var widgets: [String: MuseWidget] = [:]
            var mediaItems: [MuseMediaItem] = []
            func rendered(_ t: String) -> String {
                Self.appendMedia(Self.applyWidgets(t, widgets), mediaItems)
            }
            var sawDone = false
            var settleTimer: DispatchWorkItem? = nil

            func finish(_ value: Result<String, Error>) {
                settleTimer?.cancel()
                queue.async { self.chatEventHandler = nil }
                if once.claim() {
                    switch value {
                    case .success(let s): cont.resume(returning: s)
                    case .failure(let e): cont.resume(throwing: e)
                    }
                }
            }
            func scheduleSettle() {
                settleTimer?.cancel()
                let item = DispatchWorkItem {
                    if sawDone || !reply.isEmpty {
                        finish(.success(rendered(reply)))
                    }
                }
                settleTimer = item
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.0, execute: item)
            }

            queue.async {
                self.chatEventHandler = { ev in
                    for (k, v) in Self.collectWidgets([ev]) { widgets[k] = v }
                    for item in Self.collectMedia([ev], excludeUserUploads: true)
                    where !mediaItems.contains(where: { $0.source == item.source }) {
                        mediaItems.append(item)
                    }
                    let name = ((ev["event"] as? String)
                                ?? (ev["event_name"] as? String) ?? "").lowercased()
                    let payload = ev["payload"] as? [String: Any]
                    let lane = (ev["stream_lane"] as? String)
                        ?? (payload?["stream_lane"] as? String)
                    if lane == "subagent" { return }
                    if let sid = sessionId, !sid.isEmpty,
                       let evSid = (ev["session_id"] as? String)
                        ?? (payload?["session_id"] as? String),
                       evSid != sid { return }

                    switch name {
                    case "_stream_error":
                        let reason = ev["reason"] as? String ?? "流式连接出错"
                        if reply.isEmpty {
                            finish(.failure(MuseProtoError.fallback(reason)))
                        } else {
                            finish(.success(rendered(reply)))
                        }
                    case "delta.message_start":
                        bubble = ""
                        settleTimer?.cancel()
                    case "delta.text_append":
                        guard let t = payload?["text"] as? String, !t.isEmpty else { return }
                        // 服务端有时发累计文本、有时发增量：能剥前缀就剥
                        var chunk = t
                        if bubble.count >= 4 {
                            if t == bubble { return }
                            if t.hasPrefix(bubble) { chunk = String(t.dropFirst(bubble.count)) }
                        }
                        if chunk.isEmpty { return }
                        if sawDone && !reply.isEmpty && !reply.hasSuffix("\n") {
                            reply += "\n\n"
                            sawDone = false
                        }
                        reply += chunk
                        bubble += chunk
                        onDelta(rendered(reply))
                        settleTimer?.cancel()
                    case "delta.message_done", "message.assistant":
                        let finalText = Self.extractText(ev["display_text"])
                            ?? Self.extractText(payload?["display_text"])
                            ?? Self.extractText(payload?["content"])
                        if let finalText, finalText.count > reply.count {
                            reply = finalText
                            onDelta(rendered(reply))
                        }
                        sawDone = true
                        if !mediaItems.isEmpty { onDelta(rendered(reply)) }
                        scheduleSettle()
                    case "agent.status":
                        let code = Self.activityCode(payload)
                        if !code.isEmpty { onStatus(code) }
                        if sawDone { scheduleSettle() }
                    default:
                        // tool.* / message.tool：带工具名上报，UI 映射中文任务提示
                        if name.hasPrefix("tool.") || name == "message.tool"
                            || name == "message.part" {
                            let terminal = ["result", "done", "complete", "finish",
                                            "end", "error", "fail", "cancel"]
                                .contains { name.contains($0) }
                            if !terminal {
                                onStatus("tool:" + Self.toolName(ev, payload))
                            }
                        }
                    }
                }
                do {
                    try self.sendRequest(streamId: streamId, verb: "POST",
                                         path: "/chat/stream", body: chatBody)
                } catch {
                    finish(.failure(error))
                }
            }
            // 硬超时 240 秒：有文本就交文本，没有就报错走历史兜底
            DispatchQueue.global().asyncAfter(deadline: .now() + 240) {
                if reply.isEmpty {
                    finish(.failure(MuseProtoError.fallback("等回复超时")))
                } else {
                    finish(.success(rendered(reply)))
                }
            }
        }

        if !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return result
        }
        // 历史兜底：流式没拿到文本时，从历史里找发送后新增的助手回复
        if let hist = try? await history(sessionId: sessionId, limit: 30),
           let fresh = hist.last(where: { !$0.mine && !baselineTexts.contains($0.text) }) {
            onDelta(fresh.text)
            return fresh.text
        }
        throw MuseProtoError.fallback("没收到回复文本查看")
    }

    // MARK: 媒体附件收集（图片/视频/音频/文件）
    struct MuseMediaItem { let kind: String; let name: String; let source: String }

    static func mediaKind(source: String, mime: String?, type: String?) -> String {
        let m = (mime ?? "").lowercased()
        if m.hasPrefix("image/") { return "image" }
        if m.hasPrefix("video/") { return "video" }
        if m.hasPrefix("audio/") { return "audio" }
        let clean = source.split(separator: "?").first.map(String.init) ?? source
        let ext = (clean as NSString).pathExtension.lowercased()
        if ["jpg","jpeg","png","webp","gif","heic","bmp","svg"].contains(ext) { return "image" }
        if ["mp4","mov","m4v","webm","mkv"].contains(ext) { return "video" }
        if ["mp3","m4a","wav","ogg","aac","flac"].contains(ext) { return "audio" }
        let t = (type ?? "").lowercased()
        if t.contains("image") || t == "media" { return "image" }
        if t.contains("video") { return "video" }
        if t.contains("audio") || t.contains("voice") { return "audio" }
        return "file"
    }

    /// 媒体来源规范化键：同一文件不同表示(sandbox/workspace/fs/raw/http
    /// 带查询参数)归一到同一键，三层去重共用，治一图变四图。
    static func canonicalMediaKey(_ source: String) -> String {
        var s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("data:") { return "data:\(s.count)-\(s.prefix(64))" }
        s = s.split(separator: "?").first.map(String.init) ?? s
        s = s.split(separator: "#").first.map(String.init) ?? s
        s = s.removingPercentEncoding ?? s
        for pre in ["sandbox://", "/fs/raw/", "/media/raw/", "fs/raw/", "media/raw/"] {
            if let r = s.range(of: pre) { s = String(s[r.upperBound...]); break }
        }
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            if let u = URL(string: s) { s = u.path }
        }
        while s.hasPrefix("/") { s.removeFirst() }
        if s.hasPrefix("home/"), let r = s.range(of: "workspace/") {
            s = String(s[r.lowerBound...])
        }
        if s.hasPrefix("workspace/") { s = String(s.dropFirst("workspace/".count)) }
        return s.lowercased()
    }

    /// 递归收集结构化媒体字段（attachments/resources/images/files/media 等），
    /// 正文里的 sandbox 链接由 UI 层分类渲染，这里不重复收。
    static func collectMedia(_ roots: [Any], excludeUserUploads: Bool = false) -> [MuseMediaItem] {
        var out: [MuseMediaItem] = []
        var seen = Set<String>()
        func push(kind: String, name: String, source: String) {
            let src = source.trimmingCharacters(in: .whitespaces)
            guard !src.isEmpty, out.count < 24 else { return }
            if excludeUserUploads,
               src.lowercased().contains("workspace/user/files/") { return }
            let key = canonicalMediaKey(src)
            guard seen.insert(key).inserted else { return }
            let fallback = (src.split(separator: "?").first.map(String.init) ?? src)
            let nm = name.isEmpty ? (fallback as NSString).lastPathComponent : name
            out.append(MuseMediaItem(kind: kind,
                                     name: nm.isEmpty ? "附件" : nm, source: src))
        }
        func str(_ d: [String: Any], _ keys: [String]) -> String? {
            for k in keys {
                if let v = d[k] as? String,
                   !v.trimmingCharacters(in: .whitespaces).isEmpty { return v }
                if let sub = d[k] as? [String: Any],
                   let v = sub["url"] as? String, !v.isEmpty { return v }
            }
            return nil
        }
        func scan(_ v: Any, depth: Int) {
            if depth > 10 || out.count >= 24 { return }
            if let arr = v as? [Any] {
                for item in arr { scan(item, depth: depth + 1) }
                return
            }
            guard let d = v as? [String: Any] else { return }
            let type = str(d, ["type", "kind"]) ?? ""
            // 候选卡等 widget 的图片不算附件，避免和候选网格重复
            if type.lowercased() == "image_options" || d["widget_id"] != nil { return }
            let mime = str(d, ["mime_type", "media_type", "content_type", "mimeType"])
            let name = str(d, ["filename", "file_name", "name", "title", "alt", "label"]) ?? ""
            // metadata.file_paths（工具产物）
            if let meta = d["metadata"] as? [String: Any],
               let paths = meta["file_paths"] as? [String] {
                for path in paths {
                    push(kind: mediaKind(source: path, mime: nil,
                                         type: str(meta, ["file_type"])),
                         name: "", source: path)
                }
            }
            if let paths = d["media_paths"] as? [String] {
                for path in paths {
                    push(kind: mediaKind(source: path, mime: mime, type: type),
                         name: "", source: path)
                }
            }
            var handled = false
            if let b64 = str(d, ["data_base64", "b64_json", "base64"]) {
                let src = b64.hasPrefix("data:") ? b64
                    : "data:\(mime ?? "image/png");base64,\(b64)"
                push(kind: mediaKind(source: src, mime: mime, type: type),
                     name: name, source: src)
                handled = true
            }
            if !handled,
               let url = str(d, ["url", "image_url", "data_url", "href", "src", "uri",
                                  "file_url", "download_url", "media_url", "video_url",
                                  "audio_url"]) {
                let kind = mediaKind(source: url, mime: mime, type: type)
                let mediaTyped = ["image","image_url","video","audio","file","file_ref",
                                  "attachment","artifact","media"].contains(type.lowercased())
                if url.hasPrefix("data:") || url.hasPrefix("sandbox://")
                    || url.contains("/fs/raw/") || url.contains("/media/raw/")
                    || url.hasPrefix("workspace/") || url.hasPrefix("/home/")
                    || (url.hasPrefix("http") && (mediaTyped || kind != "file")) {
                    push(kind: kind, name: name, source: url)
                    handled = true
                }
            }
            if !handled,
               let path = str(d, ["path", "file_path", "fs_path", "local_path",
                                   "relative_path", "image_path", "media_path",
                                   "video_path", "audio_path", "output_path"]) {
                let kind = mediaKind(source: path, mime: mime, type: type)
                let mediaTyped = ["image","video","audio","file","file_ref",
                                  "attachment","artifact","media"].contains(type.lowercased())
                if mediaTyped || kind != "file" || path.hasPrefix("workspace/")
                    || path.hasPrefix("sandbox://") || path.contains("/fs/raw/") {
                    push(kind: kind, name: name, source: path)
                    handled = true
                }
            }
            if !handled, let variants = d["variants"] as? [String: Any],
               let u = str(variants, ["original", "thumbnail"]), u.hasPrefix("http") {
                push(kind: mediaKind(source: u, mime: mime, type: type),
                     name: name, source: u)
            }
            for (k, val) in d where k != "text" && k != "display_text"
                && k != "widgets" && k != "presentations" {
                scan(val, depth: depth + 1)
            }
        }
        for r in roots { scan(r, depth: 0) }
        return out
    }

    /// 把媒体拼成 UI 标记块附在正文后（正文已含同源链接的不重复）。
    static func appendMedia(_ text: String, _ items: [MuseMediaItem]) -> String {
        var seenKeys = Set<String>()
        let fresh = items.filter { item in
            let key = canonicalMediaKey(item.source)
            guard seenKeys.insert(key).inserted else { return false }
            // 正文已含同源(任一表示)不再附块
            let base = (key as NSString).lastPathComponent
            return !text.contains(item.source) && !text.contains(key)
                && (base.isEmpty || !text.lowercased().contains(base))
        }
        guard !fresh.isEmpty else { return text }
        let block = "[[muse_media]]\n"
            + fresh.map { "\($0.kind)\t\($0.name.replacingOccurrences(of: "\t", with: " "))\t\($0.source)" }
                .joined(separator: "\n")
            + "\n[[/muse_media]]"
        return text.isEmpty ? block : text + "\n\n" + block
    }

    // MARK: widget（选项 / 头像候选图 / 文本 / 占位）
    // kind 与字段依据上游叠号 parse_muse_widget_entry：
    // option/options/choice/quick_reply -> data.options[].label
    // image_options -> data.images[]（label/title/caption/name + 图片来源字段）
    // idea/generic_list、text_with_button -> 文本；其余给占位卡，绝不吞掉。
    enum MuseWidget {
        case options([String])
        case imageOptions([(label: String, source: String)])
        case text(String)
        case placeholder
    }

    static func looksLikeImageSource(_ v: String) -> Bool {
        let t = v.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("data:image") { return true }
        let clean = (t.split(separator: "?").first.map(String.init) ?? t).lowercased()
        let exts = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".heic"]
        guard exts.contains(where: { clean.hasSuffix($0) }) else { return false }
        return t.hasPrefix("http") || t.hasPrefix("sandbox://")
            || t.hasPrefix("workspace/") || t.contains("/avatars/")
            || t.contains("avatar-options")
    }

    /// 递归收集条目里所有图片来源字符串（去重、保序、上限 8）。
    static func deepImageSources(_ root: Any) -> [String] {
        var out: [String] = []
        func scan(_ v: Any, _ depth: Int) {
            if depth > 9 || out.count >= 8 { return }
            if let str = v as? String {
                if looksLikeImageSource(str),
                   !out.contains(where: { canonicalMediaKey($0) == canonicalMediaKey(str) }) {
                    out.append(str)
                }
            } else if let d = v as? [String: Any] {
                for (_, val) in d { scan(val, depth + 1) }
            } else if let a = v as? [Any] {
                for el in a { scan(el, depth + 1) }
            }
        }
        scan(root, 0)
        return out
    }

    static func collectWidgets(_ roots: [Any]) -> [String: MuseWidget] {
        var out: [String: MuseWidget] = [:]
        func scan(_ v: Any, depth: Int) {
            if depth > 8 { return }
            if let d = v as? [String: Any] {
                if let (wid, w) = parseWidgetEntry(d) { out[wid] = w }
                // widgets/presentations 字典形态：key 即 widget_id（上游同款）
                for key in ["widgets", "presentations"] {
                    if let dict = d[key] as? [String: Any] {
                        for (wid, val) in dict {
                            if var entry = val as? [String: Any] {
                                if entry["widget_id"] == nil { entry["widget_id"] = wid }
                                if let (_, w) = parseWidgetEntry(entry) { out[wid] = w }
                            }
                        }
                    }
                }
                for (_, val) in d { scan(val, depth: depth + 1) }
            } else if let arr = v as? [Any] {
                for item in arr { scan(item, depth: depth + 1) }
            }
        }
        for r in roots { scan(r, depth: 0) }
        return out
    }

    private static func parseWidgetEntry(_ entry: [String: Any]) -> (String, MuseWidget)? {
        let payload = entry["payload"] as? [String: Any]
        let wid = [payload?["widget_id"], entry["widget_id"],
                   payload?["presentation_id"], entry["presentation_id"]]
            .compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let wid else { return nil }
        let nested = (payload?["widget"] as? [String: Any])
            ?? (entry["widget"] as? [String: Any])
            ?? (payload?["presentation"] as? [String: Any])
            ?? (entry["presentation"] as? [String: Any])
        var dataVal: Any = payload?["data"] ?? entry["data"]
            ?? nested?["data"] ?? nested ?? NSNull()
        if let str = dataVal as? String,
           let obj = try? JSONSerialization.jsonObject(with: Data(str.utf8)) {
            dataVal = obj
        }
        let dd = dataVal as? [String: Any]
        let kind = ((payload?["kind"] as? String) ?? (entry["kind"] as? String)
                    ?? (dd?["kind"] as? String) ?? (dd?["type"] as? String)
                    ?? (payload?["type"] as? String) ?? (entry["type"] as? String)
                    ?? (nested?["kind"] as? String) ?? "").lowercased()
        let titleHint = ((dd?["title"] as? String) ?? (payload?["title"] as? String)
                         ?? (entry["title"] as? String) ?? "").lowercased()

        func clean(_ v: Any?) -> String? {
            guard let s = v as? String else { return nil }
            let t = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return t.isEmpty ? nil : t
        }
        func imageSource(_ item: [String: Any]) -> String {
            for key in ["url", "image_url", "imageUrl", "src", "path", "file_path",
                        "filePath", "thumbnail_url", "thumbnailUrl", "preview_url",
                        "sandbox_url", "uri", "href"] {
                if let v = item[key] as? String, !v.isEmpty { return v }
            }
            for key in ["image", "file", "media", "asset"] {
                if let sub = item[key] as? [String: Any] {
                    let v = imageSource(sub)
                    if !v.isEmpty { return v }
                }
                if let v = item[key] as? String, v.contains("/") { return v }
            }
            // 再深挖一层：任意嵌套字典/数组里像图片路径的字符串
            for (_, val) in item {
                if let sub = val as? [String: Any] {
                    let v = imageSource(sub)
                    if !v.isEmpty { return v }
                } else if let arr = val as? [Any] {
                    for el in arr {
                        if let sub = el as? [String: Any] {
                            let v = imageSource(sub)
                            if !v.isEmpty { return v }
                        }
                    }
                } else if let v = val as? String, Self.looksLikeImageSource(v) {
                    return v
                }
            }
            return ""
        }

        if ["option", "options", "choice", "choices", "quick_reply", "quick_replies"].contains(kind),
           let arr = (dd?["options"] as? [Any]) ?? (dd?["choices"] as? [Any])
                     ?? (dd?["buttons"] as? [Any]) ?? (dd?["items"] as? [Any]) {
            var opts: [String] = []
            for item in arr {
                let label = clean(item as? String)
                    ?? clean((item as? [String: Any])?["label"])
                    ?? clean((item as? [String: Any])?["text"])
                    ?? clean((item as? [String: Any])?["title"])
                    ?? clean((item as? [String: Any])?["value"])
                if let label, !opts.contains(label) { opts.append(label) }
            }
            if !opts.isEmpty { return (wid, .options(opts)) }
        }

        // 头像候选等图片选择卡
        let imageArr = (dd?["images"] as? [Any]) ?? (dd?["image_options"] as? [Any])
            ?? (kind.contains("image") || kind.contains("avatar")
                ? ((dd?["options"] as? [Any]) ?? (dd?["items"] as? [Any])) : nil)
        if kind == "image_options" || kind.contains("avatar") || imageArr != nil,
           let arr = imageArr {
            var cands: [(label: String, source: String)] = []
            for (i, item) in arr.enumerated() {
                if let str = item as? String {
                    cands.append(("选项 \(i + 1)", str))
                    continue
                }
                guard let obj = item as? [String: Any] else { continue }
                let label = clean(obj["label"]) ?? clean(obj["title"])
                    ?? clean(obj["caption"]) ?? clean(obj["name"])
                    ?? clean(obj["value"]) ?? "选项 \(i + 1)"
                cands.append((label, imageSource(obj)))
            }
            if !cands.isEmpty { return (wid, .imageOptions(cands)) }
        }

        if ["idea", "idea_group", "generic_list"].contains(kind) {
            var lines: [String] = []
            if let t = clean(dd?["title"]) { lines.append("**\(t)**") }
            if let t = clean(dd?["summary"]) { lines.append(t) }
            for key in ["items", "ideas"] {
                for item in (dd?[key] as? [[String: Any]]) ?? [] {
                    let t = clean(item["title"]) ?? clean(item["name"]) ?? ""
                    let sub = clean(item["summary"]) ?? clean(item["description"]) ?? ""
                    if !t.isEmpty && !sub.isEmpty { lines.append("- **\(t)**：\(sub)") }
                    else if !t.isEmpty { lines.append("- \(t)") }
                    else if !sub.isEmpty { lines.append("- \(sub)") }
                }
            }
            if !lines.isEmpty { return (wid, .text(lines.joined(separator: "\n"))) }
        }

        if ["text_with_button", "complimentary_subscription"].contains(kind) {
            let box = (dd?["textWithButton"] as? [String: Any])
                ?? (dd?["text_with_button"] as? [String: Any]) ?? dd
            var parts: [String] = []
            if let t = clean(box?["text"]) ?? clean(box?["body"]) ?? clean(box?["title"]) {
                parts.append(t)
            }
            let btn = (box?["button"] as? [String: Any]) ?? box
            if let label = clean(btn?["label"]) ?? clean(btn?["buttonLabel"]) {
                if let url = clean(btn?["url"]) ?? clean(btn?["buttonUrl"]) {
                    parts.append("[\(label)](\(url))")
                } else { parts.append(label) }
            }
            if !parts.isEmpty { return (wid, .text(parts.joined(separator: "\n"))) }
        }

        // 分享虚拟形象之类的分享卡：老板用不上，直接隐藏不占位
        if kind.contains("share") || titleHint.contains("分享") {
            return (wid, .text(""))
        }
        // 字段对不上时的深挖：条目里所有像图片来源的字符串，
        // kind/标题带 image/avatar/choose/候选/选项，或图片>=2 张，就当候选卡渲染
        let deep = Self.deepImageSources(entry)
        let wantsImages = kind.contains("image") || kind.contains("avatar")
            || kind.contains("choose") || kind.contains("option")
            || titleHint.contains("image") || titleHint.contains("choose")
            || titleHint.contains("候选") || titleHint.contains("选项")
        if !deep.isEmpty, wantsImages || deep.count >= 2 {
            return (wid, .imageOptions(deep.enumerated().map {
                (label: "选项 \($0.offset + 1)", source: $0.element)
            }))
        }

        let fallback = [dd?["markdown"], dd?["fallback_text"], dd?["fallbackText"],
                        payload?["display_text"], entry["display_text"],
                        payload?["reply_to_text"], entry["reply_to_text"],
                        dd?["display_text"], dd?["reply_to_text"],
                        dd?["title"], dd?["name"]]
            .compactMap { clean($0) }
            .first { !$0.contains("[[hatch_widget:") }
        if let fallback { return (wid, .text(fallback)) }
        if !kind.isEmpty { return (wid, .placeholder) }
        return (wid, .placeholder)
    }

    /// 把 [[hatch_widget:id]] 换成 UI 可渲染的标记块；解析不到给占位卡，不吞。
    static func applyWidgets(_ text: String, _ widgets: [String: MuseWidget]) -> String {
        guard text.contains("[[hatch_widget:") else { return text }
        var out = text
        while let start = out.range(of: "[[hatch_widget:"),
              let end = out.range(of: "]]", range: start.upperBound..<out.endIndex) {
            let wid = String(out[start.upperBound..<end.lowerBound])
            let replacement: String
            switch widgets[wid] {
            case .options(let opts) where !opts.isEmpty:
                replacement = "\n[[muse_options]]\n"
                    + opts.map { "- \($0)" }.joined(separator: "\n")
                    + "\n[[/muse_options]]\n"
            case .imageOptions(let cands) where !cands.isEmpty:
                replacement = "\n[[muse_image_options]]\n"
                    + cands.map { "\($0.label)\t\($0.source)" }.joined(separator: "\n")
                    + "\n[[/muse_image_options]]\n"
            case .text(let t):
                replacement = "\n\(t)\n"
            default:
                replacement = "\n[[muse_widget_placeholder]]\n"
            }
            out.replaceSubrange(start.lowerBound..<end.upperBound, with: replacement)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: 审批（sentinel 服务，上游 fetch_all_pending_approvals / decide_approval_wire）
    func pendingApprovals() async -> [MuseApproval] {
        guard let (status, val) = try? await unaryJSON(verb: "GET", path: "/approvals",
                                                       timeout: 8, service: 1),
              (200..<300).contains(status) else { return [] }
        var items: [[String: Any]] = []
        func collect(_ v: Any) {
            if let d = v as? [String: Any] {
                for key in ["pending_approvals","approvals","task_approvals","actions","items"] {
                    if let arr = d[key] as? [[String: Any]] { items.append(contentsOf: arr) }
                }
                if let data = d["data"] { collect(data) }
                if let result = d["result"] { collect(result) }
            } else if let arr = v as? [[String: Any]] {
                items.append(contentsOf: arr)
            }
        }
        collect(val)
        var seen = Set<String>()
        return items.compactMap { raw in
            let item = (raw["approval"] as? [String: Any]) ?? raw
            let st = ((item["status"] as? String) ?? "pending").lowercased()
            if ["approved","denied","resolved","expired","cancelled","canceled"].contains(st) {
                return nil
            }
            guard let aid = (item["approval_id"] as? String) ?? (item["approvalId"] as? String)
                    ?? (item["id"] as? String) ?? (item["request_id"] as? String),
                  !aid.isEmpty, seen.insert(aid).inserted else { return nil }
            let title = (item["title"] as? String) ?? (item["summary"] as? String)
                ?? (item["description"] as? String) ?? "需要你的确认"
            let detail = (item["detail"] as? String) ?? (item["command"] as? String)
                ?? (item["destination"] as? String) ?? (item["url"] as? String) ?? ""
            return MuseApproval(id: aid, title: title, detail: detail)
        }
    }

    func decideApproval(id: String, allow: Bool) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "approval_id": id,
            "decision": allow ? "allow_once" : "deny",
            "notification_channel": "ui",
        ])
        let enc = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let (status, _) = try await unaryJSON(verb: "POST",
                                              path: "/approvals/\(enc)/decide",
                                              body: body, timeout: 15, service: 1)
        guard (200..<300).contains(status) || status == 409 else {
            throw MuseProtoError.fallback("操作失败，请重试")
        }
    }

    /// 拉工作区文件原始字节（图片/文件卡片预览），路径形如 workspace/...。
    func fetchRaw(relPath: String) async throws -> Data {
        let enc = relPath.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        let (status, data) = try await unary(verb: "GET", path: "/fs/raw/\(enc)", timeout: 20)
        guard (200..<300).contains(status) else {
            throw MuseProtoError.fallback("文件拉取失败")
        }
        return data
    }
}

struct MuseApproval: Identifiable {
    let id: String
    var title: String
    var detail: String
}
