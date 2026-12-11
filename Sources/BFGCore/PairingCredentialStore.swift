import Foundation

/// 配对凭据存储协议（iOS 版用 Keychain 实现，见 ios/BFGCalibration）。
/// Android 版只存进程内存，冷启动失效；iOS 版跨启动有效。
public protocol PairingCredentialStore {
    /// 读取指定设备身份的 32 字节密码。不存在返回 nil。
    func load(deviceKey: String) -> [UInt8]?

    /// 保存 32 字节密码。设备键必须是合法 14 位 SN。
    @discardableResult
    func save(deviceKey: String, serial: String, password32: [UInt8]) -> Bool

    /// 删除指定设备的凭据。
    func delete(deviceKey: String)
}

/// 内存版凭据存储（用于测试和模拟器）。进程结束即失效。
public final class InMemoryCredentialStore: PairingCredentialStore {
    private var storage: [String: (serial: String, password: [UInt8])] = [:]
    private let lock = NSLock()

    public init() {}

    public func load(deviceKey: String) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        guard let e = storage[normalize(deviceKey)] else { return nil }
        return e.password
    }

    @discardableResult
    public func save(deviceKey: String, serial: String, password32: [UInt8]) -> Bool {
        guard !deviceKey.isEmpty else { return false }
        guard DeviceRecord.isFourteenCharSN(serial) else { return false }
        guard password32.count == 32 else { return false }
        lock.lock()
        defer { lock.unlock() }
        storage[normalize(deviceKey)] = (serial, password32)
        return true
    }

    public func delete(deviceKey: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: normalize(deviceKey))
    }

    private func normalize(_ key: String) -> String {
        key.replacingOccurrences(of: ":", with: "").uppercased()
    }
}
