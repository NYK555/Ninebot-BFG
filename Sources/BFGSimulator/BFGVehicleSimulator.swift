import Foundation
import BFGCore

/// 车辆端蓝牙模拟器。
///
/// 实现完整协议状态机：PRE_COMM → AUTH → SET_PWD → 寄存器读写。
/// 用于在没有真车时验证客户端逻辑。
///
/// 接收方从帧尾取 counter 来解密，不维护对方的发送 counter；
/// 发送方维护自己的 counter，从 1 开始逐帧自增。
public final class BFGVehicleSimulator {
    // MARK: - 车辆侧状态
    private var enc: Encryption2
    private var sessionEstablished = false
    private var sendCounter = 1
    public let name: String

    /// 车端每次连接随机生成的 16 字节 authParam（会话派生因子）。
    private var authParam16: [UInt8] = [UInt8](repeating: 0, count: 16)
    /// 车端已保存的 32 字节 BLE 密码（配对成功后写入）。
    public var storedPassword32: [UInt8] = [UInt8](repeating: 0, count: 32)
    public var hasStoredPassword = false
    /// SET_PWD 已收到、正在等用户按键确认。
    private var pairingConfirmPending = false

    // MARK: - 车辆寄存器
    public var profile: UInt8
    public var soc: UInt8
    public var capacity: UInt16
    public var disConfigRaw: UInt8
    public var disEnergyWh: UInt16
    public var disRemainingMah: UInt16
    public var disDashboardVersion: UInt16
    public var disColorDisplayVersion: UInt16
    public var disCentreVersion: UInt16
    public var disMeterVersion: UInt16
    /// 诊断寄存器（只读，用于验证 2 字节假设）。
    public var disBatteryVoltage: UInt16
    public var disSoc: UInt16
    public var serial: String

    public private(set) var log: [String] = []

    public init(name: String = "NB1234567890AB", serial: String? = nil) {
        self.name = name
        self.serial = serial ?? name
        self.enc = Encryption2(bluetoothName: name)

        // 默认值：profile 0x12 → 60V / 10500mAh，内部自洽
        self.profile = 0x12
        self.soc = 85
        self.capacity = UInt16(BfgProfileCatalog.expectedCore(0x12))
        self.disConfigRaw = 0x52  // 60V
        self.disEnergyWh = 720
        // 剩余容量必须与 SOC 自洽：0x44/0x1C 应等于 SOC（85%）
        self.disRemainingMah = UInt16(Double(self.capacity) * 0.85)
        self.disDashboardVersion = UInt16(DashboardWritePolicy.dashboardVersion)
        self.disColorDisplayVersion = UInt16(DashboardWritePolicy.colorDisplayVersion)
        self.disCentreVersion = UInt16(DashboardWritePolicy.centreVersion)
        self.disMeterVersion = UInt16(DashboardWritePolicy.meterVersion)
        // 诊断值：0x52 是 60V 档，电池电压按 60V 标称给 0.1V 单位
        self.disBatteryVoltage = 600
        self.disSoc = 85
    }

    /// 客户端传输层把解密后的明文交给这里，这里处理后返回明文应答。
    /// 加解密由各自的传输层负责，模拟器只处理明文协议帧。
    public func handle(_ plain: [UInt8]) throws -> [UInt8]? {
        if NinebotFrame.isFrame(plain, src: NinebotFrame.Port.phone, dst: NinebotFrame.Port.bleBoard, cmd: NinebotFrame.Cmd.preComm) {
            return try handlePreComm()
        }
        if NinebotFrame.isFrame(plain, src: NinebotFrame.Port.phone, dst: NinebotFrame.Port.bleBoard, cmd: NinebotFrame.Cmd.auth) {
            return try handleAuth(plain)
        }
        if NinebotFrame.isFrame(plain, src: NinebotFrame.Port.phone, dst: NinebotFrame.Port.bleBoard, cmd: NinebotFrame.Cmd.setPwd) {
            return try handleSetPwd(plain)
        }
        return try handleSessionFrame(plain)
    }

    // MARK: - 握手阶段

    private func handlePreComm() throws -> [UInt8] {
        log.append("车辆：收到 PRE_COMM")
        // 每次连接生成新的 authParam（模拟真实车端）
        authParam16 = Self.randomBytes(16)
        var response = [UInt8]()
        response.append(contentsOf: [0x5A, 0xA5])
        // LEN = status(1) + authParam(16) + SN(14) + trailing(2)
        response.append(0x21)
        response.append(NinebotFrame.Port.bleBoard)
        response.append(NinebotFrame.Port.phone)
        response.append(NinebotFrame.Cmd.preComm)
        response.append(hasStoredPassword ? 0x01 : 0x00)  // status：已有密码?
        response.append(contentsOf: authParam16)
        response.append(contentsOf: Array(serial.utf8.prefix(14)))
        response.append(0x00)
        response.append(0x00)
        return response
    }

    private func handleAuth(_ plain: [UInt8]) throws -> [UInt8] {
        guard plain.count >= 21 else { throw BFGError.invalidFrame("AUTH 帧过短") }
        let snBytes = Array(plain[7..<21])
        let sn = String(bytes: snBytes, encoding: .ascii) ?? ""
        guard sn == serial else {
            log.append("车辆：AUTH SN 不匹配 \(sn) ≠ \(serial)")
            return [0x5A, 0xA5, 0x01, NinebotFrame.Port.bleBoard, NinebotFrame.Port.phone, NinebotFrame.Cmd.auth, 0x00]
        }
        log.append("车辆：AUTH 成功")
        sessionEstablished = true
        return [0x5A, 0xA5, 0x01, NinebotFrame.Port.bleBoard, NinebotFrame.Port.phone, NinebotFrame.Cmd.auth, 0x01]
    }

