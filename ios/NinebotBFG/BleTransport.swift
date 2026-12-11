import Foundation
import CoreBluetooth
import BFGCore

/// 用 CoreBluetooth 实现的传输层。
///
/// iOS 平台硬限制：
/// - 拿不到外设 MAC，改用 14 位 SN（广播名）作为设备身份主键
/// - 没有 requestMtu，用 maximumWriteValueLength 取实际上限后分片
/// - 拿不到原始广播字节，改为匹配广播名（正则 ^[A-Za-z0-9]{14}$）
///
/// 三种阶段的加密：
/// - sendPreComm：用 initialKey 加解密
/// - sendHandshake：AUTH / SET_PWD 明文直传
/// - sendSession：用 sessionKey 加解密，counter 写帧尾
public final class BleTransport: NSObject, BFGTransport {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?

    private var enc: Encryption2?
    private var sessionReady = false
    private var sendCounter = 1

    // 待处理的请求（一次只有一个）
    private var pendingContinuation: CheckedContinuation<[UInt8]?, Error>?
    private var pendingBuffer: [UInt8] = []
    private var pendingStage: Stage = .none

    private enum Stage {
        case none, preComm, handshake, session
    }

    // Nordic UART 风格 GATT
    private static let serviceUuid = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let txUuid = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let rxUuid = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    // 连接状态
    private var connectedContinuation: CheckedContinuation<Void, Error>?
    private var serviceDiscoveredContinuation: CheckedContinuation<Void, Error>?

    // 扫描状态：找到匹配车辆后回填
    private var scanContinuation: CheckedContinuation<(CBPeripheral, String), Error>?
    private var foundDevice: (peripheral: CBPeripheral, sn: String)?

    public override init() {
        super.init()
        // 用 .main queue，delegate 回调在主线程，便于和 SwiftUI 协程交互
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - BFGTransport

    public func configure(deviceName: String) {
        enc = Encryption2(bluetoothName: deviceName)
        sessionReady = false
        sendCounter = 1
    }

    public func establishSession(password16: [UInt8], authParam16: [UInt8]) throws {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        try enc.establishSession(password16: password16, authParam16: authParam16)
        sessionReady = true
    }

    public func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptPreComm(plain)
        let reply = try await sendAndWait(encrypted, stage: .preComm)
        guard let reply = reply else { return nil }
        return try enc.decryptPreComm(reply)
    }

    public func sendHandshake(_ plain: [UInt8]) async throws -> [UInt8]? {
        // AUTH / SET_PWD 明文直传
        return try await sendAndWait(plain, stage: .handshake)
    }

    public func sendSession(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptSn(plain, counter: nextCounter())
        let reply = try await sendAndWait(encrypted, stage: .session)
        guard let reply = reply else { return nil }
        let decoded = try enc.decryptSn(reply)
        guard decoded.macOk else { throw BFGError.invalidFrame("会话应答 MAC 校验失败") }
        return decoded.plain
    }

    // MARK: - 扫描与连接

    /// 扫描并连接第一个广播名匹配 14 位 SN 的车辆。
    public func scanAndConnect() async throws -> String {
        // 1. 等待蓝牙就绪
        try await waitForBluetoothReady()

        // 2. 扫描，等待找到匹配的车辆
        let (peripheral, sn) = try await scanForVehicle()

        // 3. 连接
        try await connect(peripheral)

        // 4. 发现服务
        try await discoverServices()

        return sn
    }

