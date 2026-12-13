import SwiftUI
import BFGCore

/// 主界面：扫描连接 → 配对 → 读取 → 选择电压/容量写入 → 回读核验，底部实时日志。
///
/// 真机通过 CoreBluetooth 连接车辆。真车 BLE 行为需真车验证。
struct ContentView: View {
    @State private var status = "就绪"
    @State private var sn = ""
    /// 电池真实满容量（mAh），用于判定 0x1C 是溢出还是电压基准失配。
    @State private var realCapacityMahInput: Int = 80000
    @State private var result: Readout?
    @State private var busy = false
    @State private var client: BFGClient?
    @State private var diag = DiagnosticRecorder()
    @StateObject private var logger = AppLogger.shared
    @State private var showFullLog = false

    // 写入选择：容量用 mAh 精确值（避免 Double 浮点误差导致查表失败）
    @State private var selectedVoltage = 48
    @State private var selectedCapacityMah = 20000

    // 设备列表
    @State private var scanning = false
    @State private var deviceList: [DiscoveredDevice] = []
    @State private var showDevicePicker = false
    @State private var pendingTransport: BleTransport?
    /// 当前已连接的传输层（配对/恢复会话后复用，避免重复握手）
    @State private var connectedTransport: BleTransport?
    /// 车原始蓝牙名（密钥由它派生，必须与配对时完全一致）
    @State private var deviceRawName = ""

    struct Readout {
        var profile: Int
        var soc: Int
        var capacity: Int
        var voltage: Int
        /// 仪表 0x92 原始值（与 Profile 的电压档是两个独立模块）
        var disConfigRaw: Int = -1
        var disVoltage: Int = -1
        /// 诊断读取的原始值（只读，不参与写入判断）
        var diagnostics: [String: Int] = [:]
        /// 仪表电量百分比（DIS 0xB5），仪表实际显示的值
        var disSoc: Int = -1
        /// 剩余容量（DIS 0x44）
        var remainingMah: Int = -1
        /// 0x44/0x1C 是否与 SOC 吻合（验证 0x1C 是满容量）
        var capacityRatioMatchesSoc = false
        /// 计量模块参考电压（V），来自 DIS 0xB1
        var referenceVoltage: Double = -1
        /// 0x1C × 参考电压 得到的能量（Wh）
        var energyWhStored: Int?
    }

    /// 当前车的原车参数备份。
    @State private var backup: VehicleBackup?
    @State private var showRestoreConfirm = false
    @State private var backupStore = BackupStore()

