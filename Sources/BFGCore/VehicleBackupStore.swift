import Foundation

/// 原车参数备份的存储协议。
///
/// iOS 实现见 `ios/NinebotBFG/BackupStore.swift`（JSON 落盘到沙箱 Documents）。
/// 测试用 `InMemoryBackupStore`。
public protocol VehicleBackupStore {
    /// 保存备份（覆盖同一台车的旧备份）。
    func save(_ backup: VehicleBackup)

    /// 读取指定车的备份。
    func load(serial: String) -> VehicleBackup?

    /// 删除指定车的备份。
    func delete(serial: String)

    /// 所有已备份的车。
    func allSerials() -> [String]
}

/// 内存版备份存储（测试与模拟器用）。
public final class InMemoryBackupStore: VehicleBackupStore {
    private var storage: [String: VehicleBackup] = [:]
    private let lock = NSLock()

    public init() {}

    public func save(_ backup: VehicleBackup) {
        lock.lock()
        defer { lock.unlock() }
        storage[normalize(backup.serial)] = backup
    }

    public func load(serial: String) -> VehicleBackup? {
        lock.lock()
        defer { lock.unlock() }
        return storage[normalize(serial)]
    }

    public func delete(serial: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: normalize(serial))
    }

    public func allSerials() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage.values.map { $0.serial }.sorted()
    }

    private func normalize(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
