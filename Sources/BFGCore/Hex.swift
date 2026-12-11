import Foundation

/// Hex encoding/decoding helpers (port of `Hex.java`).
public enum Hex {
    private static let chars: [Character] = Array("0123456789ABCDEF")

    public static func decode(_ s: String) -> [UInt8] {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(trimmed.count % 2 == 0, "odd hex length")
        let scalars = Array(trimmed.uppercased().unicodeScalars)
        var out = [UInt8]()
        out.reserveCapacity(trimmed.count / 2)
        var i = 0
        while i < scalars.count {
            let hi = hexVal(scalars[i])
            let lo = hexVal(scalars[i + 1])
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    public static func encode(_ bytes: [UInt8]) -> String {
        var out = [Character]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(chars[Int(b >> 4)])
            out.append(chars[Int(b & 0x0F)])
        }
        return String(out)
    }

    private static func hexVal(_ c: Unicode.Scalar) -> UInt8 {
        switch c {
        case "0"..."9": return UInt8(c.value - Unicode.Scalar("0").value)
        case "A"..."F": return UInt8(c.value - Unicode.Scalar("A").value + 10)
        default: preconditionFailure("bad hex digit \(c)")
        }
    }
}
