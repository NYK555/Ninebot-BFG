import Foundation

/// DIS 0x92 写入的固件白名单（移植自 `DashboardWritePolicy.java`）。未知值 fail closed。
public enum DashboardWritePolicy {
    public static let dashboardVersion: Int = 0x0259
    public static let colorDisplayVersion: Int = 0x0155
    public static let centreVersion: Int = 0x05CA
    public static let meterVersion: Int = 0x0429

    public static func allows(dashboard: Int, colorDisplay: Int, centre: Int, meter: Int) -> Bool {
        return dashboard == dashboardVersion && colorDisplay == colorDisplayVersion
            && centre == centreVersion && meter == meterVersion
    }

    public static var blockedMessage: String {
        return "当前车辆不满足仪表盘写入条件，本次未发送写入指令。"
            + "请在参数写入页查看四项固件的核对结果；计量模块临时写入有独立条件。"
    }
}
