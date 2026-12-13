import XCTest
@testable import BFGCore

/// Profile 表 / 电压码 / 容量表的逐项断言（与 Android `BfgProfileCatalog.java` 比对）。
///
/// 这台车出现过的疑点：原车 48V 被解析成 60V。
/// 根因是 Profile 与 DIS 0x92 是两套独立编码，不是解析错。
/// 本测试把两套编码都钉死，防止以后再改错。
final class ProfileCatalogTests: XCTestCase {

    // MARK: - 电压码（Profile 低半字节）

    func testProfileVoltageCode() {
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x50), 72)
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x51), 60)
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x52), 48)
        XCTAssertEqual(BfgProfileCatalog.voltageCode(72), 0)
        XCTAssertEqual(BfgProfileCatalog.voltageCode(60), 1)
        XCTAssertEqual(BfgProfileCatalog.voltageCode(48), 2)
    }

    /// 实车 0x51 必须是 60V / 26000mAh，不能是 48V。
    func testRealVehicleProfile() {
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x51), 60)
        XCTAssertEqual(BfgProfileCatalog.expectedCore(0x51), 26000)
    }

    func testInvalidVoltageCodeRejected() {
        // 低半字节 3..F 都不是合法电压码
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x53), -1)
        XCTAssertEqual(BfgProfileCatalog.expectedCore(0x53), -1)
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x5F), -1)
    }

    // MARK: - DIS 0x92（另一套独立编码，低半字节 1/2/3）

    func testDisVoltageCode() {
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x01), 72)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x02), 60)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x03), 48)
        // 实车 0x33 是 48V
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x33), 48)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x51), 72)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x52), 60)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0xC2), 60)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x00), -1)
    }

    /// 两套编码不能互相套用：Profile 的 0x52=48V，DIS 的 0x52=60V。
    func testTwoEncodingsAreIndependent() {
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(0x52), 48)
        XCTAssertEqual(DisVoltageConfig.nominalVoltage(0x52), 60)
    }

    // MARK: - 容量表

    /// 72V / 60V 的容量集合。
    func testCapacityList72And60() {
        let expected = [10500, 13000, 14000, 18000, 20000, 22000, 26000,
                        36000, 38000, 39000, 45000, 46000, 52000, 55000]
        XCTAssertEqual(BfgProfileCatalog.capacities(forVoltage: 72), expected)
        XCTAssertEqual(BfgProfileCatalog.capacities(forVoltage: 60), expected)
    }

    /// 48V 多一个 24.5Ah 例外，且**没有** 26Ah；总数仍是 14（一进一出）。
    func testCapacityList48() {
        let expected = [10500, 13000, 14000, 18000, 20000, 22000, 24500,
                        36000, 38000, 39000, 45000, 46000, 52000, 55000]
        let list = BfgProfileCatalog.capacities(forVoltage: 48)
        XCTAssertEqual(list, expected)
        XCTAssertTrue(list.contains(24500), "48V 必须有 24.5Ah 例外")
        XCTAssertFalse(list.contains(26000), "48V 不应有 26Ah（index=5 会变成 24.5Ah）")
        XCTAssertEqual(list.count, 14)
    }

    /// index=5 在 48V 下是 24.5Ah，在 72/60V 下是 26Ah。
    func testIndex5Exception() {
        XCTAssertEqual(BfgProfileCatalog.expectedCore(0x52), 24500)
        XCTAssertEqual(BfgProfileCatalog.expectedCore(0x50), 26000)  // index=5, code=0 → 72V → 26Ah
        XCTAssertEqual(BfgProfileCatalog.expectedCore(0x51), 26000)  // index=5, code=1 → 60V → 26Ah
    }

    /// 每个档位都能反查到 profile 字节，且写出来的 profile 解析回同一容量。
    func testProfileChoicesRoundTrip() {
        for voltage in [72, 60, 48] {
            let choices = BfgProfileCatalog.profileChoices(forVoltage: voltage)
            XCTAssertFalse(choices.isEmpty, "\(voltage)V 应至少有一个档位")
            for c in choices {
                XCTAssertEqual(BfgProfileCatalog.expectedCore(c.profile), c.capacity,
                               "\(voltage)V \(c.capacity)mAh 的 profile 0x\(String(c.profile, radix: 16)) 解析不一致")
                XCTAssertEqual(BfgProfileCatalog.nominalVoltage(c.profile), voltage)
            }
            // 容量升序
            XCTAssertEqual(choices.map { $0.capacity }, choices.map { $0.capacity }.sorted())
        }
    }

    /// 同一容量对应多个 index 时取最小 index（保证稳定）。
    func testDuplicateCapacityPicksLowestIndex() {
        // 18Ah 在 index 0x2 和 0xF 都存在，应取 0x2
        let choice = BfgProfileCatalog.profileChoices(forVoltage: 60)
            .first { $0.capacity == 18000 }
        XCTAssertEqual(choice?.profile, 0x21)
    }

    func testCapacityText() {
        XCTAssertEqual(BfgProfileCatalog.capacityText(20000), "20 Ah")
        XCTAssertEqual(BfgProfileCatalog.capacityText(10500), "10.5 Ah")
        XCTAssertEqual(BfgProfileCatalog.capacityText(24500), "24.5 Ah")
    }

    /// 表里不存在的容量不能构造出 profile。
    func testUnknownCapacityRejected() {
        XCTAssertEqual(BfgProfileCatalog.index(forCapacity: 32000, voltage: 60), -1)
        XCTAssertEqual(BfgProfileCatalog.index(forCapacity: 80000, voltage: 60), -1)
        // 48V 下 26Ah 不存在
        XCTAssertEqual(BfgProfileCatalog.index(forCapacity: 26000, voltage: 48), -1)
    }

    // MARK: - 容量硬上限（协议限制）

    /// Profile 容量只有 4 位，表里最大 55Ah。大容量在协议里没有编码位。
    func testCapacityHardLimit() {
        XCTAssertEqual(BfgProfileCatalog.maxSupportedCapacity, 55000)
        for ah in [80, 88, 100, 120, 150, 175] {
            let mah = ah * 1000
            XCTAssertFalse(BfgProfileCatalog.isWritableCapacity(mah),
                           "\(ah)Ah 不应被认为可写（协议里没有这个编码）")
            for voltage in [72, 60, 48] {
                XCTAssertEqual(BfgProfileCatalog.index(forCapacity: mah, voltage: voltage), -1)
            }
        }
    }

    /// 固件表内的容量都可写。
    func testAllTableCapacitiesAreWritable() {
        for voltage in [72, 60, 48] {
            for cap in BfgProfileCatalog.capacities(forVoltage: voltage) {
                XCTAssertTrue(BfgProfileCatalog.isWritableCapacity(cap), "\(cap)mAh 应可写")
            }
        }
    }

    /// 只改电压码时容量 index 必须原样保留（用于按仪表校正电压）。
    func testVoltageOnlyCorrectionKeepsCapacityIndex() {
        // 实车：Profile=0x51（index=5 → 60V），仪表 48V，需校正为 0x52
        let index = (0x51 >> 4) & 0x0F
        XCTAssertEqual(index, 5)
        let corrected = BfgProfileCatalog.profile(capacityIndex: index, voltage: 48)
        XCTAssertEqual(corrected, 0x52)
        XCTAssertEqual(BfgProfileCatalog.nominalVoltage(corrected), 48)
        // 48V 下 index=5 是 24.5Ah 例外，容量档确实保住了 index
        XCTAssertEqual(BfgProfileCatalog.expectedCore(corrected), 24500)
    }
}
