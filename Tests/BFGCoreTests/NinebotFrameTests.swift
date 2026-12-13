import XCTest
@testable import BFGCore

/// 协议帧字节级断言（与 Android 原版逐字段比对）。
final class NinebotFrameTests: XCTestCase {
    func testPreCommFrame() {
        XCTAssertEqual(NinebotFrame.preComm, Hex.decode("5AA5003E045B00"))
    }

    func testReadProfileFrame() {
        XCTAssertEqual(NinebotFrame.readProfile, Hex.decode("5AA5013E10010001"))
    }

    func testReadSocFrame() {
        XCTAssertEqual(NinebotFrame.readSoc, Hex.decode("5AA5013E10010201"))
    }

    func testReadCapacityFrame() {
        XCTAssertEqual(NinebotFrame.readCapacity, Hex.decode("5AA5013E10011C02"))
    }

    func testReadDisConfigFrame() {
        XCTAssertEqual(NinebotFrame.readDisConfig, Hex.decode("5AA5013E01019202"))
    }

    func testAuthHeader() {
        XCTAssertEqual(NinebotFrame.authHeader, Hex.decode("5AA50E3E045D00"))
    }

    func testSetPwdHeader() {
        XCTAssertEqual(NinebotFrame.setPwdHeader, Hex.decode("5AA5203E045C00"))
    }

    func testAuthFullFrame() {
        let sn = Array("NB1234567890AB".utf8)
        let frame = NinebotFrame.authHeader + sn
        XCTAssertEqual(frame, Hex.decode("5AA50E3E045D00") + Array("NB1234567890AB".utf8))
        XCTAssertEqual(frame.count, 7 + 14)
    }

    func testReadRequestBuilder() {
        // phone → BFG, read 0x1C, 2 bytes
        let frame = NinebotFrame.readRequest(src: NinebotFrame.Port.phone, dst: NinebotFrame.Port.bfg,
                                             index: 0x1C, dataLen: 2)
        XCTAssertEqual(frame, Hex.decode("5AA5013E10011C02"))
    }

    func testWriteProfileBuilder() {
        let frame = NinebotFrame.writeProfile(0x22)
        XCTAssertEqual(frame, Hex.decode("5AA5013E10020022"))
    }

    func testWriteDisConfigBuilder() {
        let frame = NinebotFrame.writeDisConfig(0x53)
        XCTAssertEqual(frame, Hex.decode("5AA5023E010202925300"))
    }

    func testIsFrame() {
        let frame = Hex.decode("5AA5013E04045B00")
        XCTAssertTrue(NinebotFrame.isFrame(frame, src: 0x04, dst: 0x3E, cmd: 0x5B))
        XCTAssertFalse(NinebotFrame.isFrame(frame, src: 0x10, dst: 0x3E, cmd: 0x5B))
        XCTAssertFalse(NinebotFrame.isFrame([], src: 0x04, dst: 0x3E, cmd: 0x5B))
    }

    func testIsReadAckFrom() {
        // 读回执：5A A5 LEN src dst 04 index data...（数据从 index 之后开始，无 dataLen 字节）
        // src=BFG(0x10), dst=phone(0x3E), index=0x1C, 数据小端 0x293A
        let ack = Hex.decode("5AA503103E041C3A29")
        XCTAssertTrue(NinebotFrame.isReadAckFrom(ack, src: NinebotFrame.Port.bfg, index: 0x1C, dataLen: 2))
        XCTAssertFalse(NinebotFrame.isReadAckFrom(ack, src: NinebotFrame.Port.bfg, index: 0x00, dataLen: 2))
    }

    func testReadAckPayload() {
        let ack = Hex.decode("5AA503103E041C3A29")
        XCTAssertEqual(NinebotFrame.readAckPayload(ack), 0x293A)  // 小端：0x3A | 0x29<<8
    }

    func testGATTUuids() {
        // Nordic UART 风格 UUID 在 iOS 层使用，这里验证文档值
        XCTAssertEqual(NinebotFrame.Port.phone, 0x3E)
        XCTAssertEqual(NinebotFrame.Port.bleBoard, 0x04)
        XCTAssertEqual(NinebotFrame.Port.bfg, 0x10)
        XCTAssertEqual(NinebotFrame.Port.dashboard, 0x01)
        XCTAssertEqual(NinebotFrame.Port.centre, 0x09)
    }

    func testCmdValues() {
        XCTAssertEqual(NinebotFrame.Cmd.read, 0x01)
        XCTAssertEqual(NinebotFrame.Cmd.writeWithReply, 0x02)
        XCTAssertEqual(NinebotFrame.Cmd.writeAck, 0x05)
        XCTAssertEqual(NinebotFrame.Cmd.preComm, 0x5B)
        XCTAssertEqual(NinebotFrame.Cmd.setPwd, 0x5C)
        XCTAssertEqual(NinebotFrame.Cmd.auth, 0x5D)
    }
}
