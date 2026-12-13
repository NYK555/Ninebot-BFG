import XCTest
@testable import BFGCore

/// 容量语义与电压基准失配测试。
///
/// **实测数据（2026-12-13，48V 档 / 13 串磷酸铁锂 80Ah）**
///
/// | 来源 | 满容量 | 剩余容量 | SOC |
/// |---|---|---|---|
/// | 电池 BMS App（真实） | 80000 mAh | 64800 mAh | 81% |
/// | BFG 0x1C / DIS 0x44 | 65500 mAh | 53055 mAh | 81% |
/// | DIS 0xB1（参考电压） | — | — | 5081 → 50.81V |
///
/// **结论：不是 16 位溢出，是电压基准失配。**
/// ```
/// 65500 × 50.81V = 3328.1 Wh
/// 80000 × 41.60V = 3328.0 Wh   ← 相差 0.0017%，能量守恒
/// ```
/// 而 `65500 × 50.81 / 80000 = 41.60V = 13 × 3.2V`（13 串铁锂标称）。
final class CapacityInferenceTests: XCTestCase {

    // MARK: - 0x1C 是满容量

    /// 实车比值：53055 / 65500 = 81.00%，与仪表 SOC 81% 完全吻合。
    func testCapacityRatioMatchesSoc() {
        let ratio = BFGClient.capacityRatio(remainingMah: 53055, fullMah: 65500)
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio!, 81.0, accuracy: 0.01, "0x44/0x1C 必须等于 SOC")
    }

    func testCapacityRatioRejectsInvalidInput() {
        XCTAssertNil(BFGClient.capacityRatio(remainingMah: 53055, fullMah: 0))
        XCTAssertNil(BFGClient.capacityRatio(remainingMah: -1, fullMah: 65500))
    }

    // MARK: - 参考电压换算

    /// 0xB1 = 5081 → 50.81V。
    func testReferenceVoltageFromB1() {
        let v = CapacityBasisMismatch.referenceVoltage(b1Raw: 5081)
        XCTAssertNotNil(v)
        XCTAssertEqual(v!, 50.81, accuracy: 0.001)
        XCTAssertNil(CapacityBasisMismatch.referenceVoltage(b1Raw: 0))
    }

    // MARK: - 能量守恒（核心证据）

    /// 实车能量守恒：65500 × 50.81 ≈ 80000 × 41.60。
    func testEnergyConservation() throws {
        let ref = try XCTUnwrap(CapacityBasisMismatch.referenceVoltage(b1Raw: 5081))
        let vReal = try XCTUnwrap(CapacityBasisMismatch.inferRealNominalVoltage(
            registerFull: 65500, referenceVoltage: ref, realCapacity: 80000))

        XCTAssertEqual(vReal, 41.60, accuracy: 0.01, "应反推出 13 串铁锂标称 41.6V")

        let eStored = 65500.0 * ref
        let eReal = 80000.0 * vReal
        XCTAssertEqual(eStored, eReal, accuracy: 1.0, "两侧能量必须相等")
        XCTAssertLessThan(abs(eStored - eReal) / eStored, 0.001, "误差应 < 0.1%")
    }

    /// 反推电压能识别出 13 串磷酸铁锂。
    func testInferPackHint() {
        let hint = CapacityBasisMismatch.batteryPackHint(nominalVoltage: 41.6)
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint!.contains("13 串磷酸铁锂"), "实际: \(hint!)")
    }

    // MARK: - 偏差百分比

    /// 显示偏低 18.125%。
    func testDeviationPercent() throws {
        let dev = try XCTUnwrap(CapacityBasisMismatch.deviationPercent(registerFull: 65500, realCapacity: 80000))
        XCTAssertEqual(dev, -18.125, accuracy: 0.01)

        let k = try XCTUnwrap(CapacityBasisMismatch.basisRatio(registerFull: 65500, realCapacity: 80000))
        XCTAssertEqual(k, 0.81875, accuracy: 0.00001)
    }

    // MARK: - 解释文本

    /// 有参考电压时，解释里必须点名「电压体系失配」，不能说「溢出」。
    func testExplanationNamesVoltageMismatch() throws {
        let why = try XCTUnwrap(CapacityBasisMismatch.explanation(
            registerFull: 65500, realCapacity: 80000, referenceVoltage: 50.81))
        XCTAssertTrue(why.contains("电压体系失配"), "实际: \(why)")
        XCTAssertTrue(why.contains("41.6"), "应给出推算电压，实际: \(why)")
        XCTAssertTrue(why.contains("13 串磷酸铁锂"), "应识别电池体系，实际: \(why)")
        XCTAssertFalse(why.contains("溢出") && !why.contains("不是寄存器溢出"), "不应误导为溢出: \(why)")
    }

    /// 容量相同不报警。
    func testNoExplanationForEqualCapacity() {
        XCTAssertNil(CapacityBasisMismatch.explanation(
            registerFull: 26000, realCapacity: 26000, referenceVoltage: 50.0))
        XCTAssertNil(CapacityBasisMismatch.explanation(
            registerFull: 55000, realCapacity: 55000, referenceVoltage: 50.0))
    }

    /// 差异不到 1% 时不报警。
    func testNoExplanationForTinyDeviation() {
        XCTAssertNil(CapacityBasisMismatch.explanation(
            registerFull: 79500, realCapacity: 80000, referenceVoltage: 41.6))
    }

    /// 没有参考电压时也能给出基本解释（不推测体系）。
    func testExplanationWithoutReferenceVoltage() throws {
        let why = try XCTUnwrap(CapacityBasisMismatch.explanation(
            registerFull: 65500, realCapacity: 80000, referenceVoltage: nil))
        XCTAssertTrue(why.contains("18.1"))
        XCTAssertFalse(why.contains("电压体系失配"))
    }

    // MARK: - 辅助信号

    /// 贴近上限只是辅助信号，不能当成「一定是溢出」。
    func testNearLimitIsOnlyAHint() {
        XCTAssertTrue(CapacityBasisMismatch.looksNearLimit(65500))
        XCTAssertTrue(CapacityBasisMismatch.looksNearLimit(65535))
        XCTAssertFalse(CapacityBasisMismatch.looksNearLimit(26000))
        XCTAssertFalse(CapacityBasisMismatch.looksNearLimit(0))
        XCTAssertEqual(CapacityBasisMismatch.maxRegisterValue, 65535)
    }
}
