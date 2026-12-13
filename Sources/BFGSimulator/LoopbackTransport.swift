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

    public init(simulator: BFGVehicleSimulator) {
        self.simulator = simulator
    }

    public func configure(deviceName: String) {
        enc = Encryption2(bluetoothName: deviceName)
        sessionReady = false
        sendCounter = 1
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

    public func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        // 加密发出
        let encrypted = try enc.encryptPreComm(plain)
        // 真机会走 BLE；这里直接把加密帧交给模拟器（模拟器不校验 Enc2，收明文）
        // 为了让模拟器看到明文 PRE_COMM，这里解密回明文
        let plainForSim = try enc.decryptPreComm(encrypted)
        guard let replyPlain = try simulator.handle(plainForSim) else { return nil }
        // 模拟器应答明文，用 initialKey 加密后再解密，模拟真实链路
        let replyEnc = try enc.encryptPreComm(replyPlain)
        return try enc.decryptPreComm(replyEnc)
    }

    public func sendHandshake(_ plain: [UInt8]) async throws -> [UInt8]? {
        // AUTH / SET_PWD 明文直传
        guard let replyPlain = try simulator.handle(plain) else { return nil }
        return replyPlain
    }

    public func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        // 加密发出（counter 写帧尾）
        let encrypted = try enc.encryptSn(plain, counter: nextCounter())
        // 真机会走 BLE；这里模拟器收明文，先解密
        let decoded = try enc.decryptSn(encrypted)
        guard decoded.macOk else { throw BFGError.invalidFrame("环回 MAC 校验失败") }
        guard let replyPlain = try simulator.handle(decoded.plain) else { return nil }
        // 模拟器应答明文，用 sessionKey 加密再解密，模拟真实链路
        let replyEnc = try enc.encryptSn(replyPlain, counter: nextCounter())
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