    private func handleSetPwd(_ plain: [UInt8]) throws -> [UInt8] {
        guard plain.count >= 39 else { throw BFGError.invalidFrame("SET_PWD 帧过短") }
        let pwd32 = Array(plain[7..<39])
        storedPassword32 = pwd32
        hasStoredPassword = true
        try enc.establishSession(password16: Array(pwd32.prefix(16)), authParam16: authParam16)
        log.append("车辆：SET_PWD 已接受，会话已建立")

        // 对齐真实车端：第一次推送 status=0（等你按键），按键后才推 status=1。
        if !pairingConfirmPending {
            pairingConfirmPending = true
            log.append("车辆：请在车辆上按键确认")
            return [0x5A, 0xA5, 0x01, NinebotFrame.Port.bleBoard, NinebotFrame.Port.phone, NinebotFrame.Cmd.setPwd, 0x00]
        }
        pairingConfirmPending = false
        log.append("车辆：按键确认完成")
        return [0x5A, 0xA5, 0x01, NinebotFrame.Port.bleBoard, NinebotFrame.Port.phone, NinebotFrame.Cmd.setPwd, 0x01]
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

    // MARK: - 会话内读写

    private func handleSessionFrame(_ plain: [UInt8]) throws -> [UInt8]? {
        guard sessionEstablished else {
            log.append("车辆：会话未建立，丢弃帧")
            return nil
        }
        guard plain.count >= 7, plain[3] == NinebotFrame.Port.phone else { return nil }
        let dst = plain[4]
        let cmd = plain[5]

        switch cmd {
        case NinebotFrame.Cmd.read:
            return try handleRead(dst: dst, plain: plain)
        case NinebotFrame.Cmd.writeWithReply:
            return try handleWrite(dst: dst, plain: plain)
        default:
            return nil
        }
    }

    private func handleRead(dst: UInt8, plain: [UInt8]) throws -> [UInt8]? {
        guard plain.count >= 8 else { return nil }
        let index = plain[6]
        let dataLen = Int(plain[7])

        var payload: UInt16
        switch (dst, index) {
        case (NinebotFrame.Port.bfg, 0x00): payload = UInt16(profile)
        case (NinebotFrame.Port.bfg, 0x02): payload = UInt16(soc)
        case (NinebotFrame.Port.bfg, 0x1C): payload = capacity
        case (NinebotFrame.Port.dashboard, 0x92): payload = UInt16(disConfigRaw)
        case (NinebotFrame.Port.dashboard, 0x1E): payload = disEnergyWh
        case (NinebotFrame.Port.dashboard, 0x44): payload = disRemainingMah
        case (NinebotFrame.Port.dashboard, 0x1A): payload = disDashboardVersion
        case (NinebotFrame.Port.dashboard, 0xD1): payload = disColorDisplayVersion
        case (NinebotFrame.Port.dashboard, 0x3D): payload = disMeterVersion
        case (NinebotFrame.Port.dashboard, 0xB1): payload = disBatteryVoltage
        case (NinebotFrame.Port.dashboard, 0xB5): payload = disSoc
        case (NinebotFrame.Port.centre, 0x02): payload = disCentreVersion
        default:
            log.append("车辆：不支持的读 dst=0x\(String(dst, radix: 16)) idx=0x\(String(index, radix: 16))")
            return nil
        }

        var response = [UInt8]()
        response.append(contentsOf: [0x5A, 0xA5])
        // LEN = INDEX(1) + DATA(dataLen)
        response.append(UInt8(1 + dataLen))
        response.append(dst)
        response.append(NinebotFrame.Port.phone)
        response.append(0x04)  // 读回执
        response.append(index)
        // 数据从 INDEX 之后直接开始，小端序
        if dataLen == 1 {
            response.append(UInt8(payload & 0xFF))
        } else {
            response.append(UInt8(payload & 0xFF))       // 低字节在前
            response.append(UInt8((payload >> 8) & 0xFF)) // 高字节在后
        }
        log.append("车辆：读 \(dst == NinebotFrame.Port.bfg ? "BFG" : "DIS") 0x\(String(index, radix: 16)) = 0x\(String(payload, radix: 16))")
        return response  // 应答由车辆传输层用 sessionKey 加密
    }

    private func handleWrite(dst: UInt8, plain: [UInt8]) throws -> [UInt8]? {
        guard plain.count >= 8 else { return nil }
        let index = plain[6]
        let value = plain[7]

        switch (dst, index) {
        case (NinebotFrame.Port.bfg, 0x00):
            profile = value
            log.append("车辆：写入 Profile = 0x\(String(value, radix: 16))")
        case (NinebotFrame.Port.dashboard, 0x92):
            disConfigRaw = value
            log.append("车辆：写入 DIS 0x92 = 0x\(String(value, radix: 16))")
        default:
            log.append("车辆：拒绝写入 dst=0x\(String(dst, radix: 16)) idx=0x\(String(index, radix: 16))")
            return nil
        }

        return [0x5A, 0xA5, 0x01, dst, NinebotFrame.Port.phone, NinebotFrame.Cmd.writeAck, 0x01]
    }
}
