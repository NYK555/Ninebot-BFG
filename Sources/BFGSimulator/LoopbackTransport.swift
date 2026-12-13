import Foundation
import BFGCore

/// 环回传输：把客户端明文帧经 Enc2 加解密后对接 `BFGVehicleSimulator`。
///
/// 客户端 → 模拟器：客户端传输层用 initialKey/sessionKey 加密；
/// 模拟器 → 客户端：客户端传输层用对应密钥解密。
/// 加解密真正跑起来，counter 写在帧尾，由解密方从帧尾取。
public final class LoopbackTransport: BFGTransport {
    public let simulator: BFGVehicleSimulator

    private var enc: Encryption2?
    private var sessionReady = false
    private var sendCounter = 1
    private var discardIncoming = false

    /// 上一次 fire-and-forget 发出的明文帧，供 `awaitNotify` 取模拟器应答。
    private var lastFireAndForget: [UInt8]?

    public init(simulator: BFGVehicleSimulator) {
        self.simulator = simulator
    }

    public func configure(deviceName: String) {
        enc = Encryption2(bluetoothName: deviceName)
        sessionReady = false
        sendCounter = 1
        lastFireAndForget = nil
    }

    public func establishSession(password16: [UInt8], authParam16: [UInt8]) throws {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        try enc.establishSession(password16: password16, authParam16: authParam16)
        sessionReady = true
    }

    public func establishNameSession(authParam16: [UInt8]) throws {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        try enc.establishNameSession(authParam16: authParam16)
        sessionReady = true
    }

    public func resetSessionCounter(_ value: Int) {
        sendCounter = max(1, min(value, 0xFFFF))
    }

    public func setDiscardIncoming(_ discard: Bool) {
        discardIncoming = discard
    }

    public func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptPreComm(plain)
        let plainForSim = try enc.decryptPreComm(encrypted)
        guard let replyPlain = try simulator.handle(plainForSim) else { return nil }
        let replyEnc = try enc.encryptPreComm(replyPlain)
        return try enc.decryptPreComm(replyEnc)
    }

    public func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptSn(plain, counter: nextCounter())
        let decoded = try enc.decryptSn(encrypted)
        guard decoded.macOk else { throw BFGError.invalidFrame("环回 MAC 校验失败") }
        guard let replyPlain = try simulator.handle(decoded.plain) else { return nil }
        return try encryptReply(replyPlain, enc: enc)
    }

    public func sendSessionFireAndForget(_ plain: [UInt8]) throws {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptSn(plain, counter: nextCounter())
        let decoded = try enc.decryptSn(encrypted)
        guard decoded.macOk else { throw BFGError.invalidFrame("环回 MAC 校验失败") }
        lastFireAndForget = decoded.plain
    }

    public func awaitNotify(timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        guard let pending = lastFireAndForget else { return nil }
        guard !discardIncoming else { return nil }
        // 保留 pending：真实车端在按键确认前会多次推送 status=0，
        // 每次 awaitNotify 都算一次「车端再次推送」。
        guard let replyPlain = try simulator.handle(pending) else { return nil }
        // 配对应答为 status=1 后清理
        if replyPlain.count >= 7, replyPlain[5] == NinebotFrame.Cmd.setPwd, replyPlain[6] == 1 {
            lastFireAndForget = nil
        }
        return try encryptReply(replyPlain, enc: enc)
    }

    private func encryptReply(_ plain: [UInt8], enc: Encryption2) throws -> [UInt8] {
        let replyEnc = try enc.encryptSn(plain, counter: nextCounter())
        let replyDecoded = try enc.decryptSn(replyEnc)
        guard replyDecoded.macOk else { throw BFGError.invalidFrame("环回应答 MAC 校验失败") }
        return replyDecoded.plain
    }

    private func nextCounter() -> Int {
        let c = sendCounter
        sendCounter = (sendCounter % 0xFFFF) + 1
        return c
    }
}
