import Foundation

/// 容量寄存器缩放检测（16 位寄存器装不下大容量电池）。
///
/// **实车证据（2026-12-13 实测）**
///
/// 一台 48V / 80Ah / 磷酸铁锂 13 串 的车：
///
/// | 来源 | 满容量 | 剩余容量 | SOC |
/// |---|---|---|---|
/// | 电池 BMS App（真实） | 80000 mAh | 64800 mAh | 81% |
/// | BFG `0x1C` / DIS `0x44` | **65500** mAh | **53055** mAh | 81% |
///
/// 注意 `0x1C` 读到的是 **65500**，非常接近 16 位上限 `65535`，
/// 而真实满容量 80000 根本装不进 16 位寄存器。
///
/// 两个读数的比值完全相同：
/// ```
/// 65500 / 80000 = 0.818750
///  53055 / 64800 = 0.818750   ← 同一个系数
/// ```
///
/// 这不是巧合，而是固件把真实容量**按固定系数压缩**后存进 16 位寄存器：
/// ```
/// 存储值 = 真实值 × (65500 / 80000)
/// ```
///
/// **后果**：仪表用压缩后的 `0x44` 算续航，因此续航被低估同样的比例。
/// 实测 87 km vs 应有的 106 km，比值 0.8185 ≈ 0.81875，完全吻合。
///
/// **所以**：续航不准不是电压档写错造成的，而是「80Ah 超出了 16 位寄存器
/// 的可表示范围」这一硬限制。改 Profile 容量码也无法修正 —— 容量档最大只有 55Ah，
/// 反而会离 80Ah 更远。
public enum CapacityScaleFactor {
    /// 16 位寄存器上限（mAh）。
    public static let maxRegisterValue = 65535

    /// 判定「疑似被缩放」的接近上限阈值（上限下方 1%）。
    public static let nearLimitRatio = 0.99

    /// 这个寄存器读数是否接近 16 位上限（疑似被压缩存储）。
    ///
    /// 真实的满容量不太可能恰好落在上限下方 1% 以内；
    /// 一旦出现，几乎都是「真实值超出 16 位后被压缩」的结果。
    public static func looksScaled(_ registerValue: Int) -> Bool {
        guard registerValue > 0 else { return false }
        return registerValue >= Int(Double(maxRegisterValue) * nearLimitRatio)
    }

    /// 由寄存器满容量和电池真实满容量推算出压缩系数。
    ///
    /// 系数 < 1 表示寄存器里的值比真实容量小，即发生了压缩。
    public static func scaleFactor(registerFull: Int, realFull: Int) -> Double? {
        guard registerFull > 0, realFull > 0 else { return nil }
        return Double(registerFull) / Double(realFull)
    }

    /// 用压缩系数还原真实容量。
    public static func restore(registerValue: Int, scaleFactor: Double) -> Int? {
        guard registerValue > 0, scaleFactor > 0, scaleFactor < 1 else { return nil }
        return Int((Double(registerValue) / scaleFactor).rounded())
    }

    /// 续航被低估的比例（百分比）。系数 0.81875 → 低估 18.125%。
    public static func rangeUnderestimatePercent(scaleFactor: Double) -> Double? {
        guard scaleFactor > 0, scaleFactor < 1 else { return nil }
        return (1.0 - scaleFactor) * 100.0
    }

    /// 给出人话解释。未检测到缩放返回 nil。
    public static func explanation(registerFull: Int, realFull: Int) -> String? {
        guard looksScaled(registerFull), realFull > registerFull else { return nil }
        guard let k = scaleFactor(registerFull: registerFull, realFull: realFull) else { return nil }
        let pct = (rangeUnderestimatePercent(scaleFactor: k) ?? 0)
        return "满容量寄存器 \(registerFull)mAh 已贴近 16 位上限 \(maxRegisterValue)mAh，"
            + "而电池真实满容量是 \(realFull)mAh，超出可表示范围。"
            + "固件按 \(String(format: "%.4f", k)) 的系数压缩存储，"
            + "导致仪表用压缩值算续航，低估约 \(String(format: "%.1f", pct))%。"
    }
}
