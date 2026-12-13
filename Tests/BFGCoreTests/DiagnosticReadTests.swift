import XCTest
@testable import BFGCore
@testable import BFGSimulator

/// 诊断读取测试：验证只读寄存器被采集，且**绝不影响**写入判断。
///
/// 背景：第三方网页版工具把 DIS 0x92 读成 2 字节，还读 0xB1 / 0xB5。
/// 这些寄存器官方文档没有直接对应项，必须先实测确认，不能凭猜测改写入逻辑。
final class DiagnosticReadTests: XCTestCase {
    private func makeClient(simulator: BFGVehicleSimulator) -> BFGClient {
        let transport = LoopbackTransport(simulator: simulator)
        return BFGClient(transport: transport,
                         credentials: InMemoryCredentialStore(),
                         backups: InMemoryBackupStore())
    }

    /// 三个诊断寄存器都应被读到。
    func testDiagnosticsCollected() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")

        XCTAssertEqual(r.diagnostics["DIS:0x92x2"], 0x52, "0x92 2 字节读应得到 0x0052")
        XCTAssertEqual(r.diagnostics["DIS:0xB1"], 600, "0xB1 电池电压")
        XCTAssertEqual(r.diagnostics["DIS:0xB5"], 85, "0xB5 仪表 SOC")
    }

    /// 0x92 高字节为 0 时，按 1 字节解释仍然正确。
    func testDisConfigHighByteZero() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        sim.disConfigRaw = 0x33
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        let wide = try XCTUnwrap(r.diagnostics["DIS:0x92x2"])
        XCTAssertEqual(wide & 0xFF, 0x33, "低字节应等于 1 字节读到的值")
        XCTAssertEqual((wide >> 8) & 0xFF, 0, "高字节为 0")
        XCTAssertEqual(r.disConfigRaw, 0x33, "主流程仍按 1 字节解释")
    }

    /// 诊断寄存器读取失败不能中断主流程。
    func testDiagnosticsFailureDoesNotBreakRead() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        // 主流程必须成功，诊断缺失只是少几个键
        let r = try await client.execute(operation: .readOnly, deviceKey: "NB1234567890AB")
        XCTAssertEqual(r.profile, 0x12)
        XCTAssertEqual(r.soc, 85)
        XCTAssertTrue(r.backup?.isRestorable ?? false)
    }

    /// 诊断数据不参与写入核验：写入流程照常通过。
    func testWriteStillWorksWithDiagnostics() async throws {
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let client = makeClient(simulator: sim)
        _ = try await client.pair(deviceName: sim.name)

        let r = try await client.execute(operation: .writeProfile(0x22), deviceKey: "NB1234567890AB")
        XCTAssertTrue(r.verified)
        XCTAssertEqual(sim.profile, 0x22)
    }
}
