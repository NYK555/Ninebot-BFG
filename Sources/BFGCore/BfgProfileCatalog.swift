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

    /// 在给定电压下，返回 (容量 mAh, profile 字节) 的完整列表，升序。
    ///
    /// 同一容量在同一电压下可能对应多个 index（例如 18Ah 在 0x2 和 0xF 都有），
    /// 这里取**最小的 index**，保持与「用户看到哪个就用哪个」的直觉一致。
    public static func profileChoices(forVoltage voltage: Int) -> [(capacity: Int, profile: Int)] {
        let code = voltageCode(voltage)
        guard code >= 0 else { return [] }
        var byCapacity: [Int: Int] = [:]
        for index in 0..<coreByIndex.count {
            let profile = (index << 4) | code
            let core = expectedCore(profile)
            guard core > 0 else { continue }
            if let existing = byCapacity[core] {
                if profile < existing { byCapacity[core] = profile }
            } else {
                byCapacity[core] = profile
            }
        }
        return byCapacity
            .map { (capacity: $0.key, profile: $0.value) }
            .sorted { $0.capacity < $1.capacity }
    }

    /// 容量显示文本（mAh → Ah，去掉多余的 .0）。
    public static func capacityText(_ capacityMah: Int) -> String {
        let ah = Double(capacityMah) / 1000.0
        if ah == ah.rounded() { return "\(Int(ah)) Ah" }
        return String(format: "%.1f Ah", ah)
    }

    /// 固件表支持的最大容量（mAh）。
    ///
    /// 这是 **Profile 配置表的硬上限**：Profile 的容量只占高 4 位，共 16 档，表里最大 55 Ah。
    ///
    /// 交叉验证（三个独立实现用同一张 16 档表，最大值都是 55Ah）：
    /// - Android 原版 `deepplayer/BFGCalibration` 的 `BfgProfileCatalog.java`
    /// - 网页版 `xiaoxun007/ninebotcal` 的 `CAP_TABLE`
    /// - 本项目
    ///
    /// 官方 BLE 协议文档里确实存在「设计容量」寄存器（BMS `0x18 BAT_CAPACITY`，
    /// 单位 mAh，U16），但权限标记为 **R（只读）**，且位于 BMS 板（0x05/0x06/0x07），
    /// 不是 BFG 计量板的 Profile。所以大容量无法通过 Profile 写入。
    ///
    /// 注意：容量寄存器 0x1C 是**剩余容量**（不是满容量），16 位可表示到 65535mAh，
    /// 那是电池的实时读数，不是可写的配置档。
    public static var maxSupportedCapacity: Int {
        coreByIndex.max() ?? -1
    }

    /// 某个容量是否能通过 Profile 写入（任意电压）。
    public static func isWritableCapacity(_ capacityMah: Int) -> Bool {
        for voltage in [72, 60, 48] where index(forCapacity: capacityMah, voltage: voltage) >= 0 {
            return true
        }
        return false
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
