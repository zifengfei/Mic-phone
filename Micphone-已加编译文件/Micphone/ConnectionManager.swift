import Foundation
import Network
import Combine

/// 负责 TCP 连接、握手鉴权、加密推流、断线重连。
final class ConnectionManager: ObservableObject {

    enum Phase: String {
        case idle = "未连接"
        case connecting = "正在连接…"
        case handshaking = "正在握手…"
        case waitingPairing = "请输入电脑上的配对码"
        case streaming = "正在推流"
        case failed = "连接失败"
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var detail: String = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var sentFrames: Int = 0
    @Published private(set) var pairingNeeded = false
    @Published private(set) var interrupted = false

    private var connection: NWConnection?
    private let reader = FrameReader()
    private var channel: SecureChannel?
    private let capture = AudioCapture()

    private var clientNonce = Data()
    private var serverNonce = Data()
    private var host = ""
    private var port: UInt16 = MicphoneWire.defaultPort
    private var pendingPairing = false
    private var manuallyStopped = true
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var heartbeatTimer: Timer?

    private let queue = DispatchQueue(label: "com.micphone.network")

    init() {
        capture.onFrame = { [weak self] payload in
            self?.sendAudio(payload)
        }
        capture.onLevel = { [weak self] value in
            DispatchQueue.main.async { self?.level = value }
        }
        capture.onInterruption = { [weak self] began in
            DispatchQueue.main.async {
                self?.interrupted = began
                self?.detail = began ? "系统占用了麦克风（来电或 Siri），结束后会自动恢复" : "已恢复采集"
            }
        }
        capture.onRouteChange = { [weak self] in
            guard let self, !self.manuallyStopped else { return }
            self.capture.restartIfNeeded()
        }
    }

    // MARK: - 对外操作

    func connect(host: String, port: UInt16) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        manuallyStopped = false
        reconnectAttempt = 0
        startConnection()
    }

    func disconnect() {
        manuallyStopped = true
        reconnectWork?.cancel()
        reconnectWork = nil
        stopStreaming()
        connection?.cancel()
        connection = nil
        update(.idle, "已断开")
    }

    /// 用户在界面上输入配对码后调用
    func submitPairingCode(_ code: String) {
        guard pendingPairing else { return }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6 else {
            update(phase, "配对码应为 6 位数字")
            return
        }

        let deviceId = PeerStore.deviceId
        let proof = MicphoneWire.hmac(key: Data(trimmed.utf8),
                                      parts: [clientNonce, serverNonce, Data(deviceId.utf8)])

        sendJSON([
            "type": "pair",
            "deviceId": deviceId,
            "deviceName": PeerStore.deviceName,
            "proof": proof.base64EncodedString()
        ])
        update(.handshaking, "正在校验配对码…")
    }

    // MARK: - 连接流程

