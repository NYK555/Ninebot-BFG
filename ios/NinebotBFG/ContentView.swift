import SwiftUI
import BFGCore

/// 主界面：扫描连接 → 配对 → 读取 → 选择电压/容量写入 → 回读核验，底部实时日志。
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

    // 写入选择
    @State private var selectedVoltage = 48
    @State private var selectedCapacity: Double = 20
    @State private var manualCapacityText = ""
    @State private var useManualCapacity = false

    struct Readout {
        var profile: Int
        var soc: Int
        var capacity: Int
        var voltage: Int
    }

    /// 当前电压下可选的容量（mAh，来自 profile 表）。
    private var capacityOptions: [Double] {
        BfgProfileCatalog.capacities(forVoltage: selectedVoltage).map { Double($0) / 1000.0 }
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

                    writeSection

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

    /// 写入区：电压 + 容量选择（支持手动编辑）。
    private var writeSection: some View {
        Section("写入（电压 + 容量）") {
            Picker("电池电压", selection: $selectedVoltage) {
                Text("48V").tag(48)
                Text("60V").tag(60)
                Text("72V").tag(72)
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedVoltage) { _ in
                // 切换电压时，容量选项会变，重置为该电压下第一个候选
                let opts = capacityOptions
                if let first = opts.first {
                    selectedCapacity = first
                }
                logger.info("切换电压为 \(selectedVoltage)V，可选容量：\(opts.map { "\($0)Ah" }.joined(separator: ", "))")
            }

            Toggle("手动输入容量", isOn: $useManualCapacity)

            if useManualCapacity {
                HStack {
                    TextField("容量 (Ah)", text: $manualCapacityText)
                        .keyboardType(.decimalPad)
                    Text("Ah")
                        .foregroundColor(.secondary)
                }
            } else {
                Picker("电池容量", selection: $selectedCapacity) {
                    ForEach(capacityOptions, id: \.self) { ah in
                        Text("\(ah, specifier: "%.1f") Ah").tag(ah)
                    }
                }
            }

            Button(action: { Task { await writeBattery() } }) {
                Text("写入参数")
            }
            .disabled(busy || sn.isEmpty || !canWrite)

            Text("写入前会要求二次确认。写入后自动回读核验，确认车辆已生效。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private var canWrite: Bool {
        if useManualCapacity {
            return Double(manualCapacityText) != nil
        }
        return capacityOptions.contains(selectedCapacity)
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

            // 用读到的电压/容量回填写入选择，减少手动输入出错
            if r.nominalVoltage > 0 {
                selectedVoltage = r.nominalVoltage
            }
            if r.capacity > 0 {
                let ah = Double(r.capacity) / 1000.0
                let opts = capacityOptions
                if opts.contains(ah) {
                    selectedCapacity = ah
                }
            }
        } catch {
            status = "读取失败"
            logger.error("读取失败：\(error)")
        }
    }

    /// 计算当前选择的 profile 字节。
    private func targetProfile() throws -> Int {
        let capacityAh: Double
        if useManualCapacity {
            guard let v = Double(manualCapacityText), v > 0 else {
                throw BFGError.invalidArgument("容量无效")
            }
            capacityAh = v
        } else {
            capacityAh = selectedCapacity
        }
        let capacityMah = Int((capacityAh * 1000).rounded())
        let index = BfgProfileCatalog.index(forCapacity: capacityMah, voltage: selectedVoltage)
        guard index >= 0 else {
            throw BFGError.invalidArgument("该电压下没有对应 \(capacityAh)Ah 的档位，请改用预设容量")
        }
        let profile = BfgProfileCatalog.profile(capacityIndex: index, voltage: selectedVoltage)
        guard profile >= 0 else {
            throw BFGError.invalidArgument("无法构造 profile 字节")
        }
        return profile
    }

    /// 写入前二次确认，然后写入 + 回读核验。
    private func writeBattery() async {
        let profile: Int
        do {
            profile = try targetProfile()
        } catch {
            logger.error("参数无效：\(error)")
            status = "参数无效"
            return
        }

        let capacityText = useManualCapacity ? manualCapacityText : "\(selectedCapacity, specifier: "%.1f")"
        let ok = await confirmDialog(
            title: "确认写入",
            message: "电压 \(selectedVoltage)V，容量 \(capacityText)Ah\nProfile = 0x\(String(profile, radix: 16))\n\n写入有风险，确认车型与电池配置正确？")
        guard ok else {
            logger.info("用户取消写入")
            return
        }

        busy = true
        status = "写入中…"
        logger.action("准备写入 电压=\(selectedVoltage)V 容量=\(capacityText)Ah Profile=0x\(String(profile, radix: 16))")
        defer { busy = false }

        do {
            guard let c = client else {
                throw BFGError.sessionNotEstablished
            }
            try await c.resumeSession(deviceKey: sn)
            let r = try await c.execute(operation: .writeProfile(UInt8(profile)), deviceKey: sn)
            result = Readout(profile: r.afterProfile >= 0 ? r.afterProfile : r.profile,
                             soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage)
            if r.verified {
                status = "写入完成，核验通过"
                logger.action("写入完成，回读核验通过（\(r.verifyReads) 次读取），实际 Profile=0x\(String(r.afterProfile, radix: 16))")
            } else {
                status = "写入未核验通过"
                logger.error("写入后核验未通过")
            }
        } catch {
            status = "写入失败"
            logger.error("写入失败：\(error)")
        }
    }

    /// 弹出二次确认对话框（在 MainActor 上）。
    @MainActor
    private func confirmDialog(title: String, message: String) async -> Bool {
        await withCheckedContinuation { cont in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in cont.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "确认写入", style: .destructive) { _ in cont.resume(returning: true) })
            UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
                .first?.present(alert, animated: true)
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
