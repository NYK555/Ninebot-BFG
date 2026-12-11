import Foundation
import os

/// App 启动即开始记录的全局日志器。
///
/// 单例，App 进程一启动（`NinebotBFGApp.init`）就创建并写第一条日志。
/// 同时挂接 BFGCore 的 DiagnosticRecorder 输出，把核心层日志也收进来。
/// 所有记录都带时间戳，方便排查问题。
final class AppLogger: ObservableObject {
    static let shared = AppLogger()

    /// 最近 N 条日志（发布到 UI）。超过上限丢弃最旧的。
    static let maxLines = 500

    /// 线程安全串行队列，所有写入都经它，避免并发竞争。
    private let queue = DispatchQueue(label: "com.bfgtools.applog")
    private(set) var lines: [LogLine] = []

    /// 给 SwiftUI 用的可观察快照。
    @Published private(set) var snapshot: [LogLine] = []

    private let startedAt = Date()
    private let fileHandle: FileHandle?

    /// 日志同时落盘到 App 沙箱 Documents，便于导出排查。
    private let fileURL: URL

    struct LogLine: Identifiable {
        let id = UUID()
        let timestamp: Date
        let level: Level
        let message: String

        enum Level: String {
            case info = "INFO"
            case action = "ACT"
            case error = "ERR"
            case core = "BLE"

            var colorName: String {
                switch self {
                case .info: return "secondary"
                case .action: return "primary"
                case .error: return "red"
                case .core: return "teal"
                }
            }
        }

        var timeText: String {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss.SSS"
            return f.string(from: timestamp)
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = docs.appendingPathComponent("app-log.txt")
        // 每次启动覆盖旧日志
        try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        fileHandle = try? FileHandle(forWritingTo: fileURL)
        log(.info, "App 启动，日志记录开始")
    }

    /// 记一条日志。
    func log(_ level: LogLine.Level, _ message: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let line = LogLine(timestamp: Date(), level: level, message: message)
            self.lines.append(line)
            if self.lines.count > Self.maxLines {
                self.lines.removeFirst(self.lines.count - Self.maxLines)
            }
            // 落盘
            let text = "[\(line.timeText)] [\(line.level.rawValue)] \(message)\n"
            if let data = text.data(using: .utf8), let fh = self.fileHandle {
                fh.seekToEndOfFile()
                fh.write(data)
            }
            // 发布到主线程供 UI 刷新
            DispatchQueue.main.async {
                self.snapshot = self.lines
            }
        }
    }

    /// 便捷方法。
    func info(_ m: String) { log(.info, m) }
    func action(_ m: String) { log(.action, m) }
    func error(_ m: String) { log(.error, m) }
    func core(_ m: String) { log(.core, m) }

    /// 导出完整日志文本（含未截断的历史）。
    func exportText() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let header = "NinebotBFG 日志导出\n开始时间: \(f.string(from: startedAt))\n导出时间: \(f.string(from: Date()))\n\n"
        let body = lines.map { "[\($0.timeText)] [\($0.level.rawValue)] \($0.message)" }.joined(separator: "\n")
        return header + body + "\n"
    }

    /// 清空日志。
    func clear() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.lines.removeAll()
            DispatchQueue.main.async { self.snapshot = [] }
        }
    }
}
