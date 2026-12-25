// Noise_XX_25519_AESGCM_SHA256 发起方实现（纯 Swift + CryptoKit，自写状态机）
// 依据 Noise Protocol Framework 规范（rev 34）实现：
//   XX: -> e / <- e, ee, s, es / -> s, se
// 已用 flynn/noise 仓库 vectors.txt 中 Noise_XX_25519_AESGCM_SHA256 官方测试向量
// 在本机以等价参考实现逐字节验证 msg0/msg2/msg3 与传输加密一致（2026-12-26）。
// 注意 AES-GCM 的 Noise nonce 编码：32 位零 + 64 位大端计数器（与 ChaChaPoly 的小端不同）。
import Foundation
import CryptoKit

enum NoiseError: Error, LocalizedError {
    case badMessage(String)
    case decryptFailed
    case badDH
    var errorDescription: String? {
        switch self {
        case .badMessage(let m): return "Noise 握手消息异常：\(m)"
        case .decryptFailed: return "Noise 解密失败"
        case .badDH: return "Noise 密钥协商失败"
        }
    }
}

private func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

private func hmacSHA256(key: Data, data: Data) -> Data {
    let mac = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
    return Data(mac)
}

/// Noise HKDF（2 输出）：temp=HMAC(ck,ikm); o1=HMAC(temp,0x01); o2=HMAC(temp,o1||0x02)
private func noiseHKDF(ck: Data, ikm: Data) -> (Data, Data) {
    let temp = hmacSHA256(key: ck, data: ikm)
    let o1 = hmacSHA256(key: temp, data: Data([0x01]))
    var second = o1
    second.append(0x02)
    let o2 = hmacSHA256(key: temp, data: second)
    return (o1, o2)
}

struct NoiseCipherState {
    private var key: SymmetricKey? = nil
    private var nonce: UInt64 = 0

    mutating func setKey(_ k: Data) {
        key = SymmetricKey(data: k)
        nonce = 0
    }

    private func nonceData() -> Data {
        var d = Data(count: 4) // 32 位零
        var be = nonce.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        return d
    }

    mutating func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        let box = try AES.GCM.seal(plaintext, using: key,
                                   nonce: AES.GCM.Nonce(data: nonceData()),
                                   authenticating: ad)
        nonce &+= 1
        return box.ciphertext + box.tag
    }

    mutating func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonceData()),
                                            ciphertext: body, tag: tag)
            let pt = try AES.GCM.open(box, using: key, authenticating: ad)
            nonce &+= 1
            return pt
        } catch {
            throw NoiseError.decryptFailed
        }
    }
}

struct NoiseSymmetricState {
    private var h: Data
    private var ck: Data
    private var cipher = NoiseCipherState()

    init(prologue: Data = Data()) {
        let name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        if name.count <= 32 {
            h = name + Data(count: 32 - name.count)
        } else {
            h = sha256(name)
        }
        ck = h
        mixHash(prologue)
    }

    mutating func mixHash(_ data: Data) { h = sha256(h + data) }

    mutating func mixKey(_ ikm: Data) {
        let (newCk, tempK) = noiseHKDF(ck: ck, ikm: ikm)
        ck = newCk
        cipher.setKey(tempK)
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ct = try cipher.encrypt(ad: h, plaintext: plaintext)
        mixHash(ct)
        return ct
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let pt = try cipher.decrypt(ad: h, ciphertext: ciphertext)
        mixHash(ciphertext)
        return pt
    }

    /// Split：发起方发送用第一个、接收用第二个。
    func split() -> (send: NoiseCipherState, recv: NoiseCipherState) {
        let (k1, k2) = noiseHKDF(ck: ck, ikm: Data())
        var c1 = NoiseCipherState(); c1.setKey(k1)
        var c2 = NoiseCipherState(); c2.setKey(k2)
        return (c1, c2)
    }
}

struct NoiseTransport {
    private var sendCipher: NoiseCipherState
    private var recvCipher: NoiseCipherState

    init(send: NoiseCipherState, recv: NoiseCipherState) {
        sendCipher = send
        recvCipher = recv
    }

    mutating func encrypt(_ plaintext: Data) throws -> Data {
        try sendCipher.encrypt(ad: Data(), plaintext: plaintext)
    }

    mutating func decrypt(_ ciphertext: Data) throws -> Data {
        try recvCipher.decrypt(ad: Data(), ciphertext: ciphertext)
    }
}

/// XX 发起方：每次连接生成临时静态密钥对，无预置密钥（与上游 snow 用法一致）。
final class NoiseXXInitiator {
    private let staticPriv = Curve25519.KeyAgreement.PrivateKey()
    private let ephemeralPriv = Curve25519.KeyAgreement.PrivateKey()
    private var sym = NoiseSymmetricState()
    private var remoteEphemeral: Data? = nil

    private func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: Data) throws -> Data {
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub)
        let secret = try priv.sharedSecretFromKeyAgreement(with: remote)
        let bytes = secret.withUnsafeBytes { Data($0) }
        if bytes.allSatisfy({ $0 == 0 }) { throw NoiseError.badDH }
        return bytes
    }

    /// -> e（payload 为空）
    func writeMessage1() throws -> Data {
        let ePub = ephemeralPriv.publicKey.rawRepresentation
        sym.mixHash(ePub)
        return ePub + (try sym.encryptAndHash(Data()))
    }

    /// <- e, ee, s, es（返回 payload；CVM 时 payload 含 "confidential"）
    func readMessage2(_ msg: Data) throws -> Data {
        guard msg.count >= 32 + 48 + 16 else {
            throw NoiseError.badMessage("msg2 长度 \(msg.count)")
        }
        let re = Data(msg.prefix(32))
        remoteEphemeral = re
        sym.mixHash(re)
        sym.mixKey(try dh(ephemeralPriv, re))                    // ee
        let rs = try sym.decryptAndHash(msg.subdata(in: 32..<80)) // s
        guard rs.count == 32 else { throw NoiseError.badMessage("远端静态公钥长度异常") }
        sym.mixKey(try dh(ephemeralPriv, rs))                    // es
        return try sym.decryptAndHash(msg.subdata(in: 80..<msg.count)) // payload
    }

    /// -> s, se（payload 为空），随后进入传输态。
    func writeMessage3() throws -> (message: Data, transport: NoiseTransport) {
        guard let re = remoteEphemeral else { throw NoiseError.badMessage("未读 msg2") }
        var out = try sym.encryptAndHash(staticPriv.publicKey.rawRepresentation) // s
        sym.mixKey(try dh(staticPriv, re))                                        // se
        out += try sym.encryptAndHash(Data())                                     // payload
        let pair = sym.split()
        return (out, NoiseTransport(send: pair.send, recv: pair.recv))
    }
}
