import Foundation

/// Ninebot Encryption2 协议实现（移植自 Android `Encryption2.java`）。
///
/// 密码/会话密钥仅驻留内存。这个类不打印它们。
public final class Encryption2 {
    /// 硬编码握手常量（DATA_BASIC）。
    public static let dataBasic: [UInt8] = Hex.decode("97CFB802844143DE56002B3B34780A5D")

    public struct Decoded {
        public let plain: [UInt8]
        public let counter: Int
        public let macOk: Bool
    }

    private let initialKey: [UInt8]
    private let nameKeyMaterial: [UInt8]
    private var sessionKey: [UInt8]?
    private var authParam: [UInt8]?

    public init(bluetoothName: String) {
        // 关键：Android 版用 getBytes(US_ASCII)，非 ASCII 字符会被替换成 '?'(0x3F)。
        // 用 UTF-8 会产生多字节序列，导致派生密钥完全不同 → PRE_COMM 解密失败。
        let name = Encryption2.asciiBytes(bluetoothName)
        self.initialKey = Encryption2.deriveKey(name, Encryption2.dataBasic)
        let material: [UInt8]
        if name.count <= 16 {
            material = Encryption2.pad16(name)
        } else {
            material = Encryption2.pad16(Array(name[(name.count - 16)...]))
        }
        self.nameKeyMaterial = material
    }

