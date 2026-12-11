import Foundation

/// DIS 0x92 电压选择器（移植自 `DisVoltageConfig.java`）。独立于 BFG Profile 编码。
public enum DisVoltageConfig {
    /// 解析原始字节里的标称电压（72/60/48）。无效返回 -1。
    public static func nominalVoltage(_ raw: Int) -> Int {
        guard raw >= 0, raw <= 0xFF else { return -1 }
        switch raw & 0x0F {
        case 1: return 72
        case 2: return 60
        case 3: return 48
        default: return -1
        }
    }

    /// 计算目标原始值。禁止在无法识别当前值时猜测写入。
    public static func target(currentRaw: Int, voltage: Int) throws -> Int {
        guard nominalVoltage(currentRaw) >= 0 else {
            throw BFGError.invalidArgument("仪表配置值无法识别，禁止猜测写入")
        }
        let lowNibble: Int
        switch voltage {
        case 72: lowNibble = 1
        case 60: lowNibble = 2
        case 48: lowNibble = 3
        default: throw BFGError.invalidArgument("不支持的电压档位")
        }
        return (currentRaw & 0xF0) | lowNibble
    }

    /// 是否是已观察过的原始值（用于判断是否需要额外警告）。
    public static func isObserved(_ raw: Int) -> Bool {
        return raw == 0xC1 || raw == 0xC2 || raw == 0x51 || raw == 0x52 || raw == 0x53
    }

    /// 切换电压档是否需要额外警告（当前值或目标值不在已观察集合内）。
    public static func requiresExtraWarning(currentRaw: Int, targetRaw: Int) -> Bool {
        return !isObserved(currentRaw) || !isObserved(targetRaw)
    }

    /// 构造 DIS 0x92 写入包。
    public static func writePacket(_ targetRaw: Int) throws -> [UInt8] {
        guard nominalVoltage(targetRaw) >= 0 else {
            throw BFGError.invalidArgument("无效的仪表配置目标值")
        }
        return NinebotFrame.writeDisConfig(UInt8(targetRaw))
    }
}
