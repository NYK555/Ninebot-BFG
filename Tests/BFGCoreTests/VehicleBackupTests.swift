import XCTest
@testable import BFGCore

/// 原车参数备份 / 恢复的判定测试。
///
/// 重点覆盖：DIS 0x92 是厂商私有值（如 0x33）时，仍应能备份与恢复。
/// `isObserved` 只用于「写入需额外警告」，不能当成「禁止操作」。
final class VehicleBackupTests: XCTestCase {
    private func make(profile: Int, dis: Int) -> VehicleBackup {
        VehicleBackup(serial: "4LDAG2629J0590",
                      profile: profile, disConfigRaw: dis,
                      soc: 81, capacity: 65500,
                      dashboardVersion: 0x221, meterVersion: 0x351,
                      centreVersion: 0x754, colorDisplayVersion: 0x25F)
    }

    /// 实车出现过的组合：Profile=0x51（60V 档）+ DIS=0x33（48V 档）。
    func testVendorDisValueIsRestorable() {
        let b = make(profile: 0x51, dis: 0x33)
        XCTAssertTrue(b.isRestorable, "0x33 电压档可识别，应该能备份恢复")
        XCTAssertNil(b.notRestorableReason)
        XCTAssertNotNil(b.restoreWarning, "不在常见集合内应给出警告")
        XCTAssertEqual(b.disVoltage, 48)
        XCTAssertEqual(b.profileVoltage, 60)
    }

    /// 以仪表为准：仪表 48V 正确，计量模块 60V 配错，权威电压必须是 48V。
    func testAuthoritativeVoltagePrefersMeter() {
        let b = make(profile: 0x51, dis: 0x33)
        XCTAssertTrue(b.voltageMismatch, "两处电压不一致应被标记")
        XCTAssertEqual(b.authoritativeVoltage, 48, "仪表 48V 为准，不能取计量模块的 60V")
    }

    /// 两处一致时不算不一致，权威电压照常。
    func testVoltageMatchNoMismatch() {
        // Profile 0x52 = 48V；DIS 0x53 = 48V
        let b = make(profile: 0x52, dis: 0x53)
        XCTAssertFalse(b.voltageMismatch)
        XCTAssertEqual(b.authoritativeVoltage, 48)
    }

    /// 仪表读不到时退回 Profile。
    func testAuthoritativeVoltageFallsBackToProfile() {
        let b = make(profile: 0x51, dis: 0x00)
        XCTAssertEqual(b.disVoltage, -1)
        XCTAssertEqual(b.authoritativeVoltage, 60)
        XCTAssertFalse(b.voltageMismatch)
    }

    func testObservedValuesHaveNoWarning() {
        for raw in [0xC1, 0xC2, 0x51, 0x52, 0x53] {
            let b = make(profile: 0x12, dis: raw)
            XCTAssertTrue(b.isRestorable)
            XCTAssertNil(b.restoreWarning, "0x\(String(raw, radix: 16)) 是常见值，不应有警告")
        }
    }

    /// 低半字节无法识别电压档 → 不可恢复。
    func testUnrecognizableDisIsNotRestorable() {
        let b = make(profile: 0x12, dis: 0x00)
        XCTAssertFalse(b.isRestorable)
        XCTAssertNotNil(b.notRestorableReason)
    }

    func testUnrecognizableProfileIsNotRestorable() {
        let b = make(profile: 0x0F, dis: 0x52)
        XCTAssertFalse(b.isRestorable)
        XCTAssertNotNil(b.notRestorableReason)
    }

    /// 没读到（-1）不能当作 0 处理。
    func testMissingReadsAreNotRestorable() {
        XCTAssertFalse(make(profile: -1, dis: 0x52).isRestorable)
        XCTAssertFalse(make(profile: 0x12, dis: -1).isRestorable)
    }

    /// 备份要能 JSON 往返（落盘依赖 Codable）。
    func testBackupCodableRoundTrip() throws {
        let b = make(profile: 0x51, dis: 0x33)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let data = try enc.encode(b)
        let back = try dec.decode(VehicleBackup.self, from: data)
        XCTAssertEqual(back.profile, b.profile)
        XCTAssertEqual(back.disConfigRaw, b.disConfigRaw)
        XCTAssertEqual(back.serial, b.serial)
        XCTAssertTrue(back.isRestorable)
    }
}
