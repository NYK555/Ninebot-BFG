import Foundation

/// BFGCore 公共错误类型。
public enum BFGError: Error, Equatable {
    case invalidArgument(String)
    case sessionNotEstablished
    case invalidFrame(String)
    case unsupportedCommunication
    case writeBlocked(String)
    case authTimeout

    public var message: String {
        switch self {
        case .invalidArgument(let s): return "参数错误：" + s
        case .sessionNotEstablished: return "会话未建立"
        case .invalidFrame(let s): return "帧格式错误：" + s
        case .unsupportedCommunication: return "未验证通信组合，关键BFG回读不一致"
        case .writeBlocked(let s): return s
        case .authTimeout: return "AUTH无回复"
        }
    }
}
