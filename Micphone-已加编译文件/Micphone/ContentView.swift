import SwiftUI

// MARK: - 统一配色（与 Windows 端同一套）
enum Theme {
    static let primary = Color(hex: 0x2D78DC)   // 主色蓝
    static let background = Color(hex: 0xF7F8FA) // 背景
    static let card = Color(hex: 0xFFFFFF)      // 卡片白
    static let text = Color(hex: 0x1F2937)      // 主文字
    static let secondaryText = Color(hex: 0x6B7280) // 次要文字
    static let success = Color(hex: 0x22A55B)   // 成功绿
    static let danger = Color(hex: 0xDC3C32)    // 危险红
    static let dark = Color(hex: 0x1C1E22)      // 深色面
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// 随麦克风电平跳动的波形 logo（App 内视图；App 图标本身是静态的，不动）。
/// 电平为 0 时只剩一条低矮基线，声音越大波形跳得越高。
struct WaveformLogoView: View {
    let level: Float
    let muted: Bool

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<24, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(muted ? Theme.secondaryText.opacity(0.35) : Theme.primary)
                    .frame(width: 4, height: barHeight(i))
            }
        }
        .frame(height: 44)
        .animation(.easeOut(duration: 0.08), value: level)
    }

    private func barHeight(_ i: Int) -> CGFloat {
        let factor = 0.3 + 0.7 * abs(sin(Double(i) * 0.9))
        return CGFloat(6 + Double(level) * 36 * factor)
    }
}

struct ContentView: View {
    @StateObject private var manager = ConnectionManager()

