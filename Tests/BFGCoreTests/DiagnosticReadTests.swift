import XCTest
@testable import BFGCore
@testable import BFGSimulator

/// 仪表电量 / 电压读取测试。
///
/// 关键事实（已对照 Android 原版与官方协议文档核实）：
/// - 仪表显示的电量来自 **DIS 0xB5（rBattery）**，不是 BFG 计量板的 SOC（0x02）。
/// - Android 原版用 0xB5 作为 `disSoc` 参与通信模式判定。
/// - DIS 0xB1（rVrlaVoltage）是仪表侧铅酸电压。
final class DiagnosticReadTests: XCTestCase {
    private func makeClient(simulator: BFGVehicleSimulator) -> BFGClient {
        let transport = LoopbackTransport(simulator: simulator)
        return BFGClient(transport: transport,
                         credentials: InMemoryCredentialStore(),
                         backups: InMemoryBackupStore())
    }

    /// 仪表电量 0xB5 必须被读到，且与 BFG SOC 是独立字段。
    func testDashboardSocIsReadSeparately() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        sim.soc = 85
        sim.disSoc = 72   // 故意与 BFG SOC 不同，验证是独立来源
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")

        XCTAssertEqual(r.disSoc, 72, "仪表电量应来自 0xB5，而不是 BFG SOC")
        XCTAssertEqual(r.soc, 85, "BFG SOC 保持独立")
    }

    /// 仪表电压 0xB1 被读到。
    func testDashboardVoltageRead() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        sim.disBatteryVoltage = 512
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        XCTAssertEqual(r.disVrlaVoltage, 512)
    }

    /// 0x92 双字节诊断仍保留，高字节为 0 时按 1 字节处理。
    func testDisConfigWideReadDiagnostic() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        sim.disConfigRaw = 0x33
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        let wide = try XCTUnwrap(r.diagnostics["DIS:0x92x2"])
        XCTAssertEqual(wide & 0xFF, 0x33)
        XCTAssertEqual((wide >> 8) & 0xFF, 0)
        XCTAssertEqual(r.disConfigRaw, 0x33)
    }

    /// 写入流程不受新增读取影响。
    func testWriteStillWorks() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .writeProfile(0x22), deviceKey: "NB1234567890AB")
        XCTAssertTrue(r.verified)
        XCTAssertEqual(sim.profile, 0x22)
    }

    /// 模拟器默认值自洽：0x44/0x1C 应等于 SOC。
    func testSimulatorCapacityIsSelfConsistent() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        XCTAssertTrue(r.capacityRatioMatchesSoc,
                      "0x44=\(r.remainingMah) / 0x1C=\(r.capacity) 应等于 SOC=\(r.soc)")
    }

    /// 复现实车场景：80Ah 被压缩成 65500 存储。
    func testScaledCapacityIsDetected() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        // 复现实车读数：满容量压缩为 65500，剩余 53055，SOC 81%
        sim.capacity = 65500
        sim.disRemainingMah = 53055
        sim.soc = 81
        sim.disSoc = 81
        sim.disBatteryVoltage = 5081   // 50.81V，实车 DIS 0xB1 读数
        sim.profile = 0x51
        sim.disConfigRaw = 0x33
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        XCTAssertEqual(r.capacity, 65500)
        XCTAssertEqual(r.remainingMah, 53055)
        XCTAssertTrue(r.capacityRatioMatchesSoc, "53055/65500 = 81%，与 SOC 一致")
        XCTAssertEqual(r.referenceVoltage, 50.81, accuracy: 0.001)
        // 能量守恒：65500 × 50.81 = 3328.1Wh
        XCTAssertEqual(r.energyWhStored ?? 0, 3328, accuracy: 1)

        // 用真实 80Ah 判定：应识别为电压基准失配，而不是溢出
        let why = try XCTUnwrap(r.evaluateCapacityBasis(realCapacity: 80000))
        XCTAssertTrue(why.contains("电压体系失配"), "实际: \(why)")
        let vReal = try XCTUnwrap(r.inferNominalVoltage(realCapacity: 80000))
        XCTAssertEqual(vReal, 41.60, accuracy: 0.01, "13 串铁锂标称 41.6V")
        let dev = try XCTUnwrap(r.capacityDeviationPercent(realCapacity: 80000))
        XCTAssertEqual(dev, -18.125, accuracy: 0.01)
    }
}
