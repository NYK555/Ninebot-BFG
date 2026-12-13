import Foundation

/// 完整的 BFG 配对 + 读 + 写编排（移植自 `BfgBleClient.java` 的核心状态机）。
///
/// iOS 版以 14 位 SN 作为设备身份主键（CoreBluetooth 不暴露 MAC）。
/// 配对流程是自足的：现场生成密钥 + 车端按键确认，不依赖九号数据库。
///
/// 客户端只看到明文协议帧；加解密由 `BFGTransport` 封装。
public final class BFGClient {
    public enum Operation: Equatable {
        case readOnly
        case writeProfile(UInt8)
        case writeDisVoltage(Int)  // 目标电压档位（72/60/48）
    }

    public struct Result {
        public var profile: Int = -1
        public var soc: Int = -1
        public var capacity: Int = -1
        public var disConfigRaw: Int = -1
        public var nominalVoltage: Int = -1
        public var dashboardVersion: Int = -1
        public var meterVersion: Int = -1
        public var centreVersion: Int = -1
        /// 彩屏仪表版本（DIS 0xD1），与计量模块版本是两回事。
        public var colorDisplayVersion: Int = -1
        public var energyWh: Int = -1
        public var remainingMah: Int = -1
        /// 仪表侧电量百分比（DIS 0xB5 / `rBattery`）。
        ///
        /// 这是**仪表实际显示的电量**，由仪表自己聚合 BMS 数据算出，
        /// 与 BFG 计量板的 SOC（0x02）是两个独立来源。
        /// Android 原版用它作为 `disSoc` 参与通信模式判定。
        public var disSoc: Int = -1
        /// 仪表侧电压（DIS 0xB1 / `rVrlaVoltage`），铅酸电压读数。
        public var disVrlaVoltage: Int = -1
        /// 0x44 / 0x1C 的比值是否与仪表 SOC 吻合（验证 0x1C 是满容量）。
        public var capacityRatioMatchesSoc = false
        /// 0x1C × 参考电压（0xB1）得到的能量（Wh）。
        public var energyWhStored: Int?
        /// 计量模块采用的参考电压（V），来自 DIS 0xB1。
        public var referenceVoltage: Double = -1
        public var scannedCapacity: Int = -1
        public var writeCommandSent = false
        public var writeAckSeen = false
        /// 写入后回读核验相关（问题3：写入后必须再读一次确认生效）。
        public var afterProfile: Int = -1
        public var verified: Bool = false
        public var verifyReads: Int = 0
        public var decision: CommunicationModeResolver.Decision?
        public var serial: String = ""
        public var writeBlockedReason: String?
        /// 读取成功后自动生成的备份（写前快照）。
        public var backup: VehicleBackup?
        /// 诊断读取的原始值（只读，不参与任何写入判断）。
        ///
        /// 键为 `"模块:寄存器"`，例如 `"DIS:0x92"`。用于核实「仪表是否用 2 字节
        /// 存容量档」这类假设 —— 这些读取永远不参与写入决策。
        public var diagnostics: [String: Int] = [:]

        /// 用「电池真实满容量」判定 0x1C 是 16 位溢出还是电压基准失配。
        ///
        /// 两种可能都会让寄存器值小于真实容量，必须用**能量守恒**区分：
        /// - 电压基准失配：`0x1C × 参考电压 ≈ 真实容量 × 电池标称电压`
        ///   实车 `65500 × 50.81 = 3328.1Wh ≈ 80000 × 41.6 = 3328.0Wh` ✓
        /// - 16 位溢出：`0x1C` 应恰为 65535（被截断），能量关系不成立
        ///
        /// - Parameter realCapacity: 电池真实满容量（mAh），来自用户输入的容量选择。
        /// - Returns: 人话解释；未检测到异常或数据不足时返回 nil。
        public func evaluateCapacityBasis(realCapacity: Int) -> String? {
            guard realCapacity > 0, capacity > 0 else { return nil }
            return CapacityBasisMismatch.explanation(
                registerFull: capacity,
                realCapacity: realCapacity,
                referenceVoltage: referenceVoltage > 0 ? referenceVoltage : nil
            )
        }

        /// 由能量守恒推算电池标称电压（V）。数据不足返回 nil。
        ///
        /// 实车 `65500 × 50.81 / 80000 = 41.60V`，恰为 13 串磷酸铁锂标称 `13 × 3.2`。
        public func inferNominalVoltage(realCapacity: Int) -> Double? {
            guard referenceVoltage > 0 else { return nil }
            return CapacityBasisMismatch.inferRealNominalVoltage(
                registerFull: capacity,
                referenceVoltage: referenceVoltage,
                realCapacity: realCapacity
            )
        }

        /// 容量显示偏差百分比。负值表示显示偏低。实车 −18.1%。
        public func capacityDeviationPercent(realCapacity: Int) -> Double? {
            CapacityBasisMismatch.deviationPercent(registerFull: capacity, realCapacity: realCapacity)
        }
    }

