import Foundation

/// BFG 客户端传输抽象。
///
/// 职责：按协议阶段收发帧，内部负责加解密。客户端只看到明文协议帧。
///
/// 三种阶段的加密方式不同，因此拆成不同方法，而不是一个泛型 send：
/// - `sendPreComm`：用 initialKey 加解密（握手前）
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

    /// 把发送计数器设为指定值（对齐原版：PRE_COMM 之后从 2 开始）。
    func resetSessionCounter(_ value: Int)

    /// 发送 PRE_COMM，返回车辆应答明文（已用 initialKey 解密）。
    func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]?

    /// 发送会话明文帧，返回车辆应答明文（已用 sessionKey 解密、校验 MAC）。
    func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]?

    /// 只加密并发出会话帧，**不等待应答**。
    ///
    /// 配对时的 3 次 AUTH 探测用这个：原版发完就排下一个，不等回复。
    func sendSessionFireAndForget(_ plain: [UInt8]) throws

    /// 被动等待车端下一帧推送，不发送任何数据。
    ///
    /// SET_PWD 之后用这个等用户按键确认：原版在此阶段**不再发任何帧**，
    /// 重发会打乱车端状态机。
    func awaitNotify(timeoutSeconds: Double) async throws -> [UInt8]?

    /// 进入「丢弃收到的帧」模式。
    ///
    /// 配对探测阶段开着：原版 `WAIT_PAIR_AUTH_RETRIES` 状态下收到通知直接丢弃，
    /// 否则迟到的探测回包会被当成 SET_PWD 的确认（或导致 MAC 校验失败）。
    func setDiscardIncoming(_ discard: Bool)
}

public extension BFGTransport {
    /// 默认 5 秒超时。
    func sendSession(_ plain: [UInt8]) async throws -> [UInt8]? {
        try await sendSession(plain, timeoutSeconds: 5)
    }

    /// 默认实现：不做任何事（测试用传输层可不实现）。
    func resetSessionCounter(_ value: Int) {}
    func setDiscardIncoming(_ discard: Bool) {}
}
