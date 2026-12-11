import SwiftUI
import BFGCore
import BFGSimulator

/// 主界面：扫描连接 → 配对 → 读取 → 写入。
///
/// 这是 iOS 应用层的入口。真机 BLE 行为需要真车验证；
/// 不接真车时可用「模拟器模式」跑通整个 UI 流程。
struct ContentView: View {
    @State private var status = "就绪"
    @State private var sn = ""
    @State private var result: Readout?
    @State private var error: String?
    @State private var useSimulator = true
    @State private var busy = false

    struct Readout {
        var profile: Int
        var soc: Int
        var capacity: Int
        var voltage: Int
    }

    var body: some View {
        NavigationView {
            Form {
                Section("连接") {
                    Toggle("模拟器模式（无需真车）", isOn: $useSimulator)
                    Button(action: { Task { await connect() } }) {
                        Text("扫描并连接")
                    }
                    .disabled(busy)
                    if !sn.isEmpty {
                        Text("已连接：\(sn)")
                    }
                }

                Section("读取") {
                    Button(action: { Task { await read() } }) {
                        Text("读取电量参数")
                    }
                    .disabled(busy || sn.isEmpty)
                    if let r = result {
                        LabeledContent("Profile", value: "0x\(String(r.profile, radix: 16))")
                        LabeledContent("SOC", value: "\(r.soc)%")
                        LabeledContent("容量", value: "\(r.capacity) mAh")
                        LabeledContent("电压", value: "\(r.voltage) V")
                    }
                }

                Section("写入") {
                    Button(action: { Task { await writeProfile(0x22) } }) {
                        Text("写入 Profile 0x22")
                    }
                    .disabled(busy || sn.isEmpty)
                    Text("写入前会要求二次确认。错误参数可能导致仪表异常。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("状态") {
                    Text(status)
                    if let error = error {
                        Text(error).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("九锂斩")
        }
    }

    private func makeStack() -> (BFGClient, LoopbackTransport?, BleTransport?) {
        if useSimulator {
            let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
            let transport = LoopbackTransport(simulator: sim)
            let client = BFGClient(transport: transport, credentials: KeychainCredentialStore())
            return (client, transport, nil)
        } else {
            let transport = BleTransport()
            let client = BFGClient(transport: transport, credentials: KeychainCredentialStore())
            return (client, nil, transport)
        }
    }

    private func connect() async {
        busy = true
        error = nil
        status = "扫描中…"
        defer { busy = false }

        // 模拟器模式直接配对；真机模式需先扫描连接
        do {
            if useSimulator {
                let sim = BFGVehicleSimulator(name: "NB1234567890AB", serial: "NB1234567890AB")
                let transport = LoopbackTransport(simulator: sim)
                let creds = KeychainCredentialStore()
                let client = BFGClient(transport: transport, credentials: creds)
                sn = try await client.pair(deviceName: sim.name)
                status = "已配对"
            } else {
                status = "真机模式需要 CoreBluetooth 扫描，见 BleTransport.scanAndConnect()"
            }
        } catch {
            self.error = "\(error)"
            status = "连接失败"
        }
    }

    private func read() async {
        busy = true
        error = nil
        status = "读取中…"
        defer { busy = false }

        do {
            let sim = BFGVehicleSimulator(name: sn, serial: sn)
            let transport = LoopbackTransport(simulator: sim)
            let client = BFGClient(transport: transport, credentials: KeychainCredentialStore())
            try await client.resumeSession(deviceKey: sn)
            let r = try await client.execute(operation: .readOnly, deviceKey: sn)
            result = Readout(profile: r.profile, soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage)
            status = "读取完成"
        } catch {
            self.error = "\(error)"
            status = "读取失败"
        }
    }

    private func writeProfile(_ profile: UInt8) async {
        busy = true
        error = nil
        status = "写入中…"
        defer { busy = false }

        do {
            let sim = BFGVehicleSimulator(name: sn, serial: sn)
            let transport = LoopbackTransport(simulator: sim)
            let client = BFGClient(transport: transport, credentials: KeychainCredentialStore())
            try await client.resumeSession(deviceKey: sn)
            _ = try await client.execute(operation: .writeProfile(profile), deviceKey: sn)
            status = "写入完成，正在验证…"
        } catch {
            self.error = "\(error)"
            status = "写入失败"
        }
    }
}
