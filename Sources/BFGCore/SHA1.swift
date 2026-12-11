import Foundation

/// SHA-1（RFC 3174 / FIPS 180-4）。用标准向量在测试里验证。
public enum SHA1 {
    public static func digest(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]

        var msg = message
        let originalBitLength = UInt64(message.count) * 8

        // Padding
        msg.append(0x80)
        while msg.count % 64 != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((originalBitLength >> UInt64(shift)) & 0xFF))
        }

        // Process each 512-bit block
        var w = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            for t in 0..<16 {
                let i = chunkStart + t*4
                w[t] = (UInt32(msg[i]) << 24)
                    | (UInt32(msg[i+1]) << 16)
                    | (UInt32(msg[i+2]) << 8)
                    | UInt32(msg[i+3])
            }
            for t in 16..<80 {
                w[t] = leftRotate(w[t-3] ^ w[t-8] ^ w[t-14] ^ w[t-16], 1)
            }

            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]

            for t in 0..<80 {
                var f: UInt32
                var k: UInt32
                switch t {
                case 0...19:
                    f = (b & c) | ((~b) & d); k = 0x5A827999
                case 20...39:
                    f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40...59:
                    f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = leftRotate(a, 5) &+ f &+ e &+ k &+ w[t]
                e = d; d = c; c = leftRotate(b, 30); b = a; a = temp
            }

            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
        }

        var out = [UInt8]()
        out.reserveCapacity(20)
        for word in h {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    public static func digest(_ message: Data) -> Data {
        Data(digest([UInt8](message)))
    }

    private static func leftRotate(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }
}
