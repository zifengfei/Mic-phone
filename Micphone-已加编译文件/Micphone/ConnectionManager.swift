import Foundation
import Network
import Combine
import Darwin

/// 麦克风按钮的两种说话方式（设置里切换，UserDefaults 持久化）
enum TalkMode: String, CaseIterable {
    case toggle = "toggle"      // 单击切换：点一下开始，再点一下停止
    case pushToTalk = "push"    // 长按说话：按住开始，松手结束
    var title: String {
        switch self {
        case .toggle: return "点按切换"
        case .pushToTalk: return "长按说话"
        }
    }
}

/// UDP 发现找到的一台电脑
struct DiscoveredPeer: Identifiable, Hashable {
    var id: String { host }
    let serverName: String
    let deviceName: String
    let host: String
    let port: UInt16
}

/// 负责 TCP 连接、握手鉴权、加密推流、断线重连、控制消息、UDP 发现。
final class ConnectionManager: ObservableObject {

    enum Phase: String {
        case idle = "未连接"
        case connecting = "正在连接…"
        case handshaking = "正在握手…"
        case waitingPairing = "请输入电脑上的配对码"
        case streaming = "已连接"
        case failed = "连接失败"
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var detail: String = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var sentFrames: Int = 0
    @Published private(set) var pairingNeeded = false
    @Published private(set) var interrupted = false

    // MARK: v2 状态
    /// 本机静音（I1）：只停发音频帧，不断连接，已发 "mute" 通知电脑
    @Published private(set) var isMuted = false
    /// 电脑端静音（收到 "mute"）：同样只停发音频帧，保持连接和心跳
    @Published private(set) var peerMuted = false
    /// 是否正在说话（I6）：长按按住 / 单击开始后为 true，松手 / 再点一下后为 false
    @Published private(set) var isTalking = false
    /// 说话方式，设置里切换
    @Published var talkMode: TalkMode = {
        TalkMode(rawValue: UserDefaults.standard.string(forKey: "micphone.talkMode") ?? "") ?? .toggle
    }() {
        didSet { UserDefaults.standard.set(talkMode.rawValue, forKey: "micphone.talkMode") }
    }
    /// 麦克风音量（I13）：0.5–2.0 倍，默认 1.0，UserDefaults 持久化；
    /// 每次改动都同步给 AudioCapture（发包前乘增益，见 AudioCapture.micGain）。
    /// float(forKey:) 未存过时返回 0，0 不在合法范围里，当作未设置、取默认 1.0。
    @Published var micGain: Float = {
        let saved = UserDefaults.standard.float(forKey: "micphone.micGain")
        return saved == 0 ? 1.0 : min(2.0, max(0.5, saved))
    }() {
        didSet {
            UserDefaults.standard.set(micGain, forKey: "micphone.micGain")
            capture.micGain = micGain
        }
    }
    /// UDP 发现结果（I4）
    @Published private(set) var discoveredPeers: [DiscoveredPeer] = []
    @Published private(set) var isDiscovering = false
    @Published private(set) var hasSearched = false
    /// Info.plist 里 UIBackgroundModes 是否含 audio（I7，启动时核对一次）
    @Published private(set) var backgroundAudioEnabled = false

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
    /// 是否已进入推流（与 phase 分开的同步标志，供音频线程的发送门控用）
    private var streaming = false
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    /// 心跳用 DispatchSourceTimer（放后台队列；Timer.scheduledTimer 依赖主
    /// RunLoop，锁屏后容易漂移）——I7
    private var heartbeatTimer: DispatchSourceTimer?
    /// 自动重连上限：超过就停下来，显示“已断开，点按重连”，等用户手动重连
    private let maxReconnectAttempts = 5

    private let queue = DispatchQueue(label: "com.micphone.network")

    init() {
        // I7：启动时核对一次后台音频配置是否真的进了 bundle
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] {
            backgroundAudioEnabled = modes.contains("audio")
            print("[Micphone] UIBackgroundModes = \(modes)")
        } else {
            backgroundAudioEnabled = false
            print("[Micphone] 警告：Info.plist 里没有 UIBackgroundModes，后台音频可能失效")
        }
        capture.onFrame = { [weak self] payload in
            self?.sendAudio(payload)
        }
        // I13：didSet 在初始化时不触发，这里把读到的持久化音量推给采集层
        capture.micGain = micGain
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
        streaming = false
        // 手动断开后清掉旧的“没找到电脑”提示，避免残留到下次打开界面
        hasSearched = false
        isTalking = false
        isMuted = false
        peerMuted = false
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

    // MARK: - 静音 / 说话（I1、I6）

