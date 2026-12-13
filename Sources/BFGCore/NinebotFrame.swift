import Foundation

/// Ninebot 帧格式：`5A A5 LEN SRC DST CMD INDEX? DATA...`
/// LEN 仅指数据段长度（INDEX + DATA，或纯 DATA，按帧类型而定）。
public enum NinebotFrame {
    /// 端口地址。
    public enum Port {
        public static let phone: UInt8 = 0x3E   // 手机/客户端
        public static let bleBoard: UInt8 = 0x04 // BLE 板
        public static let bfg: UInt8 = 0x10      // BFG 计量模块
        public static let dashboard: UInt8 = 0x01 // 仪表 DIS
        public static let centre: UInt8 = 0x09   // 中控
    }

    /// 命令字。
    public enum Cmd {
        public static let read: UInt8 = 0x01             // 读（需回执）
        public static let writeWithReply: UInt8 = 0x02   // 写需回执
        public static let writeAck: UInt8 = 0x05         // 写回执
        public static let preComm: UInt8 = 0x5B          // PRE_COMM
        public static let setPwd: UInt8 = 0x5C           // SET_PWD
        public static let auth: UInt8 = 0x5D             // AUTH
    }

    // ---- 关键固定帧（全部有测试断言） ----

    /// `5A A5 00 3E 04 5B 00`
    public static let preComm: [UInt8] = Hex.decode("5AA5003E045B00")
    /// 读 Profile：`5A A5 01 3E 10 01 00 01`
    public static let readProfile: [UInt8] = Hex.decode("5AA5013E10010001")
    /// 读 SOC：`5A A5 01 3E 10 01 02 01`
    public static let readSoc: [UInt8] = Hex.decode("5AA5013E10010201")
    /// 读容量：`5A A5 01 3E 10 01 1C 02`
    public static let readCapacity: [UInt8] = Hex.decode("5AA5013E10011C02")
    /// 读仪表配置 0x92：`5A A5 01 3E 01 01 92 02`
    public static let readDisConfig: [UInt8] = Hex.decode("5AA5013E01019202")
    /// AUTH 帧（14B SN）：`5A A5 0E 3E 04 5D 00` + SN
    public static let authHeader: [UInt8] = Hex.decode("5AA50E3E045D00")
    /// SET_PWD 帧（32B 密钥）：`5A A5 20 3E 04 5C 00` + key
    public static let setPwdHeader: [UInt8] = Hex.decode("5AA5203E045C00")

    /// 构造读寄存器帧（SRC → DST，CMD 0x01，INDEX，长度 1 或 2 字节）。
    ///
    /// 原版固定为：`5A A5 01 SRC DST 01 INDEX DATALEN`
    /// LEN 恒为 1（INDEX 之后只有 1 个 DATALEN 字节）。
    public static func readRequest(src: UInt8, dst: UInt8, index: UInt8, dataLen: Int) -> [UInt8] {
        return [0x5A, 0xA5, 0x01, src, dst, Cmd.read, index, UInt8(dataLen)]
    }

    /// 构造写 Profile 帧（phone → BFG，CMD 0x02，INDEX 0x00，1 字节 profile）。
    public static func writeProfile(_ profile: UInt8) -> [UInt8] {
        return [0x5A, 0xA5, 0x01, Port.phone, Port.bfg, Cmd.writeWithReply, 0x00, profile]
    }

    /// 构造 DIS 0x92 写入帧（phone → DIS，CMD 0x02，INDEX 0x92，1 字节 targetRaw）。
    public static func writeDisConfig(_ targetRaw: UInt8) -> [UInt8] {
        return [0x5A, 0xA5, 0x02, Port.phone, Port.dashboard, Cmd.writeWithReply,
                0x92, targetRaw, 0x00]
    }

    /// 判断明文帧是否符合 `5A A5 ... SRC DST CMD`。
    public static func isFrame(_ p: [UInt8], src: UInt8, dst: UInt8, cmd: UInt8) -> Bool {
        return p.count >= 7 && p[0] == 0x5A && p[1] == 0xA5
            && p[3] == src && p[4] == dst && p[5] == cmd
    }

    /// 判断是否是来自 src 的指定 INDEX 读回执（CMD 0x04）。
    ///
    /// 布局：`5A A5 LEN SRC DST 04 INDEX DATA...`，数据从 `[7]` 开始，无单独 dataLen 字节。
    public static func isReadAckFrom(_ p: [UInt8], src: UInt8, index: UInt8, dataLen: Int) -> Bool {
        guard isFrame(p, src: src, dst: Port.phone, cmd: 0x04) else { return false }
        guard p.count >= 7 + dataLen else { return false }
        return p[6] == index
    }

    /// 解析读回执数据段，从 `[7]` 开始。**小端序**（对齐原版 `readLe16`）。
    public static func readAckPayload(_ p: [UInt8]) -> Int? {
        guard p.count >= 8 else { return nil }
        let lo = Int(p[7])
        if p.count >= 9 {
            let hi = Int(p[8])
            return lo | (hi << 8)
        }
        return lo
    }

    /// 十六进制字符串（日志用）。
    public static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}