    private let transport: BFGTransport
    private let credentials: PairingCredentialStore
    private let diag: DiagnosticRecorder
    private let backups: VehicleBackupStore

    public init(transport: BFGTransport,
                credentials: PairingCredentialStore,
                diag: DiagnosticRecorder? = nil,
                backups: VehicleBackupStore? = nil) {
        self.transport = transport
        self.credentials = credentials
        self.diag = diag ?? DiagnosticRecorder()
        self.backups = backups ?? InMemoryBackupStore()
    }

    // MARK: - 配对

    /// 完整配对流程，严格对齐 Android `BfgBleClient` 状态机：
    ///
    /// 1. PRE_COMM（initialKey 加密）→ 应答含 authParam16 + SN14
    /// 2. 现场生成 32 字节密钥；用 (password[0..16], authParam) 建立会话
    /// 3. 计数器归 2，发 3 次 AUTH 探测，每次间隔 510ms，**不等回复、收到的帧全部丢弃**
    /// 4. 再等 510ms，切到蓝牙名派生密钥，发 SET_PWD（32 字节密钥）
    /// 5. 只等车端推送（60 秒）：status=0 继续等按键，status=1 表示确认
    /// 6. 用新凭据重新建立会话 + AUTH 验证
    ///
    /// 返回车辆 SN（14 位）。
    @discardableResult
    public func pair(deviceName: String) async throws -> String {
        transport.configure(deviceName: deviceName)
        // 无论成功失败，退出时都解除丢弃模式（避免污染后续会话）
        defer { transport.setDiscardIncoming(false) }
        diag.log("开始配对，蓝牙名 = \(deviceName)")

        // 1. PRE_COMM：取 authParam + SN
        guard let preCommPlain = try await transport.sendPreComm(NinebotFrame.preComm) else {
            throw BFGError.invalidFrame("PRE_COMM 无回复；请唤醒车辆后重试")
        }
        let (authParam, serialBytes) = try parsePreComm(preCommPlain)
        let sn = String(bytes: serialBytes, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard DeviceRecord.isFourteenCharSN(sn) else {
            throw BFGError.invalidFrame("PRE_COMM 未返回合法 14 位 SN（得到 \"\(sn)\"）")
        }
        diag.log("PRE_COMM 收到 SN = \(sn)")

        // 2. 生成 32 字节密钥，用 (pwd[0..16], authParam) 建立会话
        let pwd32 = Self.randomBytes(32)
        let pwd16 = Array(pwd32.prefix(16))
        try transport.establishSession(password16: pwd16, authParam16: authParam)
        transport.resetSessionCounter(2)
        diag.log("已用现场密钥建立会话")

        // 3. 三次 AUTH 探测：原版发完立刻排下一个（间隔 510ms），不等回复；
        //    探测期间收到的任何帧都丢弃（原版 WAIT_PAIR_AUTH_RETRIES 直接 return）。
        let authPlain = NinebotFrame.authHeader + serialBytes
        transport.setDiscardIncoming(true)

        for attempt in 0..<3 {
            try transport.sendSessionFireAndForget(authPlain)
            diag.log("AUTH 探测 \(attempt + 1)/3 已发送")
            try await Task.sleep(nanoseconds: 510_000_000)
        }

        // 4. 切到蓝牙名派生密钥，发 SET_PWD
        //
        // 注意顺序：先解除丢弃，再发 SET_PWD。车端收到 SET_PWD 会立刻推送
        // status=0（等你按键），若此时仍在丢弃模式，这一帧会被吃掉，
        // 之后就没有推送可等了。
        // 探测阶段的迟到回包由下面的等待循环按「MAC 失败 / 非 SET_PWD」过滤掉。
        transport.setDiscardIncoming(false)
        try transport.establishNameSession(authParam16: authParam)
        let setPwdPlain = NinebotFrame.setPwdHeader + pwd32
        try transport.sendSessionFireAndForget(setPwdPlain)
        diag.log("配对请求已发出；请在车辆上按键确认（60 秒内）")

        // 5. 只等车端推送，绝不重发（重发会打乱车端状态机）
        let deadline = Date().addingTimeInterval(60)
        var confirmed = false
        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let reply: [UInt8]?
            do {
                reply = try await transport.awaitNotify(timeoutSeconds: remaining)
            } catch {
                // 迟到的探测回包用旧密钥解不开，MAC 会失败；忽略并继续等真正的确认。
                diag.log("收到无法解密的帧（多半是探测迟到回包），继续等待按键")
                continue
            }
            guard let reply = reply else { break }

            guard NinebotFrame.isFrame(reply, src: NinebotFrame.Port.bleBoard,
                                       dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.setPwd) else {
                diag.log("等待期间收到非配对应答，忽略")
                continue
            }
            guard reply.count == 7 else {
                diag.log("配对应答长度异常（\(reply.count) 字节），忽略")
                continue
            }
            if reply[6] == 0 {
                diag.log("车端尚未确认，继续等待按键…")
                continue
            }
            if reply[6] != 1 {
                throw BFGError.invalidFrame("车辆拒绝了配对请求")
            }
            confirmed = true
            break
        }
        guard confirmed else {
            throw BFGError.invalidFrame("配对确认超时；请唤醒车辆并在 60 秒内按键确认")
        }
        diag.log("车端已确认配对")

        // 6. 用新凭据重新建立会话 + AUTH 验证
        try transport.establishSession(password16: pwd16, authParam16: authParam)
        let verifyReply = try await transport.sendSession(authPlain, timeoutSeconds: 6)
        guard let verifyReply = verifyReply,
              NinebotFrame.isFrame(verifyReply, src: NinebotFrame.Port.bleBoard,
                                   dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.auth),
              verifyReply.count >= 7, verifyReply[6] == 1 else {
            throw BFGError.invalidFrame("车端已确认，但新凭据认证失败；请重新连接验证")
        }
        diag.log("新凭据认证成功")

        credentials.save(deviceKey: sn, serial: sn, password32: pwd32)
        diag.log("配对完成，密钥已存入钥匙串")
        return sn
    }

