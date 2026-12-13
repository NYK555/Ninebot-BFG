import Foundation

/// 容量「电压基准失配」检测。
///
/// **实车证据（2026-12-13 实测，48V 档 / 13 串磷酸铁锂 80Ah）**
///
/// | 来源 | 满容量 | 剩余容量 | SOC |
/// |---|---|---|---|
/// | 电池 BMS App（真实） | 80000 mAh | 64800 mAh | 81% |
/// | BFG `0x1C` / DIS `0x44` | **65500** mAh | **53055** mAh | 81% |
/// | DIS `0xB1`（参考电压） | — | — | **5081 → 50.81V** |
///
/// 关键：**能量完全守恒**。
/// ```
/// 65500 mAh × 50.81V = 3328.1 Wh
/// 80000 mAh × 41.60V = 3328.0 Wh   ← 相差 0.0017%
/// ```
///
/// 而 `65500 × 50.81 / 80000 = 41.60V`，恰好等于 `13 × 3.2V`（13 串磷酸铁锂标称）。
///
/// **所以 `0x1C` 不是被截断，也不是被「压缩」**：
/// 它是把「80Ah @ 41.6V」的真实能量，**按 48V 铅酸参考电压 50.81V 归一化**后的
/// 等效容量。计量模块/仪表套用了铅酸电压体系，而电池其实是 41.6V 磷酸铁锂。
///
/// 归一化系数：
/// ```
/// 41.6 / 50.81 = 0.81874
/// 65500 / 80000 = 0.81875   ← 同一个系数
/// ```
///
/// **后果**：仪表把 `0x44`（按 50.81V 折算的剩余容量）当真实容量算续航，
/// 于是续航等比偏低同样的比例。实测仪表 87km、九号 App 72.4km，
/// 比值 `72.4/87 = 0.8322`，与系数 `0.8187` 量级一致
/// （剩余 1.6% 差异来自两边能耗模型不同）。
///
/// **所以**：续航不准的根因是**电压体系失配**，不是 16 位溢出。
/// 这也意味着「把计量模块电压档改对」理论上能修正它 —— 但协议只有 48/60/72V
/// 三档，41.6V 没有对应档位，只能取最接近的 48V。
public enum CapacityBasisMismatch {
    /// 16 位寄存器上限（mAh）。
    public static let maxRegisterValue = 65535

    /// 判定「贴近 16 位上限」的阈值（上限下方 1%）。仅作辅助信号。
    public static let nearLimitRatio = 0.99

    // MARK: - 电压换算

    /// DIS `0xB1` 原始值（0.01V 单位）转伏特。`5081 → 50.81V`。
    public static func referenceVoltage(b1Raw: Int) -> Double? {
        guard b1Raw > 0 else { return nil }
        return Double(b1Raw) / 100.0
    }

    /// 由「寄存器满容量 × 参考电压 = 真实能量」反推电池真实标称电压。
    ///
    /// 实车：`65500 × 50.81 / 80000 = 41.60V`。
    public static func inferRealNominalVoltage(registerFull: Int,
                                               referenceVoltage: Double,
                                               realCapacity: Int) -> Double? {
        guard registerFull > 0, referenceVoltage > 0, realCapacity > 0 else { return nil }
        let v = Double(registerFull) * referenceVoltage / Double(realCapacity)
        guard v.isFinite, v > 0, v < 1000 else { return nil }
        return v
    }

    /// 归一化系数 = 寄存器满容量 / 真实容量。实车 0.81875。
    public static func basisRatio(registerFull: Int, realCapacity: Int) -> Double? {
        guard registerFull > 0, realCapacity > 0 else { return nil }
        return Double(registerFull) / Double(realCapacity)
    }

    /// 容量显示偏差百分比。负值表示显示偏低。实车 −18.125%。
    public static func deviationPercent(registerFull: Int, realCapacity: Int) -> Double? {
        guard let k = basisRatio(registerFull: registerFull, realCapacity: realCapacity) else { return nil }
        return (k - 1.0) * 100.0
    }

    // MARK: - 辅助信号

    /// 寄存器值是否贴近 16 位上限（可能是巧合，也可能是截断）。
    public static func looksNearLimit(_ registerValue: Int) -> Bool {
        guard registerValue > 0 else { return false }
        return registerValue >= Int(Double(maxRegisterValue) * nearLimitRatio)
    }

    /// 由标称电压猜测电池体系（仅用于提示，不做判断）。
    public static func batteryPackHint(nominalVoltage: Double) -> String? {
        // 磷酸铁锂 3.2V/串，三元 3.6V/串
        let lfp: [(Int, String)] = [
            (12, "12 串磷酸铁锂"), (13, "13 串磷酸铁锂"), (15, "15 串磷酸铁锂"),
            (16, "16 串磷酸铁锂"), (20, "20 串磷酸铁锂"), (23, "23 串磷酸铁锂"),
        ]
        let ncm: [(Int, String)] = [
            (13, "13 串三元"), (14, "14 串三元"), (16, "16 串三元"),
            (17, "17 串三元"), (20, "20 串三元"), (23, "23 串三元"),
        ]
        for (n, name) in lfp where abs(nominalVoltage - Double(n) * 3.2) < 0.35 {
            return name
        }
        for (n, name) in ncm where abs(nominalVoltage - Double(n) * 3.6) < 0.35 {
            return name
        }
        return nil
    }

    // MARK: - 解释

    /// 给出人话解释。未检测到基准失配返回 nil。
    ///
    /// 判据：寄存器值 < 真实容量，且差值超过 1%。
    public static func explanation(registerFull: Int,
                                   realCapacity: Int,
                                   referenceVoltage: Double?) -> String? {
        guard registerFull > 0, realCapacity > 0, registerFull < realCapacity else { return nil }
        guard let k = basisRatio(registerFull: registerFull, realCapacity: realCapacity) else { return nil }
        guard let dev = deviationPercent(registerFull: registerFull, realCapacity: realCapacity) else { return nil }
        guard abs(dev) > 1.0 else { return nil }

        var s = "计量模块满容量 \(registerFull)mAh，电池真实满容量 \(realCapacity)mAh，"
        s += "显示偏低约 \(String(format: "%.1f", abs(dev)))%。"

        if let ref = referenceVoltage, ref > 0,
           let vReal = inferRealNominalVoltage(registerFull: registerFull,
                                               referenceVoltage: ref,
                                               realCapacity: realCapacity) {
            s += "换算系数 \(String(format: "%.5f", k)) = \(String(format: "%.2f", vReal))V / "
            s += "\(String(format: "%.2f", ref))V："
            s += "计量模块按参考电压 \(String(format: "%.2f", ref))V 折算容量，"
            if let hint = batteryPackHint(nominalVoltage: vReal) {
                s += "而电池实际标称约 \(String(format: "%.1f", vReal))V（\(hint)）。"
            } else {
                s += "而电池实际标称约 \(String(format: "%.1f", vReal))V。"
            }
            s += "这是电压体系失配，不是寄存器溢出。"
        } else {
            s += "疑似电压基准与电池体系不匹配。"
        }
        return s
    }
}
