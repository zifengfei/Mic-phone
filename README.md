[README.md](https://github.com/user-attachments/files/35900518/README.md)
# Micphone — iPhone 端

把 iPhone / iPad 当麦克风：采集 16 kHz 单声道 PCM，走 Wi-Fi 实时推给电脑端，电脑端离线识别成文字再打进输入框。

## 用 Xcode 打开

1. 在 Mac 上打开 `ios/Micphone.xcodeproj`（Xcode 16 或更新）。
2. 选中左侧工程 → TARGETS `Micphone` → `Signing & Capabilities`：
   - `Team` 选你自己的 Apple ID（个人免费账号即可）；
   - 如果提示 Bundle ID 被占用，把 `com.micphone.client` 改成 `com.你的名字.micphone`。
3. 用数据线连上 iPhone，选中它作为运行目标，Run。
4. 首次运行 iOS 会弹两个授权：
   - **麦克风**：必须允许，否则采不到声音；
   - **本地网络**：必须允许，否则连不上电脑（在 设置 → 隐私与安全性 → 本地网络 里可以补开）。

## App 里怎么用

1. 电脑端先点「开始监听」，窗口上会显示类似 `在手机上填 192.168.1.10，端口 47800`。
2. iPhone 上填这个 IP 和端口，点「开始推流」。
3. 第一次连会显示「首次配对」：把电脑窗口里那 6 位配对码填进来，点「配对」。之后这台手机会被记住，以后再连不用再输码。
4. 状态变成「正在推流」就说明通了。这时你可以把 App 切到后台、甚至锁屏，音频仍然继续传。

## 锁屏/后台为什么能继续

- `Info.plist` 里声明了 `UIBackgroundModes = audio`，并且用一个真正的 `AVAudioEngine` 麦克风采集会话（`PlayAndRecord` + `MixWithOthers`），符合 App Store 对「后台音频」的要求——不是无声保活那种违规做法。
- 切后台时 `AVAudioSession` 会在后台被系统中断，代码里监听了 `interruptionNotification`、`routeChangeNotification`、`mediaServicesWereResetNotification`，并在回到前台、路由变化、被电话打断结束后尝试自动重建采集。
- 锁屏继续跑的前提是**电脑和手机在同一局域网**、且 iOS 没把 App 从后台杀掉（低电量模式下后台音频也可能被挂起）。

## 已知限制（首版）

- 只做了 Wi-Fi（TCP 47800）。蓝牙通道（BLE 自定义服务）只预留了接口，没实现。
- 电脑 IP 需要手填，还没做 UDP 广播自动发现。
- 电脑端必须和手机在同一网段，跨网段/公网连不上。
- 电话打进来时麦克风会被系统抢占，电脑端会静音/断开；挂断后 App 会尝试自动恢复，但不保证一定成功，必要时手动点「停止」再「开始推流」。
