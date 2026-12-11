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

    /// 电压码（72→0 / 60→1 / 48→2）。无效返回 -1。
    public static func voltageCode(_ voltage: Int) -> Int {
        switch voltage {
        case 72: return 0
        case 60: return 1
        case 48: return 2
        default: return -1
        }
    }

    /// 在给定电压下，列出所有可用的容量（mAh），去重升序。
    public static func capacities(forVoltage voltage: Int) -> [Int] {
        let code = voltageCode(voltage)
        guard code >= 0 else { return [] }
        var set = Set<Int>()
        for index in 0..<coreByIndex.count {
            let profile = (index << 4) | code
            let core = expectedCore(profile)
            if core > 0 { set.insert(core) }
        }
        return set.sorted()
    }

    /// 在给定电压下，按目标容量（mAh）反查容量 index。找不到返回 -1。
    public static func index(forCapacity capacityMah: Int, voltage: Int) -> Int {
        let code = voltageCode(voltage)
        guard code >= 0 else { return -1 }
        for index in 0..<coreByIndex.count {
            let profile = (index << 4) | code
            if expectedCore(profile) == capacityMah { return index }
        }
        return -1
    }

    /// 组装 profile 字节：(容量index << 4) | 电压code。
    public static func profile(capacityIndex: Int, voltage: Int) -> Int {
        let code = voltageCode(voltage)
        guard code >= 0 else { return -1 }
        return (capacityIndex << 4) | code
    }
}
