import Foundation

/// BFG 客户端传输抽象。
///
/// 职责：按协议阶段收发帧，内部负责加解密。客户端只看到明文协议帧。
///
/// 三种阶段的加密方式不同，因此拆成三个方法，而不是一个泛型 send：
/// - `sendPreComm`：用 initialKey 加解密（握手前）
/// - `sendHandshake`：AUTH / SET_PWD 明文直传（握手期）
/// - `sendSession`：用 sessionKey 加解密，counter 写在帧尾（会话期）
///
/// 真机由 `BleTransport`（CoreBluetooth）实现；测试由 `LoopbackTransport`
/// 直连 `BFGVehicleSimulator` 实现。
public protocol BFGTransport: AnyObject {
    /// 配置传输层使用的蓝牙名（决定 initialKey）。配对开始前调用一次。
    func configure(deviceName: String)

    /// 用 16 字节密码 + 16 字节 authParam 建立会话密钥。配对成功后调用一次。
    func establishSession(password16: [UInt8], authParam16: [UInt8]) throws

    /// 用蓝牙名派生的密钥材料建立会话（配对流程 SET_PWD 阶段使用）。
    func establishNameSession(authParam16: [UInt8]) throws

    /// 发送 PRE_COMM，返回车辆应答明文（已用 initialKey 解密）。
    func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]?

    /// 发送 AUTH 或 SET_PWD 明文帧，返回车辆应答明文。
    func sendHandshake(_ plain: [UInt8]) async throws -> [UInt8]?

    /// 发送会话明文帧，返回车辆应答明文（已用 sessionKey 解密、校验 MAC）。
    /// 调用前必须已通过 `establishSession` 建立会话。
    func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]?
}

public extension BFGTransport {
    /// 默认 5 秒超时。
    func sendSession(_ plain: [UInt8]) async throws -> [UInt8]? {
        try await sendSession(plain, timeoutSeconds: 5)
    }
}
