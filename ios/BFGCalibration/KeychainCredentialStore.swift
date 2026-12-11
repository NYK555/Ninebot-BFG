import Foundation
import Security
import BFGCore

/// 用系统钥匙串实现凭据存储。
///
/// Android 版只存进程内存，冷启动失效；iOS 版跨启动有效。
/// 密钥以设备 SN 为主键，存放在 `WhenUnlockedThisDeviceOnly` 保护级别。
public final class KeychainCredentialStore: PairingCredentialStore {
    private let service: String

    public init(service: String = "com.bfgtools.calibration.ios.pairing") {
        self.service = service
    }

    public func load(deviceKey: String) -> [UInt8]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalize(deviceKey),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return [UInt8](data)
    }

    @discardableResult
    public func save(deviceKey: String, serial: String, password32: [UInt8]) -> Bool {
        guard !deviceKey.isEmpty else { return false }
        guard DeviceRecord.isFourteenCharSN(serial) else { return false }
        guard password32.count == 32 else { return false }

        let key = normalize(deviceKey)
        // 先删旧的（覆盖语义）
        delete(deviceKey: deviceKey)

        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: Data(password32),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    public func delete(deviceKey: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalize(deviceKey),
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func normalize(_ key: String) -> String {
        key.replacingOccurrences(of: ":", with: "").uppercased()
    }
}
