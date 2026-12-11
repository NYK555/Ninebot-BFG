import Foundation

/// 所有参数写入风险确认共用的单调时间闸（移植自 `TimedRiskGate.java`）。
public enum TimedRiskGate {
    public static let dashboardSeconds: TimeInterval = 30
    public static let meterSeconds: TimeInterval = 3

    /// 权威判定：必须勾选且经过足够时间。原生侧是权威计时器。
    public static func canProceed(elapsed: TimeInterval, readyAt: TimeInterval, checked: Bool) -> Bool {
        return checked && elapsed >= readyAt
    }
}
