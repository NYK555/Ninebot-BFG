import Foundation

/// 写入准入策略（移植自 `WriteAccessPolicy.java`）。
public enum WriteAccessPolicy {
    /// N 开头的序列号只读，禁止写入。
    public static func isReadOnlySerial(_ serial: String?) -> Bool {
        guard let serial = serial else { return false }
        return serial.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("N")
    }

    /// 计量模块版本是否需要兼容性警告。2.8.6 / 4.2.9 是已明确验证的版本。
    public static func needsMeterCompatibilityWarning(_ rawVersion: Int) -> Bool {
        return rawVersion != 0x0286 && rawVersion != 0x0429
    }
}
