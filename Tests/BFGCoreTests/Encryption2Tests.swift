import XCTest
@testable import BFGCore

final class Encryption2Tests: XCTestCase {
    func testDeriveKeyDeterministic() {
        let a = Array("NB1234567890AB".utf8)
        let k1 = Encryption2.deriveKey(a, Encryption2.dataBasic)
        let k2 = Encryption2.deriveKey(a, Encryption2.dataBasic)
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k1.count, 16)
    }

    func testDeriveKeyDifferentInputs() {
        let a = Array("NB1234567890AB".utf8)
        let b = Array("DIFFERENTNAME".utf8)
        XCTAssertNotEqual(Encryption2.deriveKey(a, Encryption2.dataBasic),
                          Encryption2.deriveKey(b, Encryption2.dataBasic))
    }

    func testPreCommRoundTrip() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        let plain = NinebotFrame.preComm
        let encrypted = try enc.encryptPreComm(plain)
        XCTAssertNotEqual(encrypted, plain)
        XCTAssertEqual(encrypted.count, plain.count)
        let decrypted = try enc.decryptPreComm(encrypted)
        XCTAssertEqual(decrypted, plain)
    }

    func testPreCommEncryptionChangesBody() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        let plain = NinebotFrame.preComm
        let encrypted = try enc.encryptPreComm(plain)
        // 头部 3 字节（5A A5 LEN）不变，正文被加密
        XCTAssertEqual(Array(encrypted.prefix(3)), Array(plain.prefix(3)))
        XCTAssertNotEqual(Array(encrypted[3...]), Array(plain[3...]))
    }

    func testSessionEncryptDecryptRoundTrip() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        let pwd = [UInt8](repeating: 0xAB, count: 16)
        let authParam = [UInt8](repeating: 0xCD, count: 16)
        try enc.establishSession(password16: pwd, authParam16: authParam)

        let plain = NinebotFrame.readProfile
        let encrypted = try enc.encryptSn(plain, counter: 1)
        XCTAssertNotEqual(encrypted, plain)
        // 帧尾 2 字节是 counter
        XCTAssertEqual(encrypted.count, plain.count + 6)  // 4 字节 tag + 2 字节 counter

        let decoded = try enc.decryptSn(encrypted)
        XCTAssertTrue(decoded.macOk)
        XCTAssertEqual(decoded.plain, plain)
        XCTAssertEqual(decoded.counter, 1)
    }

    func testSessionCounterInFrame() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        try enc.establishSession(password16: [UInt8](repeating: 1, count: 16),
                                 authParam16: [UInt8](repeating: 2, count: 16))
        let plain = NinebotFrame.readProfile
        let encrypted = try enc.encryptSn(plain, counter: 0x1234)
        // 帧尾 2 字节：0x12 0x34
        XCTAssertEqual(encrypted[encrypted.count - 2], 0x12)
        XCTAssertEqual(encrypted[encrypted.count - 1], 0x34)
        let decoded = try enc.decryptSn(encrypted)
        XCTAssertEqual(decoded.counter, 0x1234)
    }

    func testTamperedCiphertextFailsMac() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        try enc.establishSession(password16: [UInt8](repeating: 1, count: 16),
                                 authParam16: [UInt8](repeating: 2, count: 16))
        let plain = NinebotFrame.readProfile
        var encrypted = try enc.encryptSn(plain, counter: 1)
        encrypted[5] ^= 0xFF  // 篡改正文
        let decoded = try enc.decryptSn(encrypted)
        XCTAssertFalse(decoded.macOk)
    }

    func testWrongCounterFailsMac() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        try enc.establishSession(password16: [UInt8](repeating: 1, count: 16),
                                 authParam16: [UInt8](repeating: 2, count: 16))
        let plain = NinebotFrame.readProfile
        let encrypted = try enc.encryptSn(plain, counter: 1)
        // 改 counter 但不改 tag
        var tampered = encrypted
        tampered[tampered.count - 1] = 0x02
        let decoded = try enc.decryptSn(tampered)
        XCTAssertFalse(decoded.macOk)
    }

    func testDifferentSessionsProduceDifferentCiphertext() throws {
        let enc1 = Encryption2(bluetoothName: "NB1234567890AB")
        try enc1.establishSession(password16: [UInt8](repeating: 1, count: 16),
                                  authParam16: [UInt8](repeating: 2, count: 16))
        let enc2 = Encryption2(bluetoothName: "NB1234567890AB")
        try enc2.establishSession(password16: [UInt8](repeating: 3, count: 16),
                                  authParam16: [UInt8](repeating: 2, count: 16))
        let plain = NinebotFrame.readProfile
        let c1 = try enc1.encryptSn(plain, counter: 1)
        let c2 = try enc2.encryptSn(plain, counter: 1)
        XCTAssertNotEqual(c1, c2)
    }

    func testCounterValidation() throws {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        try enc.establishSession(password16: [UInt8](repeating: 1, count: 16),
                                 authParam16: [UInt8](repeating: 2, count: 16))
        XCTAssertThrowsError(try enc.encryptSn(NinebotFrame.readProfile, counter: 0))
        XCTAssertThrowsError(try enc.encryptSn(NinebotFrame.readProfile, counter: 0x10000))
    }

    func testSessionNotEstablishedThrows() {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        XCTAssertThrowsError(try enc.encryptSn(NinebotFrame.readProfile, counter: 1))
    }

    func testInvalidPasswordLength() {
        let enc = Encryption2(bluetoothName: "NB1234567890AB")
        XCTAssertThrowsError(try enc.establishSession(password16: [UInt8](repeating: 1, count: 15),
                                                      authParam16: [UInt8](repeating: 2, count: 16)))
    }
}

/// 常量时间比较测试。
final class ConstantTimeEqualsTests: XCTestCase {
    func testEqual() {
        XCTAssertTrue(constantTimeEquals([1, 2, 3], [1, 2, 3]))
    }

    func testNotEqual() {
        XCTAssertFalse(constantTimeEquals([1, 2, 3], [1, 2, 4]))
    }

    func testDifferentLength() {
        XCTAssertFalse(constantTimeEquals([1, 2], [1, 2, 3]))
    }

    func testEmpty() {
        XCTAssertTrue(constantTimeEquals([], []))
    }
}
