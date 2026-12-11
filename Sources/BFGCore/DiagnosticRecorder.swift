import Foundation

/// 有界的诊断日志记录器（移植自 `DiagnosticRecorder.java`）。
/// 关键证据不会被快照冲刷掉：上限 20000 行。
public final class DiagnosticRecorder {
    public static let maxLines = 20000

    /// 全局日志钩子：每条记录都会调用它，便于把核心层日志转发到 AppLogger。
    public static var onLog: ((String) -> Void)?

    private var lines: [String] = []
    private let lock = NSLock()
    private let formatter: DateFormatter

    public init() {
        formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
    }

    public func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let ts = formatter.string(from: Date())
        lines.append("[\(ts)] \(message)")
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.maxLines)
        }
        Self.onLog?(message)
    }

    public func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return lines.count
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        lines.removeAll()
    }
}
