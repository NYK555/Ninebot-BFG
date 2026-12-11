import Foundation

/// BFG Profile 静态表（移植自 `BfgProfileCatalog.java`）。
public enum BfgProfileCatalog {
    private static let coreByIndex: [Int] = [
        20000, 10500, 18000, 36000,
        10500, 26000, 14000, 38000,
        13000, 22000, 39000, 45000,
        46000, 55000, 52000, 18000,
    ]

    /// 根据 profile 字节返回期望容量（mAh）。无效返回 -1。
    public static func expectedCore(_ profile: Int) -> Int {
        let value = profile & 0xFF
        let voltageCode = value & 0x0F
        let index = (value >> 4) & 0x0F
        guard voltageCode >= 0, voltageCode <= 2 else { return -1 }
        // Profile 表里一个已确认的电压相关例外。
        if index == 5 && voltageCode == 2 { return 24500 }
        return coreByIndex[index]
    }

    /// 返回标称电压（72/60/48）。无效返回 -1。
    public static func nominalVoltage(_ profile: Int) -> Int {
        switch profile & 0x0F {
        case 0: return 72
        case 1: return 60
        case 2: return 48
        default: return -1
        }
    }
}
