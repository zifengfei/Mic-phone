import Foundation
import CryptoKit

enum MicphoneWire {
    static let version = 1
    static let defaultPort: UInt16 = 47800
    static let discoveryPort: UInt16 = 47801

    static let frameAudio: UInt8 = 0x10
    static let frameHeartbeat: UInt8 = 0x11
    static let frameControl: UInt8 = 0x12

    /// 控制消息（FrameControl 0x12，UTF-8 文本，两端同一套字符串，大小写敏感）
    static let controlMute = "mute"
    static let controlUnmute = "unmute"
    static let controlStart = "start"
    static let controlStop = "stop"

    /// UDP 发现广播内容（发往 47801）
    static let discoveryMessage = "MICPHONE_DISCOVER"

    /// 长度前缀（4 字节大端）
    static func wrap(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func hmac(key: Data, parts: [Data]) -> Data {
        let symmetric = SymmetricKey(data: key)
        var message = Data()
        for part in parts { message.append(part) }
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symmetric)
        return Data(mac)
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    static func deriveKeys(clientNonce: Data, serverNonce: Data, token: Data) -> (c2s: Data, s2c: Data) {
        let session = hmac(key: token, parts: [clientNonce, serverNonce,
                                              Data("micphone-session-v1".utf8)])
        let c2s = hmac(key: session, parts: [Data("c2s".utf8)])
        let s2c = hmac(key: session, parts: [Data("s2c".utf8)])
        return (c2s, s2c)
    }
}

/// 把字节流切成"长度前缀"的完整帧
final class FrameReader {
    private var buffer = Data()

    func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var frames: [Data] = []

        while buffer.count >= 4 {
            let b = buffer.prefix(4)
            let length = Int(b[b.startIndex]) << 24
                | Int(b[b.startIndex + 1]) << 16
                | Int(b[b.startIndex + 2]) << 8
                | Int(b[b.startIndex + 3])

            guard length > 0, length < 4 * 1024 * 1024 else {
                buffer.removeAll()
                return frames
            }
            guard buffer.count >= 4 + length else { break }

            let start = buffer.startIndex + 4
            let end = start + length
            frames.append(buffer.subdata(in: start..<end))
            buffer.removeSubrange(buffer.startIndex..<end)
        }

        return frames
    }
}

/// AES-256-GCM 加密通道，与电脑端 SecureChannel 完全对称
final class SecureChannel {
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0

    init(c2s: Data, s2c: Data, isServer: Bool) {
        sendKey = SymmetricKey(data: isServer ? s2c : c2s)
        recvKey = SymmetricKey(data: isServer ? c2s : s2c)
    }

    func seal(type: UInt8, payload: Data) throws -> Data {
        sendCounter += 1
        var nonceBytes = Data(count: 12)
        var counter = sendCounter.bigEndian
        withUnsafeBytes(of: &counter) { raw in
            nonceBytes.replaceSubrange(4..<12, with: raw)
        }

        var plain = Data([type])
        plain.append(payload)

        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let sealed = try AES.GCM.seal(plain, using: sendKey, nonce: nonce)
        let bodyLength = 12 + sealed.ciphertext.count + sealed.tag.count

        var frame = Data(capacity: 4 + bodyLength)
        var len = UInt32(bodyLength).bigEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(nonceBytes)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func open(frame: Data) throws -> (type: UInt8, payload: Data) {
        guard frame.count > 28 else { throw NSError(domain: "Micphone", code: -10) }

        let base = frame.startIndex
        let nonceData = frame.subdata(in: base..<(base + 12))
        let tagData = frame.subdata(in: (frame.endIndex - 16)..<frame.endIndex)
        let cipherData = frame.subdata(in: (base + 12)..<(frame.endIndex - 16))

        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherData, tag: tagData)
        let plain = try AES.GCM.open(box, using: recvKey)

        recvCounter += 1
        guard plain.count >= 1 else { throw NSError(domain: "Micphone", code: -11) }
        return (plain[plain.startIndex], plain.dropFirst())
    }
}
