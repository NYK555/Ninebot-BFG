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
/// 等效容量。仪表侧套用了铅酸电压体系，而电池其实是 41.6V 磷酸铁锂。
///
/// 归一化系数：
/// ```
/// 41.6 / 50.81 = 0.81874
/// 65500 / 80000 = 0.81875   ← 同一个系数
/// ```
///
/// **结论：计量模块自洽且准确，能量守恒。**
///
/// 容量被放大 1.221 倍，参考电压也被放大 1.221 倍，两者恰好抵消：
/// ```
/// 53055 mAh（放大后剩余容量）× 50.81V（放大后参考电压）= 2695.7 Wh
/// 64800 mAh（真实剩余容量）  × 41.60V（真实标称电压）  = 2695.7 Wh
/// ```
/// 所以**计量模块（计量板）算出的续航（实车 87km）是准确的**。
///
/// **真正出偏差的是仪表侧（DIS 板 / 九号 App，实车 72.4km，偏低约 17%）**，
/// 因为它只套用了放大后的容量、却用真实电压：
/// ```
/// 53055 mAh × 41.60V = 2207 Wh  = 真实能量的 81.9%
/// 87 × 0.8187 = 71.2 km ≈ 仪表 72.4 km
/// ```
/// 隐含能耗对比：计量模块 3.10 kWh/100km（合理）vs 仪表侧 3.72 kWh/100km（偏高）。
///
/// **所以**：不是「续航偏低」，而是「两套电压基准被混用」。
/// 计量模块内部用同一套基准（自洽、准确），仪表侧跨了基准（不自洽、偏低）。
/// 这也意味着「把计量模块电压档改对」不会改善仪表侧续航 —— 协议只有 48/60/72V
/// 三档，41.6V 没有对应档位，48V 已是最近选择。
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

    /// 换算偏差百分比。负值表示换算后比真实值小。实车 −18.125%。
    ///
    /// 注意：这只是**容量数字**的差异，不代表续航差异 ——
    /// 容量偏小时参考电压同时偏大，两者相乘后能量守恒，续航是准的。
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
        s += "换算后比真实值小 \(String(format: "%.1f", abs(dev)))%。"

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
            s += "容量数字偏小、参考电压偏大，两者相乘后能量守恒，所以计量模块的续航是准的；"
            s += "仪表侧若用这个偏小的容量配真实电压，续航才会偏低。"
        } else {
            s += "疑似电压基准与电池体系不匹配。"
        }
        return s
    }
}
