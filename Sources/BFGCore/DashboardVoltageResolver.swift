import Foundation

/// 从 DIS 0x1E（能量 Wh）和 0x44（剩余容量 mAh）解析仪表标称电压。
/// 商值只用于识别。这个类从不写仪表寄存器。
public enum DashboardVoltageResolver {
    public struct Reading {
        public let nominalVoltage: Int
        public let calculatedVoltage: Double

        public var isKnown: Bool { nominalVoltage > 0 }
    }

    private static let supportedVoltages = [48, 60, 72]
    private static let maxDistanceVolts = 4.5

    public static func resolve(energyWh: Int, remainingCapacityMah: Int) -> Reading {
        guard energyWh > 0, remainingCapacityMah >= 500 else {
            return Reading(nominalVoltage: -1, calculatedVoltage: Double.nan)
        }
        let calculated = Double(energyWh) * 1000.0 / Double(remainingCapacityMah)
        guard calculated.isFinite, calculated >= 35.0, calculated <= 85.0 else {
            return Reading(nominalVoltage: -1, calculatedVoltage: calculated)
        }
        var nearest = -1
        var distance = Double.greatestFiniteMagnitude
        for candidate in supportedVoltages {
            let d = abs(calculated - Double(candidate))
            if d < distance {
                nearest = candidate
                distance = d
            }
        }
        return Reading(nominalVoltage: distance <= maxDistanceVolts ? nearest : -1, calculatedVoltage: calculated)
    }
}