    /// 当前电压下可选的容量（mAh，来自 profile 表）。
    private var capacityOptions: [Int] {
        BfgProfileCatalog.capacities(forVoltage: selectedVoltage)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Form {
                    Section("连接") {
                        Button(action: { Task { await startScan() } }) {
                            Text(sn.isEmpty ? "扫描车辆" : "重新扫描")
                        }
                        .disabled(busy || scanning)
                        if scanning {
                            HStack {
                                ProgressView()
                                Text("扫描中…")
                            }
                        }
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
                            // 以仪表为准：仪表显示是用户实际看到的，且 0x92 编码已实证可用。
                            let meterVoltage = r.disVoltage > 0 ? r.disVoltage : BfgProfileCatalog.nominalVoltage(r.profile)
                            let gaugeVoltage = BfgProfileCatalog.nominalVoltage(r.profile)
                            LabeledContent("仪表显示电压（准）", value: "\(meterVoltage) V")
                            LabeledContent("仪表配置 0x92", value: "0x\(String(format: "%02X", r.disConfigRaw))")
                            LabeledContent("计量模块电压", value: gaugeVoltage > 0 ? "\(gaugeVoltage) V" : "无法识别")
                            LabeledContent("Profile", value: "0x\(String(format: "%02X", r.profile))")
                            LabeledContent("仪表电量 0xB5（准）", value: r.disSoc >= 0 ? "\(r.disSoc)%" : "未读到")
                            LabeledContent("Profile 容量档", value: BfgProfileCatalog.capacityText(BfgProfileCatalog.expectedCore(r.profile)))
                            LabeledContent("BFG 计量 SOC", value: "\(r.soc)%")
                            if r.capacity > 0 {
                                LabeledContent("满容量 0x1C", value: "\(r.capacity) mAh（\(BfgProfileCatalog.capacityText(r.capacity))）")
                            }
                            if r.disSoc >= 0, r.disSoc != r.soc {
                                Text("仪表电量 \(r.disSoc)% 与 BFG 计量 SOC \(r.soc)% 不一致。仪表以 0xB5 为准，计量板独立计算。")
                                    .font(.footnote)
                                    .foregroundColor(.orange)
                            }
                            // 0x1C 是**满容量**（BAT_TOTAL_CAPACITY 语义），不是剩余容量。
                            // 实测：0x44/0x1C = 81.00%，与仪表 SOC 81% 完全吻合 → 0x1C 是分母。
                            if r.capacityRatioMatchesSoc {
                                LabeledContent("0x44/0x1C", value: String(format: "%.2f%%（与 SOC 一致）", Double(r.remainingMah) / Double(r.capacity) * 100))
                            }

                            if meterVoltage > 0, gaugeVoltage > 0, meterVoltage != gaugeVoltage {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("计量模块记的是 \(gaugeVoltage)V，仪表显示 \(meterVoltage)V。以仪表为准，计量模块需要改成 \(meterVoltage)V。")
                                        .font(.footnote)
                                        .foregroundColor(.orange)
                                    Button(role: .destructive, action: { Task { await correctGaugeVoltage(to: meterVoltage) } }) {
                                        Text("按仪表校正计量模块为 \(meterVoltage)V")
                                    }
                                    .disabled(busy || sn.isEmpty)
                                    .font(.footnote)
                                }
                            }

                            // 容量偏差分析：用能量守恒区分「16 位溢出」和「电压基准失配」。
                            if r.capacity > 0, r.referenceVoltage > 0 {
                                VStack(alignment: .leading, spacing: 6) {
                                    LabeledContent("0x1C × 0xB1",
                                                   value: "\(r.energyWhStored ?? 0) Wh")
                                    HStack {
                                        Text("电池真实容量")
                                            .font(.footnote)
                                        Spacer()
                                        TextField("例如 80000", value: $realCapacityMahInput, format: .number)
                                            .keyboardType(.numberPad)
                                            .multilineTextAlignment(.trailing)
                                            .frame(width: 110)
                                        Text("mAh").font(.footnote)
                                    }
                                    if let why = CapacityBasisMismatch.explanation(
                                        registerFull: r.capacity,
                                        realCapacity: realCapacityMahInput,
                                        referenceVoltage: r.referenceVoltage) {
                                        Text(why)
                                            .font(.footnote)
                                            .foregroundColor(.orange)
                                        if let v = CapacityBasisMismatch.inferRealNominalVoltage(
                                            registerFull: r.capacity,
                                            referenceVoltage: r.referenceVoltage,
                                            realCapacity: realCapacityMahInput) {
                                            Text("反推电池标称电压 \(String(format: "%.2f", v))V"
                                                + (CapacityBasisMismatch.batteryPackHint(nominalVoltage: v).map { "（\($0)）" } ?? "")
                                                + "。计量模块按 \(String(format: "%.2f", r.referenceVoltage))V 折算，属于电压体系失配。")
                                                .font(.footnote)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    Text("0x1C 是 16 位寄存器（上限 \(CapacityBasisMismatch.maxRegisterValue)mAh）。"
                                        + "它可能因电压基准不同而偏小，不一定代表电池容量真的不足。")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                }
                            }

                            if !r.diagnostics.isEmpty {
                                DisclosureGroup("诊断读数（只读，仅供参考）") {
                                    if let wide = r.diagnostics["DIS:0x92x2"] {
                                        LabeledContent("0x92 双字节", value: String(format: "0x%04X", wide))
                                    }
                                    Text("这些寄存器仅用于核实仪表配置位宽，不参与任何写入判断。")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                }
                                .font(.footnote)
                            }
                        }
                    }

                    backupSection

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
            .sheet(isPresented: $showDevicePicker) { devicePickerSheet }
        }
    }