    /// 本机静音开关：只停发音频帧、不断连接；发 "mute" / "unmute" 通知电脑。
    func setMuted(_ muted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.streaming else { return }
            guard self.isMuted != muted else { return }
            self.isMuted = muted
            self.sendControl(muted ? MicphoneWire.controlMute : MicphoneWire.controlUnmute)
            self.detail = muted ? "已静音：不断开连接，不发送音频，已通知电脑" : "已取消静音"
            self.refreshGate()
        }
    }

    func toggleMute() { setMuted(!isMuted) }

    /// 开始说话：恢复采集和推流，给电脑发 "start"（静音中则不发，电脑端
    /// 收到 start 时若被静音会忽略，见协议）。
    func startTalking() {
        DispatchQueue.main.async { [weak self] in self?.applyStartTalking() }
    }

    /// 停止说话：暂停采集、保持连接，给电脑发 "stop"。
    func stopTalking() {
        DispatchQueue.main.async { [weak self] in self?.applyStopTalking() }
    }

    /// 统一的说话状态入口：与麦克风按钮共用 isTalking（单一事实来源）。
    /// 开始走和按钮开始时同一条路径（发 "start"），停止走同一条停止路径
    /// （发 "stop"），不断开连接、不停心跳。调用方已在主线程，直接同步改
    /// 状态，避免界面出现“拨过去又弹回来”的闪烁。
    func setTalking(_ talking: Bool) {
        if talking { applyStartTalking() } else { applyStopTalking() }
    }

    private func applyStartTalking() {
        guard streaming else { return }
        guard !isTalking else { return }
        isTalking = true
        if !isMuted && !peerMuted {
            sendControl(MicphoneWire.controlStart)
        }
        refreshGate()
    }

    private func applyStopTalking() {
        guard streaming else { return }
        guard isTalking else { return }
        isTalking = false
        sendControl(MicphoneWire.controlStop)
        refreshGate()
    }

    func toggleTalking() {
        if isTalking { stopTalking() } else { startTalking() }
    }

