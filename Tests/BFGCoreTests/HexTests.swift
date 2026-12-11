import XCTest
@testable import BFGCore

final class HexTests: XCTestCase {
    func testEncode() {
        XCTAssertEqual(Hex.encode([0x00, 0xFF, 0x10, 0xAB]), "00FF10AB")
        XCTAssertEqual(Hex.encode([]), "")
    }

    func testDecode() {
        XCTAssertEqual(Hex.decode("00FF10AB"), [0x00, 0xFF, 0x10, 0xAB])
        XCTAssertEqual(Hex.decode("5AA5003E045B00"), [0x5A, 0xA5, 0x00, 0x3E, 0x04, 0x5B, 0x00])
    }

    func testRoundTrip() {
        let bytes: [UInt8] = [0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE]
        XCTAssertEqual(Hex.decode(Hex.encode(bytes)), bytes)
    }

    func testEmptyRoundTrip() {
        XCTAssertEqual(Hex.decode(Hex.encode([])), [])
    }
}