    /// 原车参数备份区：读取成功后自动保存，可一键写回。
    private var backupSection: some View {
        Section("原车参数备份") {
            if let b = backup {
                LabeledContent("备份时间", value: backupTimeText(b.savedAt))
                LabeledContent("Profile", value: "0x\(String(format: "%02X", b.profile))")
                LabeledContent("电压", value: "\(b.profileVoltage) V")
                LabeledContent("容量", value: "\(b.profileCapacity) mAh")
                LabeledContent("仪表配置", value: "0x\(String(format: "%02X", b.disConfigRaw))")

                Button(role: .destructive, action: { Task { await restore() } }) {
                    Text("恢复原车参数")
                }
                .disabled(busy || sn.isEmpty || !b.isRestorable)

                if let why = b.notRestorableReason {
                    Text(why)
                        .font(.footnote)
                        .foregroundColor(.orange)
                } else if let warn = b.restoreWarning {
                    Text(warn)
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
            } else {
                Text("读取成功后会自动保存原车参数，写入前必须已有备份。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func backupTimeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    /// 用备份把车写回原值。
    private func restore() async {
        guard let b = backup, let c = client else { return }
        let ok = await confirmDialog(
            title: "恢复原车参数",
            message: "将把车辆写回：\nProfile 0x\(String(format: "%02X", b.profile))（\(b.profileVoltage)V / \(b.profileCapacity)mAh）\n仪表配置 0x\(String(format: "%02X", b.disConfigRaw))\n\n仅在写入后参数异常时使用。确认恢复？")
        guard ok else { return }

        busy = true
        status = "恢复中…"
        logger.action("开始恢复原车参数")
        defer { busy = false }

        do {
            try await ensureSession(c)
            let r = try await c.restore(from: b)
            result = Readout(profile: r.profile, soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage,
                             disConfigRaw: r.disConfigRaw, disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw),
                             diagnostics: r.diagnostics, disSoc: r.disSoc,
                             remainingMah: r.remainingMah,
                             capacityRatioMatchesSoc: r.capacityRatioMatchesSoc,
                             referenceVoltage: r.referenceVoltage,
                             energyWhStored: r.energyWhStored)
            status = "已恢复原车参数"
            logger.action("恢复完成：Profile=0x\(String(r.profile, radix: 16)) DIS=0x\(String(r.disConfigRaw, radix: 16))")
        } catch {
            status = "恢复失败"
            logger.error("恢复失败：\(error)")
        }
    }

    /// 写入区：电压 + 容量选择。
    ///
    /// 容量只能从固件真实支持的档位里选（见 `BfgProfileCatalog`），
    /// 不做「手动输入任意值」—— 表里没有的容量车端根本不认，写进去等于没写。
    private var writeSection: some View {
        Section("写入（电压 + 容量）") {
            Picker("电池电压", selection: $selectedVoltage) {
                Text("72V").tag(72)
                Text("60V").tag(60)
                Text("48V").tag(48)
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedVoltage) { _ in
                let opts = capacityChoices
                if let first = opts.first {
                    selectedCapacityMah = first.capacity
                }
                logger.info("切换电压为 \(selectedVoltage)V，可选容量：\(opts.map { BfgProfileCatalog.capacityText($0.capacity) }.joined(separator: "、"))")
            }

            Picker("电池容量", selection: $selectedCapacityMah) {
                ForEach(capacityChoices, id: \.capacity) { choice in
                    Text("\(BfgProfileCatalog.capacityText(choice.capacity))  ·  0x\(String(format: "%02X", choice.profile))")
                        .tag(choice.capacity)
                }
            }

            if let profile = selectedProfileByte {
                LabeledContent("Profile 字节", value: "0x\(String(format: "%02X", profile))")
                LabeledContent("写入后容量", value: BfgProfileCatalog.capacityText(selectedCapacityMah))
            }

            Button(action: { Task { await writeBattery() } }) {
                Text("写入参数")
            }
            .disabled(busy || sn.isEmpty || selectedProfileByte == nil)

            Text("只写计量模块 Profile（电压档 + 容量），不动仪表配置。写入后自动回读核验。")
                .font(.footnote)
                .foregroundColor(.secondary)

            // 容量上限必须说清楚：Profile 只有 4 位容量码，物理上写不进大容量。
            Text("容量上限：Profile 的容量只有 4 位（16 档），固件表最大 \(BfgProfileCatalog.capacityText(BfgProfileCatalog.maxSupportedCapacity))。"
                + "80、88、100、120、150、175 Ah 在协议里没有对应编码，无法写入。"
                + "若电池标称容量更大，容量档无法按真实值配置 —— 这种车应以「只校正电压」为主。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    /// 当前电压下所有可选容量档位（含对应的 profile 字节）。
    private var capacityChoices: [(capacity: Int, profile: Int)] {
        BfgProfileCatalog.profileChoices(forVoltage: selectedVoltage)
    }

    /// 当前选择对应的 profile 字节。找不到返回 nil（此时禁止写入）。
    private var selectedProfileByte: Int? {
        capacityChoices.first { $0.capacity == selectedCapacityMah }?.profile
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

    /// 设备列表弹窗：只列出名字含 14 位 SN 的车辆，用户手动点选目标车。
    private var devicePickerSheet: some View {
        NavigationView {
            List {
                ForEach(deviceList) { device in
                    Button(action: { Task { await selectDevice(device) } }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.displayName)
                                    .font(.system(.body, design: .monospaced))
                                if device.rawName != device.name {
                                    Text(device.rawName)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Text(device.systemConnected ? "系统蓝牙已连接" : "广播中")
                                    .font(.caption)
                                    .foregroundColor(device.systemConnected ? .teal : .secondary)
                            }
                            Spacer()
                            if device.systemConnected {
                                Text("已连接")
                                    .font(.caption)
                                    .foregroundColor(.teal)
                            } else {
                                Text("RSSI \(device.rssi)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .disabled(busy)
                }
                if deviceList.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("没有发现 14 位 SN 的车辆")
                            .font(.headline)
                        Text("列表只显示名字里带 14 位序列号的设备（例如 4LDAG2629J0590）。\n\n如果车辆就在旁边却扫不到：\n1. 打开车电源，靠近 1 米内\n2. 关掉「九号出行」App（它会一直占着车）\n3. 到 设置 → 蓝牙，把车辆「忽略/断开」\n4. 回来重新扫描")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
            .navigationTitle("选择车辆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("重新扫描") { showDevicePicker = false; Task { await startScan() } }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { showDevicePicker = false }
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
        BFGClient(transport: transport, credentials: KeychainCredentialStore(), diag: diag, backups: backupStore)
    }

    /// 第一步：扫描附近 BLE 设备（只收 14 位 SN 的车），弹出列表供用户手动选择目标车。
    private func startScan() async {
        busy = true
        scanning = true
        status = "扫描中…"
        deviceList = []
        logger.action("开始扫描，只收录名字含 14 位序列号的车辆")
        defer { busy = false; scanning = false }

        let transport = BleTransport()
        transport.onLog = { line in
            AppLogger.shared.core(line)
        }
        pendingTransport = transport
        do {
            let list = try await transport.scanForDevices(timeout: 12)
            deviceList = list
            let connectedCount = list.filter { $0.systemConnected }.count
            logger.action("扫描完成，发现 \(list.count) 台九号车辆（其中 \(connectedCount) 台已被系统蓝牙连接）")
            for d in list {
                logger.info("  \(d.name)  \(d.systemConnected ? "已连接" : "RSSI \(d.rssi)")  原名=\(d.rawName)")
            }
            status = list.isEmpty ? "未发现车辆" : "请从列表选择车辆"
            showDevicePicker = true
        } catch {
            status = "扫描失败"
            logger.error("扫描失败：\(error)")
        }
    }

    /// 第二步：用户选中一台设备，连接 → 配对。
    private func selectDevice(_ device: DiscoveredDevice) async {
        showDevicePicker = false
        guard let transport = pendingTransport else {
            logger.error("传输层已失效，请重新扫描")
            return
        }
        busy = true
        status = "连接中…"
        logger.action("选择车辆 \(device.name)，开始连接")
        defer { busy = false }

        do {
            let rawName = try await transport.connectToDevice(id: device.id)
            deviceRawName = rawName
            connectedTransport = transport
            logger.info("已连接，蓝牙名 = \(rawName)")
            let c = makeClient(transport: transport)

            // 已有凭据（之前配对过）：直接恢复会话，免按键；否则走完整配对
            if let _ = KeychainCredentialStore().load(deviceKey: device.name) {
                logger.action("已有 \(device.name) 的配对凭据，直接恢复会话")
                try await c.resumeSession(deviceKey: device.name, deviceName: rawName)
                sn = device.name
                client = c
                status = "已连接"
                logger.action("会话恢复成功，SN=\(device.name)")
            } else {
                let paired = try await c.pair(deviceName: rawName)
                sn = paired
                client = c
                status = "已配对"
                logger.action("配对成功，SN=\(paired)")
            }
            // 载入这台车之前保存的备份（跨启动有效）
            backup = c.loadBackup(serial: sn)
            if let b = backup {
                logger.info("已载入历史备份：\(b.summary)")
            }
        } catch {
            connectedTransport = nil
            status = "连接失败"
            logger.error("连接失败：\(error)")
        }
    }

    /// 确保拿到一个可用会话。
    ///
    /// 关键：配对/恢复成功后车端已进入加密会话，**同一条连接上不能再发 PRE_COMM**
    /// （车端会忽略或直接断连）。只有连接断了才重新握手。
    private func ensureSession(_ c: BFGClient) async throws {
        if let t = connectedTransport, t.hasActiveSession {
            logger.info("复用当前连接上的加密会话，无需重新握手")
            return
        }
        // 连接已断：先重连再握手，否则 PRE_COMM 必然超时
        if let t = connectedTransport, !t.isConnected {
            logger.action("连接已断开，尝试重新连接…")
            do {
                try await t.reconnect()
                logger.action("重连成功，重新建立会话")
            } catch {
                logger.error("重连失败：\(error)")
                throw error
            }
        }
        logger.action("会话不可用，重新建立（PRE_COMM + AUTH）")
        try await c.resumeSession(deviceKey: sn, deviceName: deviceRawName)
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
            try await ensureSession(c)
            let r = try await c.execute(operation: .readOnly, deviceKey: sn)
            result = Readout(profile: r.profile, soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage,
                             disConfigRaw: r.disConfigRaw, disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw),
                             diagnostics: r.diagnostics, disSoc: r.disSoc,
                             remainingMah: r.remainingMah,
                             capacityRatioMatchesSoc: r.capacityRatioMatchesSoc,
                             referenceVoltage: r.referenceVoltage,
                             energyWhStored: r.energyWhStored)
            status = "读取完成"
            logger.action("读取完成：SOC=\(r.soc)% 容量=\(r.capacity)mAh 电压=\(r.nominalVoltage)V")

            // 刷新备份显示（execute 内部已自动保存写前快照）
            backup = c.loadBackup(serial: sn)
            if let b = backup {
                logger.action("原车参数已备份：\(b.summary)")
            } else {
                logger.error("原车参数不完整，未能保存备份（写入将被拒绝）")
            }

            // 回填写入选择。
            //
            // 电压：**以仪表显示为准**。仪表是用户实际看到的，且 0x92 编码已实证可用；
            // 计量模块的 Profile 电压码可能配错（实车就出现过仪表 48V、计量 60V）。
            // 所以这里优先取仪表电压，取不到才退回 Profile。
            let meterV = DisVoltageConfig.nominalVoltage(r.disConfigRaw)
            let gaugeV = BfgProfileCatalog.nominalVoltage(r.profile)
            let authoritative = meterV > 0 ? meterV : gaugeV
            if authoritative > 0 {
                selectedVoltage = authoritative
            }
            if meterV > 0, gaugeV > 0, meterV != gaugeV {
                logger.error("电压不一致：仪表=\(meterV)V，计量模块=\(gaugeV)V。按规则以仪表为准，写入目标电压默认设为 \(meterV)V。")
            }

            // 容量：用 Profile 的配置容量回填（0x1C 是电池实测满容量，可能超出固件表）
            let configured = BfgProfileCatalog.expectedCore(r.profile)
            if configured > 0, BfgProfileCatalog.capacities(forVoltage: selectedVoltage).contains(configured) {
                selectedCapacityMah = configured
            }
            logger.info("当前车辆：仪表=\(authoritative)V，计量 Profile=0x\(String(format: "%02X", r.profile))"
                + "（\(gaugeV)V / 档位\(BfgProfileCatalog.capacityText(configured))），"
                + "满容量 0x1C=\(r.capacity)mAh（\(BfgProfileCatalog.capacityText(r.capacity))），"
                + "剩余 0x44=\(r.remainingMah)mAh，SOC=\(r.soc)%")
            if r.capacityRatioMatchesSoc {
                logger.info("0x44/0x1C = \(String(format: "%.2f", Double(r.remainingMah) / Double(r.capacity) * 100))%，与 SOC 一致 → 确认 0x1C 是满容量")
            }
            if r.capacity > 0, r.referenceVoltage > 0 {
                logger.info("0x1C × 0xB1 = \(r.energyWhStored ?? 0)Wh（参考电压 \(String(format: "%.2f", r.referenceVoltage))V）")
                logger.info("如需判定 0x1C 偏小的原因，请在界面填入电池真实容量（如 80000 mAh）")
            }
        } catch {
            status = "读取失败"
            logger.error("读取失败：\(error)")
        }
    }

    /// 按仪表显示的电压校正计量模块，**保持当前容量档不变**。
    ///
    /// 只改 Profile 的电压码（低半字节），容量 index（高半字节）原样保留。
    /// 这样即使容量档不在固件表里（例如车上是 26Ah 而表里没这个组合），
    /// 也能只把电压纠正过来，不会连带改掉容量。
    private func correctGaugeVoltage(to voltage: Int) async {
        guard let c = client, let r = result else { return }

        let index = (r.profile >> 4) & 0x0F
        let target = BfgProfileCatalog.profile(capacityIndex: index, voltage: voltage)
        guard target > 0 else {
            logger.error("无法为 \(voltage)V 构造 Profile（当前 index=\(index)）")
            status = "校正失败"
            return
        }
        guard target != r.profile else {
            logger.info("计量模块电压已是 \(voltage)V，无需校正")
            return
        }

        let gaugeV = BfgProfileCatalog.nominalVoltage(r.profile)
        let capText = BfgProfileCatalog.capacityText(BfgProfileCatalog.expectedCore(target))
        let ok = await confirmDialog(
            title: "按仪表校正计量模块",
            message: "计量模块：\(gaugeV)V → \(voltage)V（以仪表为准）\n"
                + "容量档保持不变：\(capText)\n"
                + "Profile：0x\(String(format: "%02X", r.profile)) → 0x\(String(format: "%02X", target))\n\n"
                + "写入前已备份原车参数，可随时恢复。确认校正？")
        guard ok else {
            logger.info("用户取消电压校正")
            return
        }

        busy = true
        status = "校正中…"
        logger.action("按仪表校正计量模块电压：\(gaugeV)V → \(voltage)V，Profile 0x\(String(format: "%02X", r.profile)) → 0x\(String(format: "%02X", target))")
        defer { busy = false }

        do {
            try await ensureSession(c)
            let out = try await c.execute(operation: .writeProfile(UInt8(target)), deviceKey: sn)
            let after = out.afterProfile >= 0 ? out.afterProfile : out.profile
            result = Readout(profile: after, soc: out.soc, capacity: out.capacity,
                             voltage: BfgProfileCatalog.nominalVoltage(after),
                             disConfigRaw: out.disConfigRaw,
                             disVoltage: DisVoltageConfig.nominalVoltage(out.disConfigRaw),
                             disSoc: out.disSoc,
                             remainingMah: out.remainingMah,
                             capacityRatioMatchesSoc: out.capacityRatioMatchesSoc,
                             referenceVoltage: out.referenceVoltage,
                             energyWhStored: out.energyWhStored)
            if out.verified {
                status = "校正完成，核验通过"
                logger.action("校正成功：计量模块现为 \(BfgProfileCatalog.nominalVoltage(after))V / \(BfgProfileCatalog.capacityText(BfgProfileCatalog.expectedCore(after)))")
            } else {
                status = "校正已发送，未通过核验"
                logger.error("校正未通过核验，实际 Profile=0x\(String(format: "%02X", after))")
            }
            backup = c.loadBackup(serial: sn)
        } catch {
            status = "校正失败"
            logger.error("校正失败：\(error)")
        }
    }

    /// 当前选择的 profile 字节（不在表里则抛错）。
    private func targetProfile() throws -> Int {
        guard let profile = selectedProfileByte else {
            throw BFGError.invalidArgument(
                "\(selectedVoltage)V 下没有 \(BfgProfileCatalog.capacityText(selectedCapacityMah)) 这个档位")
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

        let capacityText = BfgProfileCatalog.capacityText(selectedCapacityMah)
        let ok = await confirmDialog(
            title: "确认写入",
            message: "电压 \(selectedVoltage)V，容量 \(capacityText)\nProfile = 0x\(String(format: "%02X", profile))\n\n写入前已备份原车参数，可随时恢复。\n确认车型与电池配置正确？")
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
            try await ensureSession(c)
            let r = try await c.execute(operation: .writeProfile(UInt8(profile)), deviceKey: sn)
            result = Readout(profile: r.afterProfile >= 0 ? r.afterProfile : r.profile,
                             soc: r.soc, capacity: r.capacity, voltage: r.nominalVoltage,
                             disConfigRaw: r.disConfigRaw,
                             disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw),
                             disSoc: r.disSoc,
                             remainingMah: r.remainingMah,
                             capacityRatioMatchesSoc: r.capacityRatioMatchesSoc,
                             referenceVoltage: r.referenceVoltage,
                             energyWhStored: r.energyWhStored)
            if r.verified {
                status = "写入完成，核验通过"
                logger.action("写入完成，回读核验通过（\(r.verifyReads) 次读取），实际 Profile=0x\(String(r.afterProfile, radix: 16))")
                if let b = backup {
                    logger.info("如需回退，可点「恢复原车参数」写回 \(b.summary)")
                }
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
