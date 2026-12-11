import Foundation
import BFGCore
import BFGSimulator

/// 命令行演示：用环回传输跑一次完整的配对 + 读取 + 写入流程。
/// 无需真车，证明核心层在 Linux/macOS 上能跑通。
@main
struct BFGDemo {
    static func main() async {
        print("=== Ninebot-BFG 演示 ===\n")

        // 1. 起一个车辆模拟器（60V 车型）
        let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
        let transport = LoopbackTransport(simulator: sim)
        let creds = InMemoryCredentialStore()
        let client = BFGClient(transport: transport, credentials: creds)

        do {
            // 2. 配对：现场生成密钥 + 车端确认
            print("【配对】")
            let sn = try await client.pair(deviceName: sim.name)
            print("  配对成功，SN = \(sn)\n")

            // 3. 只读：采集 Profile / SOC / 容量 / 版本
            print("【只读采集】")
            var result = try await client.execute(operation: .readOnly, deviceKey: sn)
            printReadonly(result)

            // 4. 决策通信模式
            print("\n【通信模式】")
            if let d = result.decision {
                print("  模式：\(d.mode.label)")
                print("  可写：\(d.writeSupported)")
                print("  原因：\(d.reason)")
            }

            // 5. 写入 Profile（改成 0x22 → 48V / 10500mAh）
            print("\n【写入 Profile 0x22】")
            result = try await client.execute(operation: .writeProfile(0x22), deviceKey: sn)
            print("  写入命令已发送：\(result.writeCommandSent)")
            print("  写入 ACK 已收到：\(result.writeAckSeen)")
            print("  车辆当前 Profile = 0x\(String(result.profile, radix: 16))")

            // 6. 验证写入生效
            print("\n【验证】")
            print("  期望容量（Profile 0x22）= \(BfgProfileCatalog.expectedCore(0x22)) mAh")
            print("  车辆实际容量 = \(result.capacity) mAh")

            print("\n=== 演示完成 ===")
        } catch {
            print("\n【错误】\(error)")
        }
    }

    private static func printReadonly(_ r: BFGClient.Result) {
        print("  SN = \(r.serial)")
        print("  Profile = 0x\(String(r.profile, radix: 16))，标称电压 = \(BfgProfileCatalog.nominalVoltage(r.profile))V")
        print("  SOC = \(r.soc)%")
        print("  容量 = \(r.capacity) mAh")
        print("  DIS 0x92 = 0x\(String(r.disConfigRaw, radix: 16))，电压 = \(r.nominalVoltage)V")
        print("  仪表版本 = 0x\(String(r.dashboardVersion, radix: 16))")
        print("  计量版本 = 0x\(String(r.meterVersion, radix: 16))")
        print("  中控版本 = 0x\(String(r.centreVersion, radix: 16))")
        print("  能量 = \(r.energyWh) Wh，剩余 = \(r.remainingMah) mAh")
    }
}
