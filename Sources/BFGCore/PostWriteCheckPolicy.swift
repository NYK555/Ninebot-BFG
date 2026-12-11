import Foundation

/// 判断延后的车辆更新是否需要再读一次，从不再写一次（移植自 `PostWriteCheckPolicy.java`）。
public enum PostWriteCheckPolicy {
    public static let maxReads = 3

    public static func targetMatches(actualProfile: Int, expectedProfile: Int,
                                     actualDisRaw: Int, expectedDisRaw: Int) -> Bool {
        if expectedProfile >= 0 { return actualProfile == expectedProfile }
        if expectedDisRaw >= 0 { return actualDisRaw == expectedDisRaw }
        return false
    }

    public static func capacityPending(soc: Int, remainingCapacityRaw: Int) -> Bool {
        return soc > 0 && remainingCapacityRaw == 0
    }

    public static func shouldRetry(readsCompleted: Int, targetMatches: Bool, capacityPending: Bool) -> Bool {
        return readsCompleted < maxReads && (!targetMatches || capacityPending)
    }
}
