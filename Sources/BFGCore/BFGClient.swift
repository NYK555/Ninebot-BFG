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
        public var energyWh: Int = -1
        public var remainingMah: Int = -1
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
    }

    private let transport: BFGTransport
    private let credentials: PairingCredentialStore
    private let diag: DiagnosticRecorder

    public init(transport: BFGTransport, credentials: PairingCredentialStore, diag: DiagnosticRecorder? = nil) {
        self.transport = transport
        self.credentials = credentials
        self.diag = diag ?? DiagnosticRecorder()
    }

    // MARK: - 配对

    /// 完整配对流程：PRE_COMM → AUTH → SET_PWD。
    ///
    /// 现场生成 32 字节密钥，经 SET_PWD 写给车端，车端按键确认。
    /// 密钥存入 credentials（iOS 用 Keychain，跨启动有效）。
    /// 返回车辆 SN（14 位）。
    @discardableResult
    public func pair(deviceName: String) async throws -> String {
        transport.configure(deviceName: deviceName)
        diag.log("开始配对，蓝牙名 = \(deviceName)")

        // 1. PRE_COMM：用 initialKey 加解密，从应答里取出车辆 SN
        let preCommPlain = try await transport.sendPreComm(NinebotFrame.preComm)
        guard let preCommPlain = preCommPlain else {
            throw BFGError.invalidFrame("PRE_COMM 无回复")
        }
        let sn = try extractSerial(fromPreComm: preCommPlain)
        guard DeviceRecord.isFourteenCharSN(sn) else {
            throw BFGError.invalidFrame("PRE_COMM 未返回合法 14 位 SN（得到 \(sn)）")
        }
        diag.log("PRE_COMM 收到 SN = \(sn)")

        // 2. AUTH：14 字节 SN，明文直传
        let authPlain = NinebotFrame.authHeader + Array(sn.utf8.prefix(14))
        let authReply = try await transport.sendHandshake(authPlain)
        guard let authReply = authReply,
              NinebotFrame.isFrame(authReply, src: NinebotFrame.Port.bleBoard, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.auth),
              authReply.count >= 7, authReply[6] == 0x01 else {
            throw BFGError.authTimeout
        }
        diag.log("AUTH 成功")

        // 3. SET_PWD：现场生成 32 字节密钥，明文直传（帧本身有 Enc2 保护之外的物理近场确认）
        let pwd = Self.randomBytes(32)
        let setPwdPlain = NinebotFrame.setPwdHeader + pwd
        let setPwdReply = try await transport.sendHandshake(setPwdPlain)
        guard let setPwdReply = setPwdReply,
              NinebotFrame.isFrame(setPwdReply, src: NinebotFrame.Port.bleBoard, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.setPwd),
              setPwdReply.count >= 7, setPwdReply[6] == 0x01 else {
            throw BFGError.invalidFrame("SET_PWD 无回复或被拒绝")
        }
        diag.log("SET_PWD 成功")

        // 告诉传输层用新密钥建立会话（之后的读写走 sessionKey）
        try transport.establishSession(password16: Array(pwd.prefix(16)), authParam16: Array(pwd.suffix(16)))
        diag.log("会话已建立，密钥已存入凭据存储")

        // 存入凭据存储（iOS 用 Keychain，跨启动有效；Android 版仅内存，冷启动失效）
        credentials.save(deviceKey: sn, serial: sn, password32: pwd)
        return sn
    }

    /// 用已保存的密钥恢复会话（跳过配对，免按键重连）。
    public func resumeSession(deviceKey sn: String) async throws {
        guard let pwd = credentials.load(deviceKey: sn), pwd.count == 32 else {
            throw BFGError.sessionNotEstablished
        }
        transport.configure(deviceName: sn)
        try transport.establishSession(password16: Array(pwd.prefix(16)), authParam16: Array(pwd.suffix(16)))
        diag.log("凭据存储恢复会话，设备 = \(sn)")
    }

    // MARK: - 读取 / 写入

    /// 执行一个完整操作：读 profile/SOC/容量/版本，必要时写入。
    ///
    /// 前置条件：已经 pair 或 resumeSession 过。
    public func execute(operation: Operation, deviceKey sn: String) async throws -> Result {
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
        diag.log("容量 0x1C = \(result.capacity)")

        result.disConfigRaw = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, dataLen: 1)
        result.nominalVoltage = DisVoltageConfig.nominalVoltage(result.disConfigRaw)
        diag.log("DIS 0x92 = 0x\(String(result.disConfigRaw, radix: 16))，电压 = \(result.nominalVoltage)")

        result.dashboardVersion = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x1A, dataLen: 2)
        result.meterVersion = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x3D, dataLen: 2)
        result.centreVersion = try await readRegister(dst: NinebotFrame.Port.centre, index: 0x02, dataLen: 2)
        diag.log("版本：仪表=0x\(String(result.dashboardVersion, radix:16)) 计量=0x\(String(result.meterVersion, radix:16)) 中控=0x\(String(result.centreVersion, radix:16))")

        result.energyWh = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x1E, dataLen: 2)
        result.remainingMah = try await readRegister(dst: NinebotFrame.Port.dashboard, index: 0x44, dataLen: 2)

        // 常规容量不合理时做兼容性扫描
        if CapacityCompatibilityResolver.isPlausible(result.capacity) {
            result.scannedCapacity = result.capacity
        } else {
            result.scannedCapacity = try await scanCapacity()
        }

        // 决策通信模式
        let decision = CommunicationModeResolver.resolve(
            profile: result.profile,
            bfgSoc: result.soc,
            bfgCapacity: result.capacity,
            disSoc: result.soc,
            disVoltage: result.nominalVoltage,
            dashboardVersion: result.dashboardVersion,
            bfgVersion: result.meterVersion,
            scannedCapacity: result.scannedCapacity
        )
        result.decision = decision
        diag.log("通信模式 = \(decision.mode.label)，可写 = \(decision.writeSupported)")

        // 写入（只读序列号、通信不可写、仪表固件不符都会 fail closed）
        switch operation {
        case .readOnly:
            break
        case .writeProfile(let targetByte):
            let target = Int(targetByte)
            try guardWritable(result: result, sn: sn)
            try await writeRegister(dst: NinebotFrame.Port.bfg, index: 0x00, value: targetByte)
            result.writeCommandSent = true
            diag.log("写入 Profile = 0x\(String(target, radix: 16)) 命令已发送，开始回读核验")
            // 写入后回读核验：最多 3 次，profile 匹配即通过。
            var reads = 0
            while true {
                reads += 1
                let actual = try await readRegister(dst: NinebotFrame.Port.bfg, index: 0x00, dataLen: 1)
                result.afterProfile = actual
                let match = PostWriteCheckPolicy.targetMatches(
                    actualProfile: actual, expectedProfile: target,
                    actualDisRaw: -1, expectedDisRaw: -1)
                // 余量寄存器 0x44 写入后需重新读取：SOC>0 但余量 0 说明车端容量还没刷新。
                let remaining = try? await readRegister(dst: NinebotFrame.Port.bfg, index: 0x44, dataLen: 2)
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
                try await Task.sleep(nanoseconds: 800_000_000) // 等 0.8s 再读
            }
        case .writeDisVoltage(let voltage):
            try guardWritable(result: result, sn: sn)
            guard DashboardWritePolicy.allows(dashboard: result.dashboardVersion,
                                              colorDisplay: result.meterVersion,
                                              centre: result.centreVersion,
                                              meter: result.meterVersion) else {
                result.writeBlockedReason = DashboardWritePolicy.blockedMessage
                throw BFGError.writeBlocked(DashboardWritePolicy.blockedMessage)
            }
            let targetRaw = try DisVoltageConfig.target(currentRaw: result.disConfigRaw, voltage: voltage)
            try await writeRegister(dst: NinebotFrame.Port.dashboard, index: 0x92, value: UInt8(targetRaw))
            result.writeCommandSent = true
            diag.log("写入 DIS 0x92 = 0x\(String(targetRaw, radix: 16)) 命令已发送，开始回读核验")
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
                try await Task.sleep(nanoseconds: 800_000_000)
            }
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

    private func readRegister(dst: UInt8, index: UInt8, dataLen: Int) async throws -> Int {
        let plain = NinebotFrame.readRequest(src: NinebotFrame.Port.phone, dst: dst, index: index, dataLen: dataLen)
        guard let reply = try await transport.sendSession(plain) else {
            throw BFGError.invalidFrame("读 0x\(String(index, radix: 16)) 无回复")
        }
        guard NinebotFrame.isReadAckFrom(reply, src: dst, index: index, dataLen: dataLen) else {
            throw BFGError.invalidFrame("读 0x\(String(index, radix: 16)) 回执格式不符")
        }
        return NinebotFrame.readAckPayload(reply) ?? -1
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

    /// 从 PRE_COMM 应答中提取 14 位 SN。
    /// 应答格式：`5A A5 LEN 04 3E 5B status SN[14] ...`
    private func extractSerial(fromPreComm plain: [UInt8]) throws -> String {
        guard NinebotFrame.isFrame(plain, src: NinebotFrame.Port.bleBoard, dst: NinebotFrame.Port.phone, cmd: NinebotFrame.Cmd.preComm) else {
            throw BFGError.invalidFrame("PRE_COMM 回复格式不符")
        }
        guard plain.count >= 21 else {
            throw BFGError.invalidFrame("PRE_COMM 回复过短，无 SN")
        }
        let snBytes = Array(plain[7..<21])
        let sn = String(bytes: snBytes, encoding: .ascii) ?? ""
        return sn.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func randomBytes(_ n: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: n)
        let status = SecRandomCopyBytes(kSecRandomDefault, n, &buf)
        precondition(status == errSecSuccess)
        return buf
    }
}
