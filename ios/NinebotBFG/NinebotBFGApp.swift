import SwiftUI
import BFGCore

@main
struct NinebotBFGApp: App {
    init() {
        // App 一启动就创建日志器（写首条启动日志），
        // 并把 BFGCore 核心层日志转发进来，统一记录。
        _ = AppLogger.shared
        DiagnosticRecorder.onLog = { message in
            AppLogger.shared.core(message)
        }
        AppLogger.shared.info("核心层日志已接入")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
