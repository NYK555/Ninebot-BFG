import XCTest
@testable import BFGCore

/// 容量语义与反推测试。
///
/// 关键前提：寄存器 0x1C 是**剩余容量**，不是满容量。
/// 这个前提曾经搞错，导致误判「65500mAh 接近 16 位上限、疑似截断」。
/// 实际用剩余容量 + SOC 反推，满容量约 80.9Ah，与 80Ah 标称电池完全吻合。
final class CapacityInferenceTests: XCTestCase {

    /// 实车数据：剩余 65500mAh、SOC 81% → 满容量约 80.9Ah。
    func testRealVehicleInfers80Ah() {
        let full = BFGClient.inferredFullCapacity(soc: 81, remainingMah: 65500)
        XCTAssertNotNil(full)
        // 65500 / 0.81 = 80864 → 按 100mAh 取整 = 80900
        XCTAssertEqual(full, 80900)
        let ah = Double(full!) / 1000.0
        XCTAssertEqual(ah, 80.9, accuracy: 0.5, "应接近 80Ah 标称容量")
    }

    /// 反推出的容量确实超出固件表，所以容量档不能按真实值写入。
    func testInferred80AhIsNotWritable() {
        let full = BFGClient.inferredFullCapacity(soc: 81, remainingMah: 65500)!
        XCTAssertFalse(BfgProfileCatalog.isWritableCapacity(full))
        XCTAssertGreaterThan(full, BfgProfileCatalog.maxSupportedCapacity)
    }

    /// SOC=100 时剩余容量就等于满容量。
    func testFullSocRemainingEqualsFull() {
        XCTAssertEqual(BFGClient.inferredFullCapacity(soc: 100, remainingMah: 26000), 26000)
    }

    /// SOC 为 0 无法反推（除零）。
    func testZeroSocReturnsNil() {
        XCTAssertNil(BFGClient.inferredFullCapacity(soc: 0, remainingMah: 65500))
    }

    /// 剩余容量无效时无法反推。
    func testInvalidRemainingReturnsNil() {
        XCTAssertNil(BFGClient.inferredFullCapacity(soc: 81, remainingMah: 0))
        XCTAssertNil(BFGClient.inferredFullCapacity(soc: 81, remainingMah: -1))
    }

    /// 常见容量组合都能反推回原值（自洽性）。
    func testRoundTripForCommonCapacities() {
        for full in [10500, 20000, 26000, 36000, 55000] {
            for soc in [25, 50, 81, 100] {
                let remaining = Int(Double(full) * Double(soc) / 100.0)
                let inferred = BFGClient.inferredFullCapacity(soc: soc, remainingMah: remaining)
                XCTAssertNotNil(inferred)
                // 允许 100mAh 取整误差
                XCTAssertEqual(Double(inferred!), Double(full), accuracy: 200,
                               "\(full)mAh @ \(soc)% 反推不一致")
            }
        }
    }
}