    private func waitForBluetoothReady() async throws {
        if central.state == .poweredOn { return }
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if central.state == .poweredOn { return }
        }
        throw BFGError.invalidFrame("蓝牙未就绪")
    }

    /// 真正的扫描实现：启动 scanForPeripherals，匹配到 14 位 SN 后返回。
    private func scanForVehicle() async throws -> (CBPeripheral, String) {
        // 如果之前扫描已找到过设备，直接复用
        if let found = foundDevice {
            foundDevice = nil
            return found
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(CBPeripheral, String), Error>) in
            scanContinuation = cont
            // 启动扫描，不过滤 service（车机广播名是 14 位 SN，广播里不一定带 Nordic service UUID）
            central.scanForPeripherals(withServices: nil, options: nil)

            // 超时 15 秒
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self = self else { return }
                if let cont = self.scanContinuation {
                    self.scanContinuation = nil
                    self.central.stopScan()
                    cont.resume(throwing: BFGError.invalidFrame("扫描超时：未找到广播名为 14 位 SN 的车辆"))
                }
            }
        }
    }

    private func connect(_ peripheral: CBPeripheral) async throws {
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connectedContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self = self else { return }
                if let c = self.connectedContinuation {
                    self.connectedContinuation = nil
                    c.resume(throwing: BFGError.invalidFrame("连接超时"))
                }
            }
        }
    }

    private func discoverServices() async throws {
        peripheral?.discoverServices([Self.serviceUuid])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            serviceDiscoveredContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self else { return }
                if let c = self.serviceDiscoveredContinuation {
                    self.serviceDiscoveredContinuation = nil
                    c.resume(throwing: BFGError.invalidFrame("发现服务超时"))
                }
            }
        }
    }

    // MARK: - 发送与接收

    private func sendAndWait(_ encrypted: [UInt8], stage: Stage) async throws -> [UInt8]? {
        guard let tx = tx, let peripheral = peripheral else {
            throw BFGError.invalidFrame("未连接到车辆")
        }

        pendingStage = stage
        pendingBuffer = []

        // 分片发送（iOS 无 requestMtu，用 maximumWriteValueLength）
        let maxLength = peripheral.maximumWriteValueLength(for: .withoutResponse)
        var offset = 0
        while offset < encrypted.count {
            let chunk = Array(encrypted[offset..<min(offset + maxLength, encrypted.count)])
            peripheral.writeValue(Data(chunk), for: tx, type: .withoutResponse)
            offset += chunk.count
        }

        // 等待应答（由 didUpdateValueFor 收集）
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[UInt8]?, Error>) in
            pendingContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self else { return }
                if let c = self.pendingContinuation {
                    self.pendingContinuation = nil
                    c.resume(returning: nil)
                }
            }
        }
    }

    private func handleNotify(_ data: Data) {
        let bytes = [UInt8](data)
        pendingBuffer.append(contentsOf: bytes)

        // 判断帧是否完整（简化：假设一次通知就是完整帧）
        guard let continuation = pendingContinuation else { return }
        pendingContinuation = nil
        continuation.resume(returning: pendingBuffer)
        pendingBuffer = []
    }

    private func nextCounter() -> Int {
        let c = sendCounter
        sendCounter = (sendCounter % 0xFFFF) + 1
        return c
    }
}

// MARK: - CBCentralManagerDelegate

extension BleTransport: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // 蓝牙状态变化（扫描前 waitForBluetoothReady 会轮询）
    }

    /// 扫描到外设回调：匹配广播名为 14 位 SN 的车辆。
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // 优先用 LocalName，其次外设 name
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name

        guard let name = name, DeviceRecord.isFourteenCharSN(name) else { return }

        // 找到匹配车辆，停止扫描并通知等待的协程
        central.stopScan()
        foundDevice = (peripheral, name)

        if let cont = scanContinuation {
            scanContinuation = nil
            cont.resume(returning: (peripheral, name))
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedContinuation?.resume()
        connectedContinuation = nil
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectedContinuation?.resume(throwing: BFGError.invalidFrame("连接失败：\(error?.localizedDescription ?? "未知")"))
        connectedContinuation = nil
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // 断连处理
    }
}

// MARK: - CBPeripheralDelegate

extension BleTransport: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUuid }) else {
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("未找到 Nordic UART 服务"))
            serviceDiscoveredContinuation = nil
            return
        }
        peripheral.discoverCharacteristics([Self.txUuid, Self.rxUuid], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else {
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("未找到特征"))
            serviceDiscoveredContinuation = nil
            return
        }

        for char in chars {
            if char.uuid == Self.txUuid {
                tx = char
            } else if char.uuid == Self.rxUuid {
                rx = char
                // 开启通知（iOS 自动写 CCCD）
                peripheral.setNotifyValue(true, for: char)
            }
        }

        if tx != nil && rx != nil {
            serviceDiscoveredContinuation?.resume()
            serviceDiscoveredContinuation = nil
        } else {
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("缺少 TX 或 RX 特征"))
            serviceDiscoveredContinuation = nil
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.rxUuid, let data = characteristic.value else { return }
        handleNotify(data)
    }
}
