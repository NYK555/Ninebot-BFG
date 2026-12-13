import Foundation
import BFGCore

/// 把原车参数备份落盘到沙箱 Documents，跨启动有效。
///
/// 存成 `backups.json`，内容是「SN → 备份」的字典。
/// 用 JSON 而不是 Keychain：备份里不含密钥，且需要人可读、可导出。
final class BackupStore: VehicleBackupStore {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.bfgtools.backup")
    private var cache: [String: VehicleBackup] = [:]

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = docs.appendingPathComponent("backups.json")
        loadFromDisk()
    }

    // MARK: - VehicleBackupStore

    func save(_ backup: VehicleBackup) {
        queue.sync {
            cache[normalize(backup.serial)] = backup
            flush()
        }
    }

    func load(serial: String) -> VehicleBackup? {
        queue.sync { cache[normalize(serial)] }
    }

    func delete(serial: String) {
        queue.sync {
            cache.removeValue(forKey: normalize(serial))
            flush()
        }
    }

    func allSerials() -> [String] {
        queue.sync { cache.values.map { $0.serial }.sorted() }
    }

    /// 全部备份（供界面列出、导出）。
    func allBackups() -> [VehicleBackup] {
        queue.sync { cache.values.sorted { $0.savedAt > $1.savedAt } }
    }

    // MARK: - 落盘

    private func normalize(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let dict = try? Self.decoder.decode([String: VehicleBackup].self, from: data) {
            cache = dict
        }
    }

    private func flush() {
        do {
            let data = try Self.encoder.encode(cache)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.shared.error("备份落盘失败：\(error.localizedDescription)")
        }
    }
}
