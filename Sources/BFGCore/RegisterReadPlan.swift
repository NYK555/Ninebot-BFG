import Foundation

/// BFG 计量模块 / 仪表盘的有界诊断读（移植自 `RegisterReadPlan.java`）。
public enum RegisterReadPlan {
    public static let dashboard: UInt8 = 0x01
    public static let meter: UInt8 = 0x10
    public static let first: UInt8 = 0x00
    public static let last: UInt8 = 0xFF

    public static func supports(_ module: UInt8) -> Bool {
        return module == dashboard || module == meter
    }

    public static func length(module: UInt8, index: UInt8) -> Int {
        guard supports(module), index >= first, index <= last else {
            fatalError("Unsupported register scan target")
        }
        return module == meter && (index == 0x00 || index == 0x02) ? 1 : 2
    }

    public static func request(module: UInt8, index: UInt8) -> [UInt8] {
        let len = length(module: module, index: index)
        return NinebotFrame.readRequest(src: NinebotFrame.Port.phone, dst: module,
                                        index: index, dataLen: len)
    }
}
