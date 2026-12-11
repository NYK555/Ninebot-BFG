import SwiftUI
import BFGCore

/// 主界面：扫描连接 → 配对 → 读取 → 写入，底部实时日志。
///
/// 真机通过 CoreBluetooth 连接车辆。真车 BLE 行为需真车验证。
struct ContentView: View {
    @State private var status = "就绪"
    @State private var sn = ""
    @State private var result: Readout?
    @State private var busy = false
    @State private var client: BFGClient?
    @State private var diag = DiagnosticRecorder()
    @StateObject private var logger = AppLogger.shared
    @State private var showFullLog = false

    struct Readout {
        var profile: Int
        var soc: Int
        var capacity: Int
        var voltage: Int
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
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
                    }
                }
                .frame(maxHeight: .infinity)

                logPanel
            }
            .navigationTitle("NinebotBFG")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完整日志") { showFullLog = true }
                        .font(.footnote)
                }
            }
            .sheet(isPresented: $showFullLog) { fullLogSheet }
        }
    }

    /// 底部实时日志面板。
    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("日志")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Spacer()
                Button(action: { logger.clear() }) {
                    Text("清空")
                        .font(.caption)
                }
                Button(action: { exportLog() }) {
                    Text("导出")
                        .font(.caption)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(logger.snapshot) { line in
                            Text("[\(line.timeText)] \(line.message)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(color(for: line.level))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .frame(height: 140)
                .background(Color(.systemGray6))
                .onChange(of: logger.snapshot.count) { _ in
                    if let last = logger.snapshot.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    /// 完整日志弹窗。
    private var fullLogSheet: some View {
        NavigationView {
            ScrollView {
                Text(logger.exportText())
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .navigationTitle("完整日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showFullLog = false }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("复制") {
                        UIPasteboard.general.string = logger.exportText()
                        logger.info("日志已复制到剪贴板")
                    }
                }
            }
        }
    }

    private func color(for level: AppLogger.LogLine.Level) -> Color {
        switch level {
        case .info: return .secondary
        case .action: return .primary
        case .error: return .red
        case .core: return .teal
        }
    }

    private func makeClient(transport: BFGTransport) -> BFGClient {
        BFGClient(transport: transport, credentials: KeychainCredentialStore(), diag: diag)
    }

    /// 真机：扫描 → 连接 → 配对。凭据存钥匙串，跨启动免按键。
    private func connect() async {
        busy = true
        status = "扫描中…"
        logger.action("开始扫描车辆")
        defer { busy = false }

        do {
            let transport = BleTransport()
            let c = makeClient(transport: transport)
            let discovered = try await transport.scanAndConnect()
            logger.action("发现车辆 SN=\(discovered)，开始配对")
            let paired = try await c.pair(deviceName: discovered)
            sn = paired
            client = c
            status = "已配对"
            logger.action("配对成功，SN=\(paired)")
        } catch {
            status = "连接失败"
            logger.error("连接失败：\(error)")
        }
    }

    private func read() async {
        busy = true
        status = "读取中…"
        logger.action("开始读取电量参数")
        defer { busy = false }

        do {
            guard let c = client else {
                throw BFGError.sessionNotEstablished
            }
            try await c.resumeSession(deviceKey: sn)
            let r = try await c.execute(operation: .readOnly, deviceKey: sn)
            result = Readout(profile: r.profile, soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage)
            status = "读取完成"
            logger.action("读取完成：SOC=\(r.soc)% 容量=\(r.capacity)mAh 电压=\(r.nominalVoltage)V")
        } catch {
            status = "读取失败"
            logger.error("读取失败：\(error)")
        }
    }

    private func writeProfile(_ profile: UInt8) async {
        busy = true
        status = "写入中…"
        logger.action("准备写入 Profile=0x\(String(profile, radix: 16))")
        defer { busy = false }

        do {
            guard let c = client else {
                throw BFGError.sessionNotEstablished
            }
            try await c.resumeSession(deviceKey: sn)
            _ = try await c.execute(operation: .writeProfile(profile), deviceKey: sn)
            status = "写入完成，正在验证…"
            logger.action("写入命令已发送，等待验证")
        } catch {
            status = "写入失败"
            logger.error("写入失败：\(error)")
        }
    }

    private func exportLog() {
        let text = logger.exportText()
        let activityVC = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .first?.present(activityVC, animated: true)
        logger.info("已打开日志导出")
    }
}