    /// 等价于 Java `String.getBytes(US_ASCII)`：非 ASCII 字符替换为 '?'。
    public static func asciiBytes(_ s: String) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(s.utf8.count)
        for scalar in s.unicodeScalars {
            if scalar.value < 0x80 {
                out.append(UInt8(scalar.value))
            } else {
                out.append(0x3F) // '?'
            }
        }
        return out
    }

    /// 从两段字节派生 16 字节密钥：pad16(a) ‖ pad16(b) 的 SHA-1 取前 16 字节。
    public static func deriveKey(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        let p1 = Encryption2.pad16(a)
        let p2 = Encryption2.pad16(b)
        let digest = SHA1.digest(p1 + p2)
        return Array(digest.prefix(16))
    }

    /// 用 16 字节密码 + 16 字节 authParam 建立会话密钥。
    public func establishSession(password16: [UInt8], authParam16: [UInt8]) throws {
        guard password16.count == 16 else { throw BFGError.invalidArgument("password must be 16 bytes") }
        guard authParam16.count == 16 else { throw BFGError.invalidArgument("authParam must be 16 bytes") }
        self.authParam = authParam16
        self.sessionKey = Encryption2.deriveKey(password16, authParam16)
    }

    /// 用蓝牙名派生的密钥材料建立会话（配对前使用）。
    public func establishNameSession(authParam16: [UInt8]) throws {
        try establishSession(password16: nameKeyMaterial, authParam16: authParam16)
    }

    /// PRE_COMM 加密（用 initialKey + DATA_BASIC 作 keystream，带 16-bit 反码和校验）。
    public func encryptPreComm(_ plain: [UInt8]) throws -> [UInt8] {
        guard plain.count >= 7, plain[0] == 0x5A, plain[1] == 0xA5 else {
            throw BFGError.invalidArgument("invalid plain frame")
        }
        let body = Array(plain[3...])
        let ks = AES128.encryptBlock(Encryption2.dataBasic, key: initialKey)
        let encBody = body.enumerated().map { $0.element ^ ks[$0.offset & 15] }

        var sum = 0
        for x in body { sum = (sum + Int(x)) & 0xFFFF }
        let checksum = (~sum) & 0xFFFF

        var out = [UInt8]()
        out.append(contentsOf: plain.prefix(3))
        out.append(contentsOf: encBody)
        out.append(0x00)
        out.append(0x00)
        out.append(UInt8(checksum & 0xFF))
        out.append(UInt8((checksum >> 8) & 0xFF))
        out.append(0x00)
        out.append(0x00)
        return out
    }

    /// PRE_COMM 解密。
    public func decryptPreComm(_ encrypted: [UInt8]) throws -> [UInt8] {
        guard encrypted.count >= 9 else { throw BFGError.invalidArgument("short Enc2 frame") }
        let body = Array(encrypted[3..<(encrypted.count - 6)])
        let ks = AES128.encryptBlock(Encryption2.dataBasic, key: initialKey)
        var plain = Array(encrypted.prefix(3))
        for (i, b) in body.enumerated() {
            plain.append(b ^ ks[i & 15])
        }
        return plain
    }

    /// 会话加密（CTR 模式 + 4 字节 CMAC 风格 tag）。
    public func encryptSn(_ plain: [UInt8], counter: Int) throws -> [UInt8] {
        try ensureSession()
        guard counter > 0, counter <= 0xFFFF else { throw BFGError.invalidArgument("counter out of range") }
        let body = Array(plain[3...])
        let cipherBody = cryptCtr(body, counter: counter)
        let tag = try encryptedTag(plain, counter: counter)

        var out = [UInt8]()
        out.append(contentsOf: plain.prefix(3))
        out.append(contentsOf: cipherBody)
        out.append(contentsOf: tag)
        out.append(UInt8((counter >> 8) & 0xFF))
        out.append(UInt8(counter & 0xFF))
        return out
    }

    /// 会话解密（同时校验 tag）。
    public func decryptSn(_ encrypted: [UInt8]) throws -> Decoded {
        try ensureSession()
        guard encrypted.count >= 9 else { throw BFGError.invalidArgument("short Enc2 frame") }
        let counter = (Int(encrypted[encrypted.count - 2]) << 8) | Int(encrypted[encrypted.count - 1])
        let cipherBody = Array(encrypted[3..<(encrypted.count - 6)])
        let plainBody = cryptCtr(cipherBody, counter: counter)
        var plain = Array(encrypted.prefix(3))
        plain.append(contentsOf: plainBody)
        let expected = try encryptedTag(plain, counter: counter)
        let got = Array(encrypted[(encrypted.count - 6)..<(encrypted.count - 2)])
        return Decoded(plain: plain, counter: counter, macOk: constantTimeEquals(expected, got))
    }

    private func cryptCtr(_ input: [UInt8], counter: Int) -> [UInt8] {
        let nonce = self.nonce(counter)
        var out = [UInt8]()
        out.reserveCapacity(input.count)
        var blockIndex = 1
        var offset = 0
        while offset < input.count {
            var a = [UInt8](repeating: 0, count: 16)
            a[0] = 0x01
            for i in 0..<13 { a[i+1] = nonce[i] }
            a[15] = UInt8(blockIndex & 0xFF)
            let ks = AES128.encryptBlock(a, key: sessionKey!)
            let n = min(16, input.count - offset)
            for i in 0..<n {
                out.append(input[offset + i] ^ ks[i])
            }
            offset += 16
            blockIndex += 1
        }
        return out
    }

    private func encryptedTag(_ plain: [UInt8], counter: Int) throws -> [UInt8] {
        let body = Array(plain[3...])
        let nonce = self.nonce(counter)

        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = 0x59
        for i in 0..<13 { b0[i+1] = nonce[i] }
        b0[15] = UInt8(body.count & 0xFF)
        var x = AES128.encryptBlock(b0, key: sessionKey!)

        var aad = [UInt8](repeating: 0, count: 16)
        let headerLen = min(3, plain.count)
        for i in 0..<headerLen { aad[i] = plain[i] }
        x = AES128.encryptBlock(Encryption2.xor16(x, aad), key: sessionKey!)

        var offset = 0
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            let n = min(16, body.count - offset)
            for i in 0..<n { block[i] = body[offset + i] }
            x = AES128.encryptBlock(Encryption2.xor16(x, block), key: sessionKey!)
            offset += 16
        }
        var tag = Array(x.prefix(4))

        var a0 = [UInt8](repeating: 0, count: 16)
        a0[0] = 0x01
        for i in 0..<13 { a0[i+1] = nonce[i] }
        let s0 = AES128.encryptBlock(a0, key: sessionKey!)
        for i in 0..<4 { tag[i] ^= s0[i] }
        return tag
    }

    private func nonce(_ counter: Int) -> [UInt8] {
        var n = [UInt8](repeating: 0, count: 13)
        n[2] = UInt8((counter >> 8) & 0xFF)
        n[3] = UInt8(counter & 0xFF)
        for i in 0..<8 { n[i+4] = authParam![i] }
        return n
    }

    private static func xor16(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { out[i] = a[i] ^ b[i] }
        return out
    }

    private static func pad16(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(16, input.count) { out[i] = input[i] }
        return out
    }

    private func ensureSession() throws {
        guard sessionKey != nil, authParam != nil else {
            throw BFGError.sessionNotEstablished
        }
    }
}

/// 常量时间字节比较，避免时序侧信道。
public func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var result: UInt8 = 0
    for i in 0..<a.count { result |= a[i] ^ b[i] }
    return result == 0
}