    /// 解析 PRE_COMM 应答：`5A A5 LEN 04 3E 5B status authParam[16] SN[14]`
    private func parsePreComm(_ plain: [UInt8]) throws -> (authParam: [UInt8], serial: [UInt8]) {
        guard NinebotFrame.isFrame(plain, src: NinebotFrame.Port.bleBoard, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.preComm) else {
            throw BFGError.invalidFrame("PRE_COMM 回复格式不符")
        }
        guard plain.count >= 37 else {
            throw BFGError.invalidFrame("PRE_COMM 回复过短（\(plain.count) 字节）")
        }
        // 原版：[7..23) = authParam16，[23..37) = SN14
        let authParam = Array(plain[7..<23])
        let serial = Array(plain[23..<37])
        return (authParam, serial)
    }

    /// 用已保存的密钥恢复会话（跳过配对，免按键重连）。
    ///
    /// 关键 1：`deviceName` 必须是车**原始蓝牙名**（密钥由它派生），不是 SN。
    ///         例如广播名「九号电动 4LDAG2629J0590」就整个传进来。
    /// 关键 2：authParam 必须来自车端 PRE_COMM 应答，不能用密码派生。
    public func resumeSession(deviceKey sn: String, deviceName: String) async throws {
        guard let pwd = credentials.load(deviceKey: sn), pwd.count == 32 else {
            throw BFGError.sessionNotEstablished
        }
        transport.configure(deviceName: deviceName)

        // 取车端 authParam
        guard let preCommPlain = try await transport.sendPreComm(NinebotFrame.preComm) else {
            throw BFGError.invalidFrame("PRE_COMM 无回复")
        }
        let (authParam, serialBytes) = try parsePreComm(preCommPlain)
        let serial = String(bytes: serialBytes, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if DeviceRecord.isFourteenCharSN(serial), serial != sn {
            diag.log("警告：车端 SN=\(serial) 与所选设备 \(sn) 不一致")
        }

        try transport.establishSession(password16: Array(pwd.prefix(16)), authParam16: authParam)
        transport.resetSessionCounter(2)

        // AUTH 验证
        let authPlain = NinebotFrame.authHeader + serialBytes
        guard let reply = try await transport.sendSession(authPlain, timeoutSeconds: 6),
              NinebotFrame.isFrame(reply, src: NinebotFrame.Port.bleBoard, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.auth),
              reply.count >= 7, reply[6] == 1 else {
            throw BFGError.authTimeout
        }
        diag.log("凭据存储恢复会话并认证成功，设备 = \(sn)")
    }

    // MARK: - 读取 / 写入

    /// 执行一个完整操作：读 profile/SOC/容量/版本，必要时写入。
    ///
    /// 前置条件：已经 pair 或 resumeSession 过。
    ///
    /// - Parameter saveBackup: 是否把这次读到的值存为「原车参数备份」。
    ///   只有用户主动「读取」时才为 true。内部探测（写入前、恢复前）必须为 false，
    ///   否则会用写后的值覆盖真正的原始备份。
    public func execute(operation: Operation, deviceKey sn: String, saveBackup: Bool = true) async throws -> Result {
        var result = Result()
        result.serial = sn

        guard let _ = credentials.load(deviceKey: sn) else {
            throw BFGError.sessionNotEstablished
        }

        // 基本只读采集
        result.profile = try await readRegister(dst: NinebotFrame.Port.bfg, index: 0x00, dataLen: 1)
        diag.log("Profile = 0x\(String(result.profile, radix: 16))，期望容量 = \(BfgProfileCatalog.expectedCore(result.profile))")

        result.soc = try await readRegister(dst: NinebotFrame.Port.bfg, index: 0x02, dataLen: 1)
        diag.log("SOC = \(result.soc)")

        result.capacity = try await readRegister(dst: NinebotFrame.Port.bfg, index: 0x1C, dataLen: 2)
        // 0x1C 是**满容量**（BAT_TOTAL_CAPACITY 语义），不是剩余容量。
        // 实测验证：0x44 / 0x1C = 81.0000%，与仪表 SOC 81% 完全吻合，
        // 说明 0x1C 是分母（满容量），0x44 是分子（剩余容量）。
        diag.log("满容量 0x1C = \(result.capacity)mAh")

        result.disConfigRaw = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0x92, dataLen: 1)
        result.nominalVoltage = result.disConfigRaw > 0 ? DisVoltageConfig.nominalVoltage(result.disConfigRaw) : -1
        diag.log("DIS 0x92 = 0x\(String(result.disConfigRaw, radix: 16))，电压 = \(result.nominalVoltage)")

        result.dashboardVersion = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0x1A, dataLen: 2)
        result.meterVersion = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0x3D, dataLen: 2)
        result.centreVersion = try await readRegisterOrNil(dst: NinebotFrame.Port.centre, index: 0x02, dataLen: 2)
        // 彩屏仪表版本（0xD1）与计量模块版本（0x3D）是不同的固件，写入白名单要分别核对。
        result.colorDisplayVersion = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0xD1, dataLen: 2)
        diag.log("版本：仪表=0x\(String(result.dashboardVersion, radix:16)) 彩屏=0x\(String(result.colorDisplayVersion, radix:16)) 计量=0x\(String(result.meterVersion, radix:16)) 中控=0x\(String(result.centreVersion, radix:16))")

        result.energyWh = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0x1E, dataLen: 2)
        result.remainingMah = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0x44, dataLen: 2)

        // 仪表侧电量与电压：这是**仪表实际显示的值**，与 BFG 计量板的 SOC 独立。
        // 对齐 Android：`READ_DIS_BATTERY = 5AA5013E0101B502`、
        // `READ_DIS_VRLA_VOLTAGE = 5AA5013E0101B102`，读失败不中断。
        result.disSoc = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0xB5, dataLen: 2)
        result.disVrlaVoltage = try await readRegisterOrNil(dst: NinebotFrame.Port.dashboard, index: 0xB1, dataLen: 2)
        let refVoltage = CapacityBasisMismatch.referenceVoltage(b1Raw: result.disVrlaVoltage)
        diag.log("仪表电量 0xB5 = \(result.disSoc)%"
            + (result.disSoc == result.soc ? "（与 BFG SOC 一致）" : "（BFG SOC = \(result.soc)%，两者不同）")
            + "；仪表电压 0xB1 = \(result.disVrlaVoltage)"
            + (refVoltage.map { "（≈\(String(format: "%.2f", $0))V）" } ?? ""))

        // 容量语义校验：0x44（剩余）与 0x1C（满容量）的比值应与 SOC 一致。
        if result.capacity > 0, result.remainingMah > 0 {
            let ratio = Double(result.remainingMah) / Double(result.capacity) * 100.0
            diag.log("剩余容量 0x44 = \(result.remainingMah)mAh，0x44/0x1C = \(String(format: "%.2f", ratio))%"
                + "（仪表 SOC = \(result.disSoc)%）")
            result.capacityRatioMatchesSoc = abs(ratio - Double(result.disSoc)) < 1.0
            if result.capacityRatioMatchesSoc {
                diag.log("比值与 SOC 一致 → 确认 0x1C 是满容量、0x44 是剩余容量")
            }
        }

        // 电压基准失配检测：能量 = 容量 × 参考电压。
        //
        // 若寄存器容量 × 参考电压 与「真实容量 × 电池标称电压」吻合，
        // 说明只是电压基准不同，不是 16 位溢出，也不是容量被压缩。
        // 实车：65500 × 50.81V = 3328.1Wh ≈ 80000 × 41.6V = 3328.0Wh。
        //
        // 真实容量由界面按用户输入回填后调用 `evaluateCapacityBasis(realCapacity:)`。
        if let ref = refVoltage, result.capacity > 0 {
            result.energyWhStored = Int((Double(result.capacity) * ref).rounded())
            result.referenceVoltage = ref
            diag.log("0x1C × 0xB1 = \(result.energyWhStored ?? 0)Wh（参考电压 \(String(format: "%.2f", ref))V）")
        }

        // 诊断读取：全部只读，失败只记日志，不参与任何写入判断。
        result.diagnostics = await runDiagnostics()

        // 常规容量不合理时做兼容性扫描
        if CapacityCompatibilityResolver.isPlausible(result.capacity) {
            result.scannedCapacity = result.capacity
        } else {
            result.scannedCapacity = try await scanCapacity()
        }

        // 决策通信模式
        //
        // `disSoc` 必须是**仪表电量 0xB5**，不是 BFG 的 SOC。
        // Android 原版传的是 `result.disBatteryRaw`（DIS 0xB5）。
        // 仪表电量读不到时退回 BFG SOC，否则会误判为 UNSUPPORTED。
        let decisionDisSoc = result.disSoc >= 0 ? result.disSoc : result.soc
        let decision = CommunicationModeResolver.resolve(
            profile: result.profile,
            bfgSoc: result.soc,
            bfgCapacity: result.capacity,
            disSoc: decisionDisSoc,
            disVoltage: result.nominalVoltage,
            dashboardVersion: result.dashboardVersion,
            bfgVersion: result.meterVersion,
            scannedCapacity: result.scannedCapacity
        )
        result.decision = decision
        diag.log("通信模式 = \(decision.mode.label)，可写 = \(decision.writeSupported)")

        // ---- 写前快照：只要这次读到真实原值，就先存下来 ----
        // 必须在任何写操作之前完成，这样即使写入中途失败/断连，
        // 原车参数也已经在本地，随时可以恢复。
        let snapshot = VehicleBackup(
            serial: sn,
            profile: result.profile,
            disConfigRaw: result.disConfigRaw,
            soc: result.soc,
            capacity: result.capacity,
            dashboardVersion: result.dashboardVersion,
            meterVersion: result.meterVersion,
            centreVersion: result.centreVersion,
            colorDisplayVersion: result.colorDisplayVersion
        )
        result.backup = snapshot
        if snapshot.isRestorable && saveBackup {
            backups.save(snapshot)
            diag.log("已保存原车参数备份：\(snapshot.summary)")
        } else if !snapshot.isRestorable {
            diag.log("原车参数不完整，未保存备份：\(snapshot.notRestorableReason ?? "未知原因")")
        }

        // 电压档位以仪表为准：仪表是用户实际看到的，且 0x92 编码已实证可用。
        // 计量模块的 Profile 电压码可能配错（实车出现过仪表 48V、计量 60V），
        // 这时必须提示「以仪表为准，计量模块需要改」，而不是把不一致当成正常状态。
        if snapshot.profileVoltage > 0, snapshot.disVoltage > 0,
           snapshot.profileVoltage != snapshot.disVoltage {
            diag.log("电压不一致：仪表=\(snapshot.disVoltage)V（以此为准），计量模块=\(snapshot.profileVoltage)V（需校正）")
        }

        // 写入前强制要求有可恢复的备份：没有备份就不允许写。
        //
        // 两种来源：
        // - 正常写入：用本次读到的快照（写前原值）
        // - 恢复流程（saveBackup=false）：当前值可能已被写坏，必须用**已存的原始备份**判断
        if operation != .readOnly {
            let usableBackup: VehicleBackup?
            if saveBackup {
                usableBackup = snapshot.isRestorable ? snapshot : nil
            } else {
                usableBackup = backups.load(serial: sn).flatMap { $0.isRestorable ? $0 : nil }
            }
            guard let usable = usableBackup else {
                let why = saveBackup
                    ? (snapshot.notRestorableReason ?? "未读到完整的原车参数")
                    : "本地没有可恢复的原车备份，请先完整读取一次"
                diag.log("拒绝写入：没有可恢复的备份（\(why)）")
                throw BFGError.writeBlocked("没有可恢复的原车参数备份，已拒绝写入。\n\(why)\n请先「读取电量参数」建立备份。")
            }
            diag.log("写入前备份就绪：\(usable.summary)")
        }

        // 写入（只读序列号、通信不可写、仪表固件不符都会 fail closed）
        switch operation {
        case .readOnly:
            break
        case .writeProfile(let targetByte):
            let target = Int(targetByte)
            try guardWritable(result: result, sn: sn)
            try await writeRegister(dst: NinebotFrame.Port.bfg, index: 0x00, value: targetByte)
            result.writeCommandSent = true
            diag.log("写入 Profile = 0x\(String(target, radix: 16)) 命令已发送")

            // 对齐 Android：写入后等 2.4 秒再回读，给车端保存时间。
            // 立刻回读几乎必然读到旧值，会造成「写入失败」的假象。
            try await Task.sleep(nanoseconds: 2_400_000_000)

            // 回读核验：最多 4 次，每次间隔 1 秒（与 Android MAX_PROFILE_VERIFY_ATTEMPTS 一致）。
            var reads = 0
            while true {
                reads += 1
                let actual = try await readRegister(dst: NinebotFrame.Port.bfg, index: 0x00, dataLen: 1)
                result.afterProfile = actual
                let match = PostWriteCheckPolicy.targetMatches(
                    actualProfile: actual, expectedProfile: target,
                    actualDisRaw: -1, expectedDisRaw: -1)
                // 余量寄存器 0x44 在**仪表**上，不是 BFG。写错端口会一直读不到。
                let remaining = try? await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x44, dataLen: 2)
                if let remaining = remaining { result.remainingMah = remaining }
                let pending = PostWriteCheckPolicy.capacityPending(soc: result.soc, remainingCapacityRaw: remaining ?? -1)
                diag.log("核验第 \(reads) 次：actual Profile=0x\(String(actual, radix: 16))，匹配=\(match)，容量待刷新=\(pending)")
                if match && !pending {
                    result.verified = true
                    result.verifyReads = reads
                    result.writeAckSeen = true
                    diag.log("写入核验通过（\(reads) 次读取）")
                    break
                }
                if !PostWriteCheckPolicy.shouldRetry(readsCompleted: reads, targetMatches: match, capacityPending: pending) {
                    result.verified = false
                    result.verifyReads = reads
                    diag.log("写入核验未通过：目标未生效")
                    throw BFGError.invalidFrame("写入后回读核验失败：车辆实际 Profile=0x\(String(actual, radix: 16))，期望 0x\(String(target, radix: 16))")
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        case .writeDisVoltage(let voltage):
            try guardWritable(result: result, sn: sn)
            guard DashboardWritePolicy.allows(dashboard: result.dashboardVersion,
                                              colorDisplay: result.colorDisplayVersion,
                                              centre: result.centreVersion,
                                              meter: result.meterVersion) else {
                result.writeBlockedReason = DashboardWritePolicy.blockedMessage
                throw BFGError.writeBlocked(DashboardWritePolicy.blockedMessage)
            }
            let targetRaw = try DisVoltageConfig.target(currentRaw: result.disConfigRaw, voltage: voltage)
            if DisVoltageConfig.requiresExtraWarning(currentRaw: result.disConfigRaw, targetRaw: targetRaw) {
                diag.log("注意：本次电压切换的配置值不在已验证范围内（当前=0x\(String(result.disConfigRaw, radix: 16)) 目标=0x\(String(targetRaw, radix: 16))）")
            }
            try await writeRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, value: UInt8(targetRaw))
            result.writeCommandSent = true
            diag.log("写入 DIS 0x92 = 0x\(String(targetRaw, radix: 16)) 命令已发送")

            // 对齐 Android：仪表写入后等 2.2 秒再回读。
            try await Task.sleep(nanoseconds: 2_200_000_000)

            var reads = 0
            while true {
                reads += 1
                let actual = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, dataLen: 1)
                result.disConfigRaw = actual
                result.nominalVoltage = DisVoltageConfig.nominalVoltage(actual)
                let match = PostWriteCheckPolicy.targetMatches(
                    actualProfile: -1, expectedProfile: -1,
                    actualDisRaw: actual, expectedDisRaw: targetRaw)
                diag.log("核验第 \(reads) 次：actual DIS=0x\(String(actual, radix: 16))，匹配=\(match)")
                if match {
                    result.verified = true
                    result.verifyReads = reads
                    result.writeAckSeen = true
                    diag.log("写入核验通过（\(reads) 次读取）")
                    break
                }
                if !PostWriteCheckPolicy.shouldRetry(readsCompleted: reads, targetMatches: match, capacityPending: false) {
                    result.verified = false
                    result.verifyReads = reads
                    diag.log("写入核验未通过：目标未生效")
                    throw BFGError.invalidFrame("写入后回读核验失败：车辆实际 DIS=0x\(String(actual, radix: 16))，期望 0x\(String(targetRaw, radix: 16))")
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        return result
    }

    /// 诊断读取：核实「仪表是否用 2 字节存容量/电压档」这类假设。
    ///
    /// 全部**只读**，任何一项失败都只记日志，绝不影响主流程和写入判断。
    ///
    /// 背景：第三方网页版工具（`xiaoxun007/ninebotcal`）把 `DIS 0x92` 读成 2 字节，
    /// 并额外读 `0xB1`（电压）和 `0xB5`（仪表 SOC）。这些寄存器官方文档里没有
    /// 直接对应项，所以必须实测确认，不能凭猜测改写入逻辑。
    private func runDiagnostics() async -> [String: Int] {
        var out: [String: Int] = [:]

        // 0x92 按 2 字节读：若高字节非零，说明这个配置项实际是 16 位。
        if let wide = try? await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, dataLen: 2, timeoutSeconds: 2.5) {
            out["DIS:0x92x2"] = wide
            let low = wide & 0xFF
            let high = (wide >> 8) & 0xFF
            diag.log("诊断 DIS 0x92（2字节）= 0x\(String(format: "%04X", wide))"
                + "（低=0x\(String(format: "%02X", low)) 高=0x\(String(format: "%02X", high))）"
                + (high == 0 ? "，高字节为 0，按 1 字节处理即可" : "，高字节非零，可能是 16 位配置项"))
        } else {
            diag.log("诊断 DIS 0x92（2字节）读取失败，忽略")
        }

        // 0xB1 / 0xB5 已提升为主流程正式读取（仪表电量与电压），这里只保留 0x92 的双字节验证。
        return out
    }

    // MARK: - 容量语义

    /// 由「满容量 0x1C」和「剩余容量 0x44」验证两者关系。
    ///
    /// 实测确认（2026-12-13，48V/80Ah 铁锂 13 串车）：
    /// ```
    /// 0x44 = 53055 mAh，0x1C = 65500 mAh
    /// 53055 / 65500 = 81.00%  == 仪表 SOC 81%
    /// ```
    /// 比值与 SOC 完全吻合 → **`0x1C` 是满容量（分母），`0x44` 是剩余容量（分子）**。
    ///
    /// 早前误判 0x1C 为剩余容量，并据此「反推满容量 80.9Ah」，那个结论是错的。
    /// 真实情况是：0x1C=65500 已经贴近 16 位上限 65535，
    /// 而电池真实满容量 80000mAh 装不进 16 位寄存器，
    /// 所以固件按 65500/80000 = 0.81875 的系数压缩存储。
    public static func capacityRatio(remainingMah: Int, fullMah: Int) -> Double? {
        guard remainingMah >= 0, fullMah > 0 else { return nil }
        return Double(remainingMah) / Double(fullMah) * 100.0
    }

    // MARK: - 备份 / 恢复

    /// 读取指定车的原车参数备份。
    public func loadBackup(serial: String) -> VehicleBackup? {
        backups.load(serial: serial)
    }

    /// 把所有已备份的车列出来。
    public func backedUpSerials() -> [String] {
        backups.allSerials()
    }

    /// 用备份把车恢复成写入前的状态。
    ///
    /// 流程：
    /// 1. 校验备份可恢复（Profile / DIS 都能识别）
    /// 2. 先读一次车端当前值，和备份对比，给出「要不要恢复」的判断
    /// 3. 按需写回 Profile 与 DIS 0x92
    /// 4. 每写一项都回读核验
    ///
    /// 恢复只写**原始字节**，不做任何推断 —— 备份里是什么就写回什么。
    @discardableResult
    public func restore(from backup: VehicleBackup) async throws -> Result {
        guard backup.isRestorable else {
            throw BFGError.invalidArgument("这份备份无法用于恢复：\(backup.notRestorableReason ?? "未知原因")")
        }
        let sn = backup.serial
        diag.log("开始恢复原车参数：\(backup.summary)")

        // 先读当前状态，避免盲目写入（不覆盖原车备份）
        var result = try await execute(operation: .readOnly, deviceKey: sn, saveBackup: false)
        diag.log("当前：Profile=0x\(String(result.profile, radix: 16)) DIS=0x\(String(result.disConfigRaw, radix: 16))")

        let profileDiff = result.profile != backup.profile
        let disDiff = result.disConfigRaw != backup.disConfigRaw
        if !profileDiff && !disDiff {
            diag.log("当前参数与备份一致，无需恢复")
            result.verified = true
            return result
        }

        // 恢复 Profile
        if profileDiff {
            try guardWritable(result: result, sn: sn)
            diag.log("恢复 Profile：0x\(String(result.profile, radix: 16)) → 0x\(String(backup.profile, radix: 16))")
            // saveBackup: false —— 绝不能把恢复后的值覆盖原车备份
            result = try await execute(operation: .writeProfile(UInt8(backup.profile)), deviceKey: sn, saveBackup: false)
            if !result.verified {
                throw BFGError.invalidFrame("Profile 恢复后回读核验未通过")
            }
        }

        // 恢复 DIS 配置
        if disDiff {
            try guardWritable(result: result, sn: sn)
            diag.log("恢复 DIS 0x92：0x\(String(result.disConfigRaw, radix: 16)) → 0x\(String(backup.disConfigRaw, radix: 16))")
            result = try await writeDisRaw(UInt8(backup.disConfigRaw), sn: sn)
            if !result.verified {
                throw BFGError.invalidFrame("仪表配置恢复后回读核验未通过")
            }
        }

        diag.log("原车参数已恢复：\(backup.summary)")
        return result
    }

    /// 把 DIS 0x92 写回指定的**原始字节**（恢复用，不做电压换算）。
    ///
    /// 与 `writeDisVoltage` 的区别：那个是按电压档位换算，这个是完全按原值写回，
    /// 保留高半字节，避免把车写成和原厂不一致的配置。
    @discardableResult
    public func writeDisRaw(_ raw: UInt8, sn: String) async throws -> Result {
        var result = try await execute(operation: .readOnly, deviceKey: sn, saveBackup: false)
        let targetRaw = Int(raw)
        guard DisVoltageConfig.nominalVoltage(targetRaw) > 0 else {
            throw BFGError.invalidArgument("目标值 0x\(String(targetRaw, radix: 16)) 无法识别电压档，拒绝写入")
        }
        try guardWritable(result: result, sn: sn)
        guard DashboardWritePolicy.allows(dashboard: result.dashboardVersion,
                                          colorDisplay: result.colorDisplayVersion,
                                          centre: result.centreVersion,
                                          meter: result.meterVersion) else {
            result.writeBlockedReason = DashboardWritePolicy.blockedMessage
            throw BFGError.writeBlocked(DashboardWritePolicy.blockedMessage)
        }

        try await writeRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, value: raw)
        result.writeCommandSent = true
        diag.log("写入 DIS 0x92 = 0x\(String(targetRaw, radix: 16))（按原值恢复）")
        try await Task.sleep(nanoseconds: 2_200_000_000)

        var reads = 0
        while true {
            reads += 1
            let actual = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, dataLen: 1)
            result.disConfigRaw = actual
            result.nominalVoltage = DisVoltageConfig.nominalVoltage(actual)
            let match = (actual == targetRaw)
            diag.log("恢复核验第 \(reads) 次：actual DIS=0x\(String(actual, radix: 16))，匹配=\(match)")
            if match {
                result.verified = true
                result.verifyReads = reads
                result.writeAckSeen = true
                break
            }
            if !PostWriteCheckPolicy.shouldRetry(readsCompleted: reads, targetMatches: match, capacityPending: false) {
                result.verified = false
                result.verifyReads = reads
                throw BFGError.invalidFrame("恢复后回读核验失败：实际 0x\(String(actual, radix: 16))，期望 0x\(String(targetRaw, radix: 16))")
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return result
    }

    // MARK: - 私有辅助

    private func guardWritable(result: Result, sn: String) throws {
        guard result.decision?.writeSupported == true else {
            throw BFGError.unsupportedCommunication
        }
        if WriteAccessPolicy.isReadOnlySerial(sn) {
            throw BFGError.writeBlocked("N 开头序列号只读，禁止写入")
        }
    }

    /// 读一个非关键寄存器：失败时记 -1 并继续，不中断整个读取流程。
    ///
    /// 车型不同，仪表/中控不一定都挂在这些地址上；读不到不应导致「读取失败」。
    private func readRegisterOrNil(dst: UInt8, index: UInt8, dataLen: Int) async throws -> Int {
        do {
            return try await readRegister(dst: dst, index: index, dataLen: dataLen)
        } catch {
            diag.log("读 0x\(String(index, radix: 16))（模块 0x\(String(dst, radix: 16))）失败，跳过：\(error)")
            return -1
        }
    }

    /// 读一个寄存器。
    ///
    /// 对齐 Android：车端可能先推送无关帧（旧回执、其他模块的主动上报），
    /// 遇到不匹配的帧要**忽略并继续等**，而不是直接失败。
    /// 只有整体超时才算无回复。
    ///
    /// - Parameter timeoutSeconds: 整体超时。诊断读取会传更短的值，
    ///   避免车端不支持的寄存器把读取流程拖长。
    private func readRegister(dst: UInt8, index: UInt8, dataLen: Int,
                              timeoutSeconds: TimeInterval = 6) async throws -> Int {
        let plain = NinebotFrame.readRequest(src: NinebotFrame.Port.phone, dst: dst, index: index, dataLen: dataLen)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var attempt = 0

        while Date() < deadline {
            let remaining = max(0.5, deadline.timeIntervalSinceNow)
            let reply = try await transport.sendSession(plain, timeoutSeconds: remaining)
            attempt += 1

            guard let reply = reply else {
                // 超时：再试一次（车端偶尔漏回一帧）
                if attempt < 2 { continue }
                throw BFGError.invalidFrame("读 0x\(String(index, radix: 16)) 无回复（已尝试 \(attempt) 次）")
            }
            guard NinebotFrame.isReadAckFrom(reply, src: dst, index: index, dataLen: dataLen) else {
                diag.log("读 0x\(String(index, radix: 16)) 收到不匹配的帧，忽略继续等：\(NinebotFrame.hex(reply))")
                continue
            }
            return NinebotFrame.readAckPayload(reply) ?? -1
        }
        throw BFGError.invalidFrame("读 0x\(String(index, radix: 16)) 超时")
    }

    private func writeRegister(dst: UInt8, index: UInt8, value: UInt8) async throws {
        let plain: [UInt8]
        if dst == NinebotFrame.Port.bfg {
            plain = NinebotFrame.writeProfile(value)
        } else {
            plain = NinebotFrame.writeDisConfig(value)
        }
        guard let reply = try await transport.sendSession(plain) else {
            throw BFGError.invalidFrame("写入 0x\(String(index, radix: 16)) 无回复")
        }
        // ACK 丢失不应导致重写；由上层用读验证兜底。
        if NinebotFrame.isFrame(reply, src: dst, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.writeAck) {
            diag.log("写 ACK 已收到")
        } else {
            diag.log("写 ACK 未按时到达，将靠读验证")
        }
    }

    private func scanCapacity() async throws -> Int {
        var readings: [[Int]] = []
        for reg in CapacityCompatibilityResolver.registers {
            var reads: [Int] = []
            for _ in 0..<CapacityCompatibilityResolver.repeats {
                let v = (try? await readRegister(dst: NinebotFrame.Port.bfg, index: reg, dataLen: 2)) ?? -1
                reads.append(v)
            }
            readings.append(reads)
        }
        let resolved = CapacityCompatibilityResolver.resolve(expectedCapacity: -1, readings: readings)
        diag.log("容量扫描：\(resolved.reason)")
        return resolved.selectedCapacity
    }

    private static func randomBytes(_ n: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: n)
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, n, &buf)
        precondition(status == errSecSuccess)
        #else
        for i in 0..<n { buf[i] = UInt8.random(in: 0...255) }
        #endif
        return buf
    }
}
