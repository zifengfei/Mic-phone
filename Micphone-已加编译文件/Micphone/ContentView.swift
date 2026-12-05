import SwiftUI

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

                levelCard

                Text("提示：点“开始推流”后把 App 切到后台或锁屏，测验仍能持续输入。想停止时回到本页点“停止”。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
        .background(Color(.systemGroupedBackground))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Micphone")
                .font(.largeTitle.bold())
            Text("把 iPhone 当成电脑麦克风，文字由电脑端本地识别")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("电脑地址")
                    .frame(width: 76, alignment: .leading)
                TextField("例如 192.168.1.10", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled()
            }

            HStack {
                Text("端口")
                    .frame(width: 76, alignment: .leading)
                TextField("47800", text: $port)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .frame(width: 110)
                Spacer()
            }

            HStack(spacing: 12) {
                if manager.phase == .streaming || manager.phase == .connecting || manager.phase == .handshaking {
                    Button(role: .destructive) {
                        manager.disconnect()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Button {
                        UserDefaults.standard.set(host, forKey: "micphone.host")
                        manager.connect(host: host, port: UInt16(port) ?? 47800)
                    } label: {
                        Label("开始推流", systemImage: "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                Text(manager.phase.rawValue)
                    .font(.headline)
            }

            if !manager.detail.isEmpty {
                Text(manager.detail)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if manager.phase == .streaming {
                Text("已发送 \(manager.sentFrames) 帧音频")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("首次配对")
                .font(.headline)
            Text("电脑端窗口会显示 6 位配对码，输入后这台 iPhone 会被记住，下次自动连接。")
                .font(.footnote)
                .foregroundColor(.secondary)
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
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var levelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("输入电平")
                .font(.headline)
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
            if manager.interrupted {
                Text("系统正在占用麦克风（来电或 Siri），通话结束后会自动恢复")
                    .font(.footnote)
                    .foregroundColor(.orange)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var statusColor: Color {
        switch manager.phase {
        case .streaming: return .green
        case .connecting, .handshaking, .waitingPairing: return .orange
        case .failed: return .red
        case .idle: return .gray
        }
    }
}

#Preview {
    ContentView()
}
