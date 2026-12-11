import XCTest
@testable import BFGCore

/// SHA-1 用 RFC 3174 / FIPS 180-4 标准向量验证。
final class SHA1Tests: XCTestCase {
    private func assertDigest(_ message: String, _ expected: String, file: StaticString = #file, line: UInt = #line) {
        let result = SHA1.digest(Array(message.utf8))
        XCTAssertEqual(Hex.encode(result), expected, file: file, line: line)
    }

    func testEmpty() {
        assertDigest("", "DA39A3EE5E6B4B0D3255BFEF95601890AFD80709")
    }

    func testAbc() {
        assertDigest("abc", "A9993E364706816ABA3E25717850C26C9CD0D89D")
    }

    func testAbcd() {
        assertDigest("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
                     "84983E441C3BD26EBAAE4AA1F95129E5E54670F1")
    }

    func testAlphabet() {
        assertDigest("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
                     "A49B2446A02C645BF419FDA99269D8E3935E77C0")
    }

    func testSingleA() {
        assertDigest("a", "86F7E437FAA5A7FCE15D1DDCB9EAEAEA377667B8")
    }

    func testMillionA() {
        // 1,000,000 × 'a'
        let millionA = String(repeating: "a", count: 1_000_000)
        let result = SHA1.digest(Array(millionA.utf8))
        XCTAssertEqual(Hex.encode(result), "34AA973CD4C4DAA4F61EEB2ADBDB27265E579F83")
    }
}
