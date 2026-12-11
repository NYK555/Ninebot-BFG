import Foundation

/// 把认证超时和普通蓝牙失败区分开（移植自 `AuthRepairOffer.java`）。
public enum AuthRepairOffer {
    /// 错误信息是否是 AUTH 超时。
    public static func isAuthTimeout(_ error: String) -> Bool {
        return error.contains("AUTH无回复")
    }

    /// 是否具备精确的车辆身份（合法 MAC + 14 位 SN）。
    public static func hasExactVehicleIdentity(mac: String?, serial: String?) -> Bool {
        guard let mac = mac, isValidMac(mac) else { return false }
        guard let serial = serial else { return false }
        return DeviceRecord.isFourteenCharSN(serial)
    }

    private static func isValidMac(_ s: String) -> Bool {
        // 形如 XX:XX:XX:XX:XX:XX
        let parts = s.split(separator: ":")
        guard parts.count == 6 else { return false }
        for p in parts {
            guard p.count == 2, p.allSatisfy({ $0.isHexDigit }) else { return false }
        }
        return true
    }
}
