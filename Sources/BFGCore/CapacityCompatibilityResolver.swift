import Foundation

/// 从多次只读 BFG 探测中选出一个可信的满容量值（移植自 `CapacityCompatibilityResolver.java`）。
public enum CapacityCompatibilityResolver {
    public static let registers: [UInt8] = [0x0E, 0x0F, 0x1A, 0x1C, 0x1E]
    public static let repeats = 3

    public struct Result {
        public let stableValues: [Int]
        public let selectedCapacity: Int
        public let selectedRegister: UInt8
        public let reason: String

        public func valueForRegister(_ register: UInt8) -> Int {
            for (i, r) in registers.enumerated() where r == register {
                return stableValues[i]
            }
            return -1
        }
    }

    public static func resolve(expectedCapacity: Int, readings: [[Int]]) -> Result {
        var stable = [Int](repeating: -1, count: registers.count)
        for i in 0..<stable.count where i < readings.count {
            stable[i] = stableValue(readings[i])
        }

        let cap0e = stable[0]
        let cap0f = stable[1]
        let cap1a = stable[2]
        let cap1c = stable[3]
        let cap1e = stable[4]

        // 0Ah 车型异常案例：0x0E 和 0x0F 从两个独立读都返回同一个 26000mAh。
        if isPlausible(cap0e) && cap0e == cap0f {
            return selected(stable, cap0e, registers[0], "0x0E与0x0F稳定一致")
        }

        // 与当前 Profile 表匹配的稳定候选可以优先。
        if isPlausible(expectedCapacity) {
            if cap0e == expectedCapacity { return selected(stable, cap0e, registers[0], "0x0E与Profile容量一致") }
            if cap0f == expectedCapacity { return selected(stable, cap0f, registers[1], "0x0F与Profile容量一致") }
            if cap1c == expectedCapacity { return selected(stable, cap1c, registers[3], "0x1C与Profile容量一致") }
        }

        // 跨寄存器一致比任何单个合理数字都强。
        if isPlausible(cap1c) && (cap1c == cap0e || cap1c == cap0f) {
            return selected(stable, cap1c, registers[3], "常规容量与兼容候选一致")
        }
        if isPlausible(cap1a) && cap1a == cap1e {
            return selected(stable, cap1a, registers[2], "0x1A与0x1E稳定一致")
        }

        // 0x0E/0x0F 是已确认的 fallback 位置。
        if isPlausible(cap0e) { return selected(stable, cap0e, registers[0], "0x0E连续读取稳定") }
        if isPlausible(cap0f) { return selected(stable, cap0f, registers[1], "0x0F连续读取稳定") }
        if isPlausible(cap1c) { return selected(stable, cap1c, registers[3], "0x1C连续读取稳定") }

        return Result(stableValues: stable, selectedCapacity: -1, selectedRegister: 0, reason: "未找到稳定且合理的容量值")
    }

    private static func selected(_ stable: [Int], _ cap: Int, _ reg: UInt8, _ reason: String) -> Result {
        Result(stableValues: stable, selectedCapacity: cap, selectedRegister: reg, reason: reason)
    }

    private static func stableValue(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return -1 }
        for v in values where v >= 0 {
            let matches = values.filter { $0 == v }.count
            if matches >= 2 { return v }
        }
        return -1
    }

    public static func isPlausible(_ value: Int) -> Bool {
        value >= 5000 && value <= 100000
    }
}
