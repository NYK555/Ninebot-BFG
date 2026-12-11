import Foundation

/// 设备记录（移植自 `DeviceRecord.java`）。
/// iOS 上以 SN 为设备身份主键（CoreBluetooth 不暴露 MAC）。
public struct DeviceRecord {
    public let id: Int64
    public let mac: String
    public let sn: String
    public let name: String
    public let effectiveSn: String
    public let deviceType: String
    public let source: String
    public private(set) var password16: [UInt8]

    public init(id: Int64, mac: String?, sn: String?, name: String?, deviceType: String?,
                password16: [UInt8], source: String?) {
        self.id = id
        self.mac = (mac ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        self.sn = (sn ?? "").trimmingCharacters(in: .whitespaces)
        self.name = (name ?? "").trimmingCharacters(in: .whitespaces)
        self.deviceType = (deviceType ?? "").trimmingCharacters(in: .whitespaces)
        self.password16 = password16
        self.source = source ?? "unknown"
        self.effectiveSn = DeviceRecord.computeEffectiveSn(self.sn, self.name)
    }

    public var passwordCopy: [UInt8] { password16 }

    public mutating func wipe() {
        for i in 0..<password16.count { password16[i] = 0 }
    }

    public var displayName: String {
        deviceType.isEmpty ? "测试车辆" : "测试车辆 · 车型 " + deviceType
    }

    private static func computeEffectiveSn(_ sn: String, _ name: String) -> String {
        if !sn.trimmingCharacters(in: .whitespaces).isEmpty { return sn.trimmingCharacters(in: .whitespaces) }
        let candidate = name.trimmingCharacters(in: .whitespaces)
        return isFourteenCharSN(candidate) ? candidate : ""
    }

    /// 判断是否为 14 位字母数字 SN。
    public static func isFourteenCharSN(_ s: String) -> Bool {
        guard s.count == 14 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber }
    }
}
