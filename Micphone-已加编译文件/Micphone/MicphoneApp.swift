import SwiftUI

@main
struct MicphoneApp: App {
    init() {
        // I7：启动时核对一次后台音频配置是否真的进了 bundle（SKILL 要求）。
        // ConnectionManager init 里也会再核对并打印一次。
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] {
            print("[Micphone] UIBackgroundModes = \(modes)")
        } else {
            print("[Micphone] 警告：Info.plist 里没有 UIBackgroundModes，后台音频可能失效")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
