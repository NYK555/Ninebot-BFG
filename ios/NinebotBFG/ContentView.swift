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
                            LabeledContent("Profile", value: "0x\(String(format: "%02X", r.profile))")
                            LabeledContent("计量模块电压", value: "\(BfgProfileCatalog.nominalVoltage(r.profile)) V")
                            LabeledContent("计量模块容量", value: BfgProfileCatalog.capacityText(BfgProfileCatalog.expectedCore(r.profile)))
                            LabeledContent("SOC", value: "\(r.soc)%")
                            LabeledContent("实测容量 0x1C", value: "\(r.capacity) mAh")
                            if r.disConfigRaw >= 0 {
                                LabeledContent("仪表配置 0x92", value: "0x\(String(format: "%02X", r.disConfigRaw))（\(r.disVoltage)V）")
                            }
                            if r.disVoltage > 0, BfgProfileCatalog.nominalVoltage(r.profile) != r.disVoltage {
                                Text("计量模块 \(BfgProfileCatalog.nominalVoltage(r.profile))V 与仪表 \(r.disVoltage)V 不一致，这是车辆当前的真实状态。本工具只写计量模块，不改仪表。")
                                    .font(.footnote)
                                    .foregroundColor(.orange)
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
                             disConfigRaw: r.disConfigRaw, disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw))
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
                             disConfigRaw: r.disConfigRaw, disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw))
            status = "读取完成"
            logger.action("读取完成：SOC=\(r.soc)% 容量=\(r.capacity)mAh 电压=\(r.nominalVoltage)V")

            // 刷新备份显示（execute 内部已自动保存写前快照）
            backup = c.loadBackup(serial: sn)
            if let b = backup {
                logger.action("原车参数已备份：\(b.summary)")
            } else {
                logger.error("原车参数不完整，未能保存备份（写入将被拒绝）")
            }

            // 用读到的电压/容量回填写入选择（只回填表里真实存在的档位）
            // 注意用 Profile 的**配置容量**回填，不要用 0x1C 的实测容量：
            // 0x1C 是电池实际满容量（你这台是 65500mAh），可能不在固件表内。
            if r.nominalVoltage > 0 {
                selectedVoltage = r.nominalVoltage
            }
            let configured = BfgProfileCatalog.expectedCore(r.profile)
            if configured > 0, capacityOptions.contains(configured) {
                selectedCapacityMah = configured
            }
            logger.info("当前车辆：Profile=0x\(String(format: "%02X", r.profile))"
                + "（\(BfgProfileCatalog.nominalVoltage(r.profile))V / \(BfgProfileCatalog.capacityText(configured))）"
                + "，仪表 0x92=0x\(String(format: "%02X", r.disConfigRaw))"
                + "（\(DisVoltageConfig.nominalVoltage(r.disConfigRaw))V）"
                + "，电池实测满容量=\(r.capacity)mAh")
        } catch {
            status = "读取失败"
            logger.error("读取失败：\(error)")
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
                             disVoltage: DisVoltageConfig.nominalVoltage(r.disConfigRaw))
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