    @AppStorage("micphone.host") private var host: String = ""
    @AppStorage("micphone.port") private var port: String = "47800"
    @State private var pairingCode: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {

                header

                connectionCard

                if manager.pairingNeeded {
                    pairingCard
                }

                if manager.phase == .streaming {
                    talkCard
                }

                settingsCard

                levelCard

                if !manager.backgroundAudioEnabled {
                    Text("警告：后台音频未生效，锁屏后可能断开。请检查 Info.plist 的 UIBackgroundModes 是否含 audio。")
                        .font(.footnote)
                        .foregroundColor(Theme.danger)
                }

                Text("提示：连上电脑后点麦克风按钮开始说话（长按模式下按住说话、松手停止），再把 App 切到后台或锁屏，仍能持续输入。停止说话只是停发音频，连接不断开，随时可以再说。")
                    .font(.footnote)
                    .foregroundColor(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
        .background(Theme.background)
    }

    private var header: some View {
        HStack(spacing: 12) {
            WaveformLogoView(level: manager.level,
                             muted: manager.isMuted || manager.peerMuted)
            VStack(alignment: .leading, spacing: 4) {
                Text("Micphone")
                    .font(.largeTitle.bold())
                    .foregroundColor(Theme.text)
                Text("把 iPhone 当成电脑麦克风，文字由电脑端本地识别")
                    .font(.subheadline)
                    .foregroundColor(Theme.secondaryText)
            }
        }
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 一键连接：先搜局域网，点一下就连；搜不到先试上次保存的地址，
            // 再不行展开下方手动输入
            Button {
                manager.discoverPeers()
            } label: {
                Label(manager.isDiscovering ? "正在搜索电脑…" : "搜索局域网电脑",
                      systemImage: "wifi")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(Theme.primary)
            .disabled(manager.isDiscovering)

            if !manager.discoveredPeers.isEmpty {
                ForEach(manager.discoveredPeers) { peer in
                    Button {
                        host = peer.host
                        port = String(peer.port)
                        UserDefaults.standard.set(host, forKey: "micphone.host")
                        manager.connect(host: peer.host, port: peer.port)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.serverName)
                                    .font(.headline)
                                    .foregroundColor(Theme.text)
                                Text("\(peer.host):\(peer.port)" + (peer.deviceName.isEmpty ? "" : " · \(peer.deviceName)"))
                                    .font(.caption)
                                    .foregroundColor(Theme.secondaryText)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundColor(Theme.secondaryText)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else if manager.hasSearched && !manager.isDiscovering
                        && (manager.phase == .idle || manager.phase == .failed) {
                // 只在未连接时显示：连上后 ConnectionManager 会清掉
                // hasSearched，这里再按 phase gate 一次，两者不再同时出现
                Text("没找到电脑：请确认电脑端 Micphone 已打开，且手机和电脑在同一个 Wi-Fi 下，再点一次搜索；也可以展开下方“手动输入电脑 IP”填写。")
                    .font(.footnote)
                    .foregroundColor(Theme.secondaryText)
            }

            // 手动输入 IP/端口：藏进折叠区，不占主界面；搜索不到、或电脑
            // 不在同一局域网时才用。填好后点“连接电脑”即连，并保存为
            // 下次搜索不到时的兜底地址。
            DisclosureGroup("手动输入电脑 IP（搜索不到时用）") {
                HStack {
                    Text("电脑地址")
                        .foregroundColor(Theme.text)
                        .frame(width: 76, alignment: .leading)
                    TextField("例如 192.168.1.10", text: $host)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                }
                HStack {
                    Text("端口")
                        .foregroundColor(Theme.text)
                        .frame(width: 76, alignment: .leading)
                    TextField("47800", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)
                        .frame(width: 110)
                    Spacer()
                }
            }
            .font(.subheadline)
            .foregroundColor(Theme.secondaryText)

            HStack(spacing: 12) {
                if manager.phase == .streaming || manager.phase == .connecting
                    || manager.phase == .handshaking || manager.phase == .waitingPairing {
                    Button(role: .destructive) {
                        manager.disconnect()
                    } label: {
                        Label("断开连接", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.danger)
                    .controlSize(.large)
                } else {
                    Button {
                        UserDefaults.standard.set(host, forKey: "micphone.host")
                        manager.connect(host: host, port: UInt16(port) ?? 47800)
                    } label: {
                        Label(manager.phase == .failed ? "重新连接" : "连接电脑",
                              systemImage: "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                    .controlSize(.large)
                }
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                Text(manager.phase.rawValue)
                    .font(.headline)
                    .foregroundColor(Theme.text)
            }

            if !manager.detail.isEmpty {
                Text(manager.detail)
                    .font(.footnote)
                    .foregroundColor(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if manager.phase == .failed {
                Text("已断开，点按“重新连接”可再试一次。")
                    .font(.footnote)
                    .foregroundColor(Theme.danger)
            }

            if manager.phase == .streaming {
                Text("已发送 \(manager.sentFrames) 帧音频")
                    .font(.caption)
                    .foregroundColor(Theme.secondaryText)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("首次配对")
                .font(.headline)
                .foregroundColor(Theme.text)
            Text("电脑端窗口会显示 6 位配对码，输入后这台 iPhone 会被记住，下次自动连接。")
                .font(.footnote)
                .foregroundColor(Theme.secondaryText)
            HStack {
                TextField("6 位配对码", text: $pairingCode)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .frame(width: 160)
                Button("配对") {
                    manager.submitPairingCode(pairingCode)
                    pairingCode = ""
                }
                .buttonStyle(.bordered)
                .tint(Theme.primary)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 说话 / 静音（I1、I6）

    private var talkCard: some View {
        VStack(spacing: 14) {
            // 推流只由下面的麦克风按钮控制（点按切换 / 长按说话），不再另设
            // 开关：说话状态只有一个来源 manager.isTalking，按钮、静音、
            // 电脑端控制消息都读它/改它，不会再出现开关与按钮打架。

            if manager.talkMode == .pushToTalk {
                // 长按说话：按住开始，松手结束
                Circle()
                    .fill(manager.isTalking ? Theme.primary : Theme.primary.opacity(0.18))
                    .frame(width: 88, height: 88)
                    .overlay(
                        Image(systemName: manager.isTalking ? "mic.fill" : "mic")
                            .font(.system(size: 34))
                            .foregroundColor(manager.isTalking ? .white : Theme.primary)
                    )
                    .onLongPressGesture(minimumDuration: 0.05, maximumDistance: 100,
                                        pressing: { pressing in
                        if pressing { manager.startTalking() }
                        else { manager.stopTalking() }
                    }, perform: {})
                Text(manager.isTalking ? "说话中…松手结束" : "按住说话")
                    .font(.headline)
                    .foregroundColor(Theme.text)
            } else {
                // 单击切换：点一下开始，再点一下停止
                Button {
                    manager.toggleTalking()
                } label: {
                    Circle()
                        .fill(manager.isTalking ? Theme.primary : Theme.primary.opacity(0.18))
                        .frame(width: 88, height: 88)
                        .overlay(
                            Image(systemName: manager.isTalking ? "mic.fill" : "mic")
                                .font(.system(size: 34))
                                .foregroundColor(manager.isTalking ? .white : Theme.primary)
                        )
                }
                Text(manager.isTalking ? "说话中…点按停止" : "点按开始说话")
                    .font(.headline)
                    .foregroundColor(Theme.text)
            }

            // 静音按钮：只停发音频帧、不断连接，发 mute / unmute 通知电脑
            Button {
                manager.toggleMute()
            } label: {
                Label(manager.isMuted ? "已静音" : "静音",
                      systemImage: manager.isMuted ? "mic.slash.fill" : "mic.slash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(manager.isMuted ? Theme.danger : Theme.dark)
            .controlSize(.large)

            if manager.isMuted {
                Text("已静音：不断开连接，不发送音频，已通知电脑。点“已静音”取消。")
                    .font(.footnote)
                    .foregroundColor(Theme.danger)
            } else if manager.peerMuted {
                Text("电脑端已静音：已停发音频，连接保持。等电脑端取消静音后恢复。")
                    .font(.footnote)
                    .foregroundColor(Theme.secondaryText)
            } else {
                Text("静音只停发音频，不断连接；电脑端静音时这里也会显示。")
                    .font(.footnote)
                    .foregroundColor(Theme.secondaryText)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("说话方式")
                .font(.headline)
                .foregroundColor(Theme.text)
            Picker("说话方式", selection: $manager.talkMode) {
                ForEach(TalkMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(manager.talkMode == .pushToTalk
                 ? "长按说话：按住麦克风开始，松手结束。"
                 : "点按切换：点一下开始说话，再点一下停止。")
                .font(.footnote)
                .foregroundColor(Theme.secondaryText)
            // I8：语言不在 iOS 端选，电脑端设置里有，这里不加语言选择界面。
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var levelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("输入电平")
                .font(.headline)
                .foregroundColor(Theme.text)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(.tertiarySystemFill))
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.green, .yellow, .red],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, min(1, CGFloat(manager.level))) * geo.size.width)
                }
            }
            .frame(height: 14)
            // I13：麦克风音量（0.5–2 倍，默认 1.0 倍）：滑块只放大发往电脑的
            // 声音，电平表显示放大后的实际发送电平；设置存 UserDefaults，
            // 下次打开 App 还在。
            HStack(spacing: 10) {
                Text("麦克风音量")
                    .font(.subheadline)
                    .foregroundColor(Theme.text)
                Slider(value: $manager.micGain, in: 0.5...2.0, step: 0.05)
                    .tint(Theme.primary)
                Text("\(Int((manager.micGain * 100).rounded()))%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(Theme.text)
                    .frame(width: 48, alignment: .trailing)
            }
            Text("只放大发往电脑的声音（0.5–2 倍），电平表显示放大后的实际发送电平；设置会保存，下次打开还在。")
                .font(.footnote)
                .foregroundColor(Theme.secondaryText)
            if manager.interrupted {
                Text("系统正在占用麦克风（来电或 Siri），通话结束后会自动恢复")
                    .font(.footnote)
                    .foregroundColor(.orange)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var statusColor: Color {
        switch manager.phase {
        case .streaming: return Theme.success
        case .connecting, .handshaking, .waitingPairing: return .orange
        case .failed: return Theme.danger
        case .idle: return Theme.secondaryText
        }
    }
}

#Preview {
    ContentView()
}