    private func startConnection() {
        guard let nwPort = NWEndpoint.Port(rawValue: port), !host.isEmpty else {
            update(.failed, "请先填写电脑 IP")
            return
        }

        reader.reset()
        channel = nil
        pairingNeeded = false
        clientNonce = MicphoneWire.randomBytes(16)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        connection = conn
        update(.connecting, "连接 \(host):\(port)")

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendHello()
            case .failed(let error):
                self.handleDisconnect("连接失败：\(error.localizedDescription)")
            case .waiting(let error):
                self.update(.connecting, "网络不可用，等待重试（\(error.localizedDescription)）")
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: queue)
        receiveLoop(conn)
    }

    private func sendHello() {
        let deviceId = PeerStore.deviceId
        sendJSON([
            "type": "hello",
            "v": MicphoneWire.version,
            "deviceId": deviceId,
            "deviceName": PeerStore.deviceName,
            "model": PeerStore.modelName,
            "clientNonce": clientNonce.base64EncodedString()
        ])
        update(.handshaking, "已连接，正在握手…")
    }

    private func sendAuth() {
        guard let token = PeerStore.loadToken() else {
            update(.failed, "本机没有配对记录，请重新配对")
            return
        }
        let proof = MicphoneWire.hmac(key: token, parts: [clientNonce, serverNonce])
        sendJSON([
            "type": "auth",
            "deviceId": PeerStore.deviceId,
            "proof": proof.base64EncodedString()
        ])
        update(.handshaking, "正在验证设备…")
    }

    private func handleMessage(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }

        switch type {
        case "challenge":
            guard let nonceText = json["serverNonce"] as? String,
                  let nonce = Data(base64Encoded: nonceText) else {
                handleDisconnect("服务器握手数据异常")
                return
            }
            serverNonce = nonce
            let needPair = json["pairingRequired"] as? Bool ?? true
            if needPair {
                pendingPairing = true
                DispatchQueue.main.async { self.pairingNeeded = true }
                update(.waitingPairing, "请在电脑窗口查看 6 位配对码并输入")
            } else {
                pendingPairing = false
                DispatchQueue.main.async { self.pairingNeeded = false }
                sendAuth()
            }

        case "pairOk":
            guard let tokenText = json["token"] as? String,
                  let token = Data(base64Encoded: tokenText) else {
                handleDisconnect("配对返回数据异常")
                return
            }
            PeerStore.saveToken(token)
            pendingPairing = false
            DispatchQueue.main.async { self.pairingNeeded = false }
            beginStreaming(token: token)

        case "authOk":
            guard let token = PeerStore.loadToken() else {
                handleDisconnect("本机没有配对记录")
                return
            }
            beginStreaming(token: token)

        case "error":
            let text = json["message"] as? String ?? "电脑端返回错误"
            handleDisconnect(text)

        default:
            break
        }
    }

    private func beginStreaming(token: Data) {
        let keys = MicphoneWire.deriveKeys(clientNonce: clientNonce,
                                           serverNonce: serverNonce,
                                           token: token)
        channel = SecureChannel(c2s: keys.c2s, s2c: keys.s2c, isServer: false)
        reconnectAttempt = 0

        do {
            try capture.start()
        } catch {
            handleDisconnect("无法开始采集麦克风：\(error.localizedDescription)")
            return
        }

        update(.streaming, "已连接 \(host)，锁屏后仍会继续传输")
        startHeartbeat()
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, let channel = self.channel, let conn = self.connection else { return }
            do {
                let frame = try channel.seal(type: MicphoneWire.frameHeartbeat, payload: Data())
                conn.send(content: frame, completion: .contentProcessed { _ in })
            } catch { }
        }
    }

    private func sendAudio(_ payload: Data) {
        guard let channel, let conn = connection else { return }
        do {
            let frame = try channel.seal(type: MicphoneWire.frameAudio, payload: payload)
            conn.send(content: frame, completion: .contentProcessed { [weak self] error in
                if error == nil {
                    DispatchQueue.main.async {
                        self?.sentFrames += 1
                    }
                }
            })
        } catch { }
    }

    // MARK: - 收流

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }

            if let data, !data.isEmpty {
                for frame in self.reader.append(data) {
                    self.handleFrame(frame)
                }
            }

            if let error {
                self.handleDisconnect("连接中断：\(error.localizedDescription)")
                return
            }
            if isComplete {
                self.handleDisconnect("电脑端已断开")
                return
            }
            self.receiveLoop(conn)
        }
    }

    private func handleFrame(_ frame: Data) {
        if channel == nil {
            // 握手阶段是明文 JSON
            if let json = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] {
                handleMessage(json)
            }
            return
        }

        guard let channel else { return }
        if let decoded = try? channel.open(frame: frame) {
            switch decoded.type {
            case MicphoneWire.frameHeartbeat:
                break
            case MicphoneWire.frameControl:
                if let text = String(data: decoded.payload, encoding: .utf8) {
                    update(phase, text)
                }
            default:
                break
            }
        }
    }

    // MARK: - 收发辅助

    private func sendJSON(_ object: [String: Any]) {
        guard let conn = connection,
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        conn.send(content: MicphoneWire.wrap(data), completion: .contentProcessed { _ in })
    }

    private func update(_ phase: Phase, _ detail: String) {
        DispatchQueue.main.async {
            self.phase = phase
            self.detail = detail
        }
    }

    private func handleDisconnect(_ reason: String) {
        stopStreaming()
        connection?.cancel()
        connection = nil
        channel = nil

        update(.failed, reason)
        scheduleReconnect()
    }

    private func stopStreaming() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        capture.stop()
        DispatchQueue.main.async { self.level = 0 }
    }

    private func scheduleReconnect() {
        guard !manuallyStopped else { return }
        guard PeerStore.loadToken() != nil else { return }

        reconnectAttempt += 1
        let delay = min(pow(2.0, Double(reconnectAttempt - 1)), 8.0)
        update(.connecting, "\(Int(delay)) 秒后自动重连（第 \(reconnectAttempt) 次）")

        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.manuallyStopped else { return }
            self.startConnection()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
