import Foundation
import AVFoundation

/// 采集麦克风 → 转 16kHz 单声道 Int16 → 20ms 分帧交给上层发送。
/// 使用 .record 类别 + 后台音频能力，锁屏和切后台时 AVAudioEngine 会继续运行。
final class AudioCapture {

    static let sampleRate: Double = 16000
    static let samplesPerFrame = 320          // 20ms
    static let bytesPerFrame = samplesPerFrame * 2

    private let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: AudioCapture.sampleRate,
                                             channels: 1,
                                             interleaved: true)!
    private var converter: AVAudioConverter?
    private var pending: [Int16] = []
    private var sequence: UInt32 = 0
    private var running = false

    /// 暂停采集/推流（静音、未说话、对方静音时用）：引擎保持运行，只丢弃
    /// 到达的音频缓冲，不断开会话、不重建引擎，恢复时无启动延迟。
    /// 音频 tap 回调与主线程/网络线程都可能读写，用锁保护。
    private let stateLock = NSLock()
    private var _suspended = false
    var isSuspended: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _suspended
    }
    func setSuspended(_ suspended: Bool) {
        stateLock.lock(); _suspended = suspended; stateLock.unlock()
        if suspended { onLevel?(0) }
    }

    var onFrame: ((Data) -> Void)?
    var onLevel: ((Float) -> Void)?
    /// 系统中断开始/结束（来电、Siri 等）
    var onInterruption: ((Bool) -> Void)?
    var onRouteChange: (() -> Void)?

    /// 麦克风增益（I13）：0.5–2.0 倍，默认 1.0。发包前对 PCM 帧做乘法，
    /// 帧格式（16kHz 单声道 Int16、20ms）不变，电脑端不用改。
    /// 音频 tap 回调与主线程都可能读写，用同一把锁保护。
    private var _micGain: Float = 1.0
    var micGain: Float {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _micGain }
        set { stateLock.lock(); _micGain = min(2.0, max(0.5, newValue)); stateLock.unlock() }
    }

    init() {
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleInterruption(_:)),
                                               name: AVAudioSession.interruptionNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleRouteChange(_:)),
                                               name: AVAudioSession.routeChangeNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleMediaServicesReset(_:)),
                                               name: AVAudioSession.mediaServicesWereResetNotification,
                                               object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start() throws {
        guard !running else { return }

        let session = AVAudioSession.sharedInstance()
        // v2：.playAndRecord + .voiceChat，苹果自带降噪和回声消除。
        // 采样率/帧长不变：转换器仍输出 16kHz 单声道 Int16、20ms 一帧。
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.allowBluetooth, .mixWithOthers])
        try session.setActive(true, options: [])

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "Micphone", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "拿不到麦克风输入格式，请确认已授权麦克风"])
        }

        guard let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "Micphone", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建音频转换器"])
        }
        conv.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
        converter = conv

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }

        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        setSuspended(false)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        pending.removeAll()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// 来电/Siri 结束后尝试恢复采集
    func restartIfNeeded() {
        guard !running else { return }
        do { try start() } catch {
            onInterruption?(false)
        }
    }

    // MARK: - 内部

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard running, !isSuspended, let converter else { return }

        let ratio = AudioCapture.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 128
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, statusPtr in
            if supplied {
                statusPtr.pointee = .noDataNow
                return nil
            }
            supplied = true
            statusPtr.pointee = .haveData
            return buffer
        }

        guard status != .error, out.frameLength > 0, let channel = out.int16ChannelData?[0] else { return }

        let count = Int(out.frameLength)
        var energy: Float = 0
        // I13：先乘增益、再算电平——电平表显示增益后的实际发送电平。
        // 增益只作用于待发帧里的采样值，帧格式/采样率/声道都不变。
        let gain = micGain
        pending.reserveCapacity(pending.count + count)
        for i in 0..<count {
            let amplified = max(-32768, min(32767, Float(channel[i]) * gain))
            let sample = Int16(amplified)
            pending.append(sample)
            energy += abs(Float(sample) / 32768.0)
        }
        onLevel?(min(1.0, energy / Float(max(count, 1)) * 4))

        drainFrames()
    }

    private func drainFrames() {
        while pending.count >= AudioCapture.samplesPerFrame {
            var payload = Data(capacity: 4 + AudioCapture.bytesPerFrame)
            var seq = sequence.bigEndian
            withUnsafeBytes(of: &seq) { payload.append(contentsOf: $0) }

            let chunk = pending.prefix(AudioCapture.samplesPerFrame)
            for sample in chunk {
                var le = sample.littleEndian
                withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
            }
            pending.removeFirst(AudioCapture.samplesPerFrame)
            sequence &+= 1
            onFrame?(payload)
        }
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            // 来电、Siri 等抢占音频：推流会自然中断，先告知上层
            running = false
            onInterruption?(true)
        case .ended:
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map {
                AVAudioSession.InterruptionOptions(rawValue: $0)
            }
            if options?.contains(.shouldResume) ?? false {
                do { try start() } catch { }
            }
            onInterruption?(false)
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        onRouteChange?()
    }

    @objc private func handleMediaServicesReset(_ note: Notification) {
        // 系统音频服务重启：重新建引擎
        running = false
        do { try start() } catch { }
    }
}
