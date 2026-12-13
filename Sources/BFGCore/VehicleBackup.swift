import Foundation

/// 原车参数备份（写入前的「安全快照」）。
///
/// 用途：写入前把车上的原始 Profile / DIS 配置完整存下来，
/// 万一写坏了可以一键写回，不需要记原值。
///
/// 只存**可恢复所需**的最小集合：
/// - `profile`：BFG 计量模块的 Profile 字节（容量 index + 电压码），写回即恢复容量/电压档位
/// - `disConfigRaw`：仪表 0x92 电压选择器原始值（含高半字节，必须原样写回）
///
/// 其余字段（SOC、版本号、能量）只作展示与校验，不参与恢复。
public struct VehicleBackup: Codable, Equatable {
    /// 备份格式版本，便于以后扩展时识别旧备份。
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let serial: String
    public let savedAt: Date

    /// BFG Profile 原始字节。恢复时原样写回。
    public let profile: Int
    /// DIS 0x92 原始字节。恢复时原样写回（保留高半字节）。
    public let disConfigRaw: Int

    /// 以下为备份时的车辆状态，仅供展示与「写入前后对比」。
    public let soc: Int
    public let capacity: Int
    public let dashboardVersion: Int
    public let meterVersion: Int
    public let centreVersion: Int
    public let colorDisplayVersion: Int

    public init(formatVersion: Int = VehicleBackup.currentFormatVersion,
                serial: String,
                savedAt: Date = Date(),
                profile: Int,
                disConfigRaw: Int,
                soc: Int,
                capacity: Int,
                dashboardVersion: Int,
                meterVersion: Int,
                centreVersion: Int,
                colorDisplayVersion: Int) {
        self.formatVersion = formatVersion
        self.serial = serial
        self.savedAt = savedAt
        self.profile = profile
        self.disConfigRaw = disConfigRaw
        self.soc = soc
        self.capacity = capacity
        self.dashboardVersion = dashboardVersion
        self.meterVersion = meterVersion
        self.centreVersion = centreVersion
        self.colorDisplayVersion = colorDisplayVersion
    }

    /// 这份备份是否可用于恢复。
    ///
    /// 判断标准是「能不能识别」，而不是「是不是常见值」：
    /// - Profile 必须能解析出合法电压码（0..2）
    /// - DIS 0x92 必须能解析出合法电压档（低半字节 1/2/3）
    ///
    /// 只要有一项是 -1 或无法识别，就不允许「恢复」，否则会把车写成无效配置。
    ///
    /// 注意：这里**不要求** `DisVoltageConfig.isObserved`。该判断在原版里的语义是
    /// 「写入时需要额外警告」，不是「禁止操作」。像 0x33 这类厂商配置值虽然不在
    /// 已观察集合内，但电压档完全可识别，原样写回是安全的。
    public var isRestorable: Bool {
        guard profile >= 0, disConfigRaw >= 0 else { return false }
        guard BfgProfileCatalog.nominalVoltage(profile) > 0 else { return false }
        guard DisVoltageConfig.nominalVoltage(disConfigRaw) > 0 else { return false }
        return true
    }

    /// 备份里记录的电压（来自 Profile，即实际驱动车辆的电压档）。
    public var profileVoltage: Int { BfgProfileCatalog.nominalVoltage(profile) }

    /// 备份里记录的 DIS 电压。
    public var disVoltage: Int { DisVoltageConfig.nominalVoltage(disConfigRaw) }

    /// 权威电压：**以仪表为准**。
    ///
    /// 仪表 0x92 是用户实际看到的值，且编码已实证可用；计量模块的 Profile 电压码可能配错。
    /// 实车案例：仪表 48V（正确），计量模块 60V（配错），必须按 48V 处理。
    public var authoritativeVoltage: Int {
        if disVoltage > 0 { return disVoltage }
        return profileVoltage
    }

    /// 计量模块电压是否与仪表不一致（需要校正）。
    public var voltageMismatch: Bool {
        guard profileVoltage > 0, disVoltage > 0 else { return false }
        return profileVoltage != disVoltage
    }

    /// 备份里记录的容量（mAh）。
    public var profileCapacity: Int { BfgProfileCatalog.expectedCore(profile) }

    /// 不可恢复时给出原因。
    public var notRestorableReason: String? {
        if profile < 0 { return "备份里没有读到 Profile，无法恢复" }
        if BfgProfileCatalog.nominalVoltage(profile) <= 0 {
            return "备份里的 Profile=0x\(String(profile, radix: 16)) 无法识别电压档，不能用于恢复"
        }
        if disConfigRaw < 0 { return "备份里没有读到仪表配置，无法恢复" }
        if DisVoltageConfig.nominalVoltage(disConfigRaw) <= 0 {
            return "备份里的仪表配置=0x\(String(disConfigRaw, radix: 16)) 无法识别电压档，不能用于恢复"
        }
        return nil
    }

    /// 可恢复但需要提醒用户的风险点（不阻止操作）。
    ///
    /// `DisVoltageConfig.isObserved` 在原版里的语义是「写入时需要额外警告」，
    /// 所以这里只产出提示，不参与能否恢复的判断。
    public var restoreWarning: String? {
        guard isRestorable else { return notRestorableReason }
        if !DisVoltageConfig.isObserved(disConfigRaw) {
            return "仪表配置 0x\(String(disConfigRaw, radix: 16)) 不在常见取值范围内，"
                + "但仍可识别为 \(disVoltage)V。恢复会原样写回该值。"
        }
        return nil
    }

    /// 给日志/界面用的一行摘要。
    public var summary: String {
        "Profile=0x\(String(format: "%02X", profile)) "
        + "(\(profileVoltage)V / \(profileCapacity)mAh), "
        + "DIS=0x\(String(format: "%02X", disConfigRaw)) (\(disVoltage)V), "
        + "SOC=\(soc)%"
    }
}