    /// 采集门控：未推流 / 本机静音 / 电脑端静音 / 未在说话，任一成立就
    /// 暂停采集（引擎保持运行，恢复无延迟），否则恢复采集。
    private func refreshGate() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let suspended = !self.streaming || self.isMuted || self.peerMuted || !self.isTalking
            self.capture.setSuspended(suspended)
            if suspended { self.level = 0 }
        }
    }

    // MARK: - UDP 发现（I4）

    /// 往 47801 发 "MICPHONE_DISCOVER" 广播，收电脑端回复并列出。
    /// 用 BSD socket（NWConnection 不便发局域网广播），2.5 秒收包窗口。
    /// 搜不到时不直接报失败：先试已保存的地址（上次连过的电脑），
    /// 实在连不上才显示“没找到电脑”（见 finishDiscovery）。
    func discoverPeers() {
        guard !isDiscovering else { return }
        DispatchQueue.main.async {
            self.isDiscovering = true
            self.discoveredPeers = []
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [DiscoveredPeer] = []
            let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else {
                DispatchQueue.main.async {
                    self?.finishDiscovery(found: [])
                }
                return
            }
            defer { close(sock) }

            var broadcast: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &broadcast,
                       socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 500_000)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = MicphoneWire.discoveryPort.bigEndian
            addr.sin_addr.s_addr = inet_addr("255.255.255.255")

            let message = Data(MicphoneWire.discoveryMessage.utf8)
            message.withUnsafeBytes { raw in
                var target = addr
                withUnsafePointer(to: &target) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(sock, raw.baseAddress, message.count, 0,
                                   sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &from) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(sock, &buffer, buffer.count, 0, sa, &fromLen)
                    }
                }
                if count <= 0 { break }  // 超时：收包窗口结束
                let ip = String(cString: inet_ntoa(from.sin_addr))
                let data = Data(buffer.prefix(count))
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      json["type"] as? String == "discover" else { continue }
                let peer = DiscoveredPeer(
                    serverName: json["serverName"] as? String ?? ip,
                    deviceName: json["deviceName"] as? String ?? "",
                    host: ip,
                    port: (json["port"] as? NSNumber)?.uint16Value ?? MicphoneWire.defaultPort)
                if !found.contains(peer) { found.append(peer) }
            }

            DispatchQueue.main.async {
                self?.finishDiscovery(found: found)
            }
        }
    }

    /// 发现收尾（主线程调用）。状态只有一个来源：连接状态看 phase，
    /// 搜索结果看 discoveredPeers / hasSearched，且“没找到电脑”只在
    /// 未连接时显示（ContentView 里也按 phase 再 gate 一次）。
    /// 没搜到电脑时先试已保存的地址，试过还连不上才报失败。
    private func finishDiscovery(found: [DiscoveredPeer]) {
        discoveredPeers = found
        isDiscovering = false
        hasSearched = true
        guard found.isEmpty else { return }
        // 已在连接/已连上时不重复尝试，避免把现有连接顶掉
        guard phase == .idle || phase == .failed else { return }
        let savedHost = (UserDefaults.standard.string(forKey: "micphone.host") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savedHost.isEmpty else { return }
        let savedPort = UInt16(UserDefaults.standard.string(forKey: "micphone.port") ?? "")
            ?? MicphoneWire.defaultPort
        detail = "局域网没搜到电脑，正在试上次保存的地址 \(savedHost)…"
        connect(host: savedHost, port: savedPort)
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
        streaming = true
        // 新连接默认：未静音、未说话——用户点麦克风按钮（或长按）才开始推流
        DispatchQueue.main.async {
            self.peerMuted = false
            self.isMuted = false
            self.isTalking = false
            // 连上就清掉“没找到电脑”提示：搜索失败与已连接不再同时出现
            self.hasSearched = false
        }

        do {
            try capture.start()
        } catch {
            handleDisconnect("无法开始采集麦克风：\(error.localizedDescription)")
            return
        }

        update(.streaming, "已连接 \(host)，锁屏后仍会继续传输")
        refreshGate()
        startHeartbeat()
    }

    // MARK: - 心跳（I7：DispatchSourceTimer，后台队列）

    private func startHeartbeat() {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self, let channel = self.channel, let conn = self.connection else { return }
            do {
                let frame = try channel.seal(type: MicphoneWire.frameHeartbeat, payload: Data())
                conn.send(content: frame, completion: .contentProcessed { _ in })
            } catch { }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func sendAudio(_ payload: Data) {
        // 发送门控：静音（本机/电脑端任一）或未在说话时，只停发音频帧，
        // 不断连接、不停心跳。v1 是连上就一直发，v2 按说话状态发。
        guard streaming, !isMuted, !peerMuted, isTalking,
              let channel, let conn = connection else { return }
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

    /// 发控制消息（FrameControl 0x12，UTF-8 文本，两端同一套字符串）
    private func sendControl(_ text: String) {
        guard streaming, let channel, let conn = connection else { return }
        do {
            let frame = try channel.seal(type: MicphoneWire.frameControl,
                                         payload: Data(text.utf8))
            conn.send(content: frame, completion: .contentProcessed { _ in })
        } catch { }
    }

    /// 收电脑端控制消息（与收音频帧同一条接收循环，不另起一套）
    private func handleControl(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch text {
            case MicphoneWire.controlMute:
                // 电脑端静音：停发音频帧，保持连接和心跳
                self.peerMuted = true
                self.detail = "电脑端已静音：已停发音频，连接保持"
                self.refreshGate()
            case MicphoneWire.controlUnmute:
                self.peerMuted = false
                self.detail = "电脑端已取消静音"
                self.refreshGate()
            case MicphoneWire.controlStart:
                // 电脑端要求开始说话：开始/恢复采集和推流
                self.isTalking = true
                self.detail = "电脑端要求开始说话"
                self.refreshGate()
            case MicphoneWire.controlStop:
                // 电脑端要求停止说话：暂停采集，保持连接
                self.isTalking = false
                self.detail = "电脑端要求停止说话，连接保持"
                self.refreshGate()
            default:
                self.detail = "收到未知控制消息：\(text)"
            }
        }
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
                    handleControl(text)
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
        streaming = false
        stopStreaming()
        connection?.cancel()
        connection = nil
        channel = nil

        update(.failed, reason)
        scheduleReconnect()
    }

    private func stopStreaming() {
        streaming = false
        stopHeartbeat()
        capture.stop()
        DispatchQueue.main.async {
            self.level = 0
            self.isTalking = false
        }
    }

    /// 断开后退避重试（1、2、4、8、8 秒），最多 5 次；实在连不上就停下，
    /// 显示“已断开，点按重连”，等用户手动点重连。未配对过的不自动重连。
    private func scheduleReconnect() {
        guard !manuallyStopped else { return }
        guard PeerStore.loadToken() != nil else { return }
        guard reconnectAttempt < maxReconnectAttempts else {
            update(.failed, "已断开，点按重连")
            return
        }

        reconnectAttempt += 1
        let delay = min(pow(2.0, Double(reconnectAttempt - 1)), 8.0)
        update(.connecting, "\(Int(delay)) 秒后自动重连（第 \(reconnectAttempt) 次，共 \(maxReconnectAttempts) 次）")

        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.manuallyStopped else { return }
            self.startConnection()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
