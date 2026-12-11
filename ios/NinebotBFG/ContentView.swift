import SwiftUI
import BFGCore

/// 主界面：扫描连接 → 配对 → 读取 → 写入。
///
/// 真机通过 CoreBluetooth 连接车辆。真车 BLE 行为需真车验证。
struct ContentView: View {
    @State private var status = "就绪"
    @State private var sn = ""
    @State private var result: Readout?
    @State private var error: String?
    @State private var busy = false
    @State private var client: BFGClient?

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
                    Button(action: { Task { await connect() } }) {
                        Text(sn.isEmpty ? "扫描并连接" : "重新连接")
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
            .navigationTitle("NinebotBFG")
        }
    }

    /// 真机：扫描 → 连接 → 配对。凭据存钥匙串，跨启动免按键。
    private func connect() async {
        busy = true
        error = nil
        status = "扫描中…"
        defer { busy = false }

        do {
            let transport = BleTransport()
            let creds = KeychainCredentialStore()
            let c = BFGClient(transport: transport, credentials: creds)
            // scanAndConnect 返回 14 位 SN，随后配对
            let discovered = try await transport.scanAndConnect()
            let paired = try await c.pair(deviceName: discovered)
            sn = paired
            client = c
            status = "已配对"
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
            guard let c = client else {
                throw BFGError.sessionNotEstablished
            }
            try await c.resumeSession(deviceKey: sn)
            let r = try await c.execute(operation: .readOnly, deviceKey: sn)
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
            guard let c = client else {
                throw BFGError.sessionNotEstablished
            }
            try await c.resumeSession(deviceKey: sn)
            _ = try await c.execute(operation: .writeProfile(profile), deviceKey: sn)
            status = "写入完成，正在验证…"
        } catch {
            self.error = "\(error)"
            status = "写入失败"
        }
    }
}
