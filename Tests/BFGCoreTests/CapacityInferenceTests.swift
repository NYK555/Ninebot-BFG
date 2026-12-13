import XCTest
@testable import BFGCore

/// 容量语义与 16 位压缩检测测试。
///
/// **实测数据（2026-12-13，48V / 80Ah / 磷酸铁锂 13 串）**
///
/// | 来源 | 满容量 | 剩余容量 | SOC |
/// |---|---|---|---|
/// | 电池 BMS App | 80000 mAh | 64800 mAh | 81% |
/// | BFG 0x1C / DIS 0x44 | 65500 mAh | 53055 mAh | 81% |
///
/// 结论：`0x1C` 是**满容量**，`0x44` 是**剩余容量**。
/// 80Ah 装不进 16 位寄存器（上限 65535），固件按 0.81875 压缩存储，
/// 导致仪表续航等比低估（87km vs 应有 106km）。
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

    // MARK: - 16 位压缩检测

    /// 65500 贴近 65535 上限 → 判定为疑似压缩。
    func testLooksScaledNearLimit() {
        XCTAssertTrue(CapacityScaleFactor.looksScaled(65500))
        XCTAssertTrue(CapacityScaleFactor.looksScaled(65535))
        // 正常小容量不应误报
        XCTAssertFalse(CapacityScaleFactor.looksScaled(26000))
        XCTAssertFalse(CapacityScaleFactor.looksScaled(55000))
        XCTAssertFalse(CapacityScaleFactor.looksScaled(0))
        XCTAssertFalse(CapacityScaleFactor.looksScaled(-1))
    }

    /// 80Ah 超出 16 位可表示范围。
    func test80AhExceedsRegister() {
        XCTAssertGreaterThan(80000, CapacityScaleFactor.maxRegisterValue)
        XCTAssertEqual(CapacityScaleFactor.maxRegisterValue, 65535)
    }

    // MARK: - 压缩系数

    /// 实车系数 65500/80000 = 0.81875，同时吻合满容量与剩余容量两条线。
    func testRealVehicleScaleFactor() throws {
        let k = try XCTUnwrap(CapacityScaleFactor.scaleFactor(registerFull: 65500, realFull: 80000))
        XCTAssertEqual(k, 0.81875, accuracy: 0.00001)

        // 用同一系数还原剩余容量，应得到 64800（电池 App 读数）
        let restored = try XCTUnwrap(CapacityScaleFactor.restore(registerValue: 53055, scaleFactor: k))
        XCTAssertEqual(restored, 64800, accuracy: 1, "53055 / 0.81875 = 64800")
    }

    /// 续航低估比例 = 1 - 系数。
    func testRangeUnderestimate() throws {
        let k = try XCTUnwrap(CapacityScaleFactor.scaleFactor(registerFull: 65500, realFull: 80000))
        let pct = try XCTUnwrap(CapacityScaleFactor.rangeUnderestimatePercent(scaleFactor: k))
        XCTAssertEqual(pct, 18.125, accuracy: 0.01, "续航低估 18.125%")

        // 实测 87km / 应有 106km ≈ 0.8185 ≈ 系数
        XCTAssertEqual(87.0 / 106.3, k, accuracy: 0.002)
    }

    /// 未超限时不给出解释（避免误报）。
    func testNoExplanationForNormalCapacity() {
        XCTAssertNil(CapacityScaleFactor.explanation(registerFull: 26000, realFull: 26000))
        XCTAssertNil(CapacityScaleFactor.explanation(registerFull: 55000, realFull: 55000))
    }

    /// 超限时给出可读解释。
    func testExplanationForScaledCapacity() {
        let why = CapacityScaleFactor.explanation(registerFull: 65500, realFull: 80000)
        XCTAssertNotNil(why)
        XCTAssertTrue(why!.contains("0.8188") || why!.contains("0.8187"))
    }

    /// 系数无效时不还原。
    func testRestoreRejectsBadFactor() {
        XCTAssertNil(CapacityScaleFactor.restore(registerValue: 53055, scaleFactor: 0))
        XCTAssertNil(CapacityScaleFactor.restore(registerValue: 53055, scaleFactor: 1.5))
    }
}
