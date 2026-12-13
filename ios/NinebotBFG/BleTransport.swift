import Foundation
import CoreBluetooth
import BFGCore

/// 扫描发现的一台 BLE 设备（用于设备列表展示与手动选择）。
public struct DiscoveredDevice: Identifiable, Equatable {
    public let id: String            // CBPeripheral.identifier UUID 字符串
    public let name: String          // 广播名 / 外设名（可能为空）
    public let rssi: Int
    public let isLikelyVehicle: Bool // 名字像车（含"九号"/"ninebot"/14位SN）

    public var displayName: String {
        if name.isEmpty { return "未命名设备" }
        return name
    }
}

/// 用 CoreBluetooth 实现的传输层。
///
/// iOS 平台硬限制：
/// - 拿不到外设 MAC，用广播名/SN 作为设备身份主键
/// - 没有 requestMtu，用 maximumWriteValueLength 取实际上限后分片
///
/// 扫描策略：列出附近所有 BLE 设备，由用户在列表里手动选择目标车，
/// 而不是按名字自动过滤（真车广播名常是「九号电动 XXXX」这类，不是纯 SN）。
///
/// 连接时序（对齐 Android 版）：
/// 发现服务 → 发现特征 → 开启 RX 通知 → **等 CCCD 写入完成** → 才发 PRE_COMM。
/// 若通知未就绪就发数据，车端收不到，PRE_COMM 会返回空。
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

    // Nordic UART 风格 GATT
    private static let serviceUuid = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let txUuid = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let rxUuid = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    // 连接各阶段 continuation
    private var connectedContinuation: CheckedContinuation<Void, Error>?
    private var serviceDiscoveredContinuation: CheckedContinuation<Void, Error>?
    private var notifyReadyContinuation: CheckedContinuation<Void, Error>?

    // 扫描状态
    private var scanContinuation: CheckedContinuation<[DiscoveredDevice], Error>?
    private var discovered: [String: DiscoveredDevice] = [:]  // id -> device
    private var discoveredPeripherals: [String: CBPeripheral] = [:] // id -> peripheral
    private var scanStopped = false

    public override init() {
        super.init()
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

    public func establishNameSession(authParam16: [UInt8]) throws {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        try enc.establishNameSession(authParam16: authParam16)
        sessionReady = true
    }

    public func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptPreComm(plain)
        let reply = try await sendAndWait(encrypted)
        guard let reply = reply else { return nil }
        return try enc.decryptPreComm(reply)
    }

    public func sendHandshake(_ plain: [UInt8]) async throws -> [UInt8]? {
        // AUTH / SET_PWD 明文直传
        return try await sendAndWait(plain)
    }

    public func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptSn(plain, counter: nextCounter())
        let reply = try await sendAndWait(encrypted, timeoutSeconds: timeoutSeconds)
        guard let reply = reply else { return nil }
        let decoded = try enc.decryptSn(reply)
        guard decoded.macOk else { throw BFGError.invalidFrame("会话应答 MAC 校验失败") }
        // 对端 counter 推进到本地计数器之后（对齐原版 nextCounter 逻辑）
        if decoded.counter >= sendCounter {
            sendCounter = (decoded.counter % 0xFFFF) + 1
        }
        return decoded.plain
    }

    // MARK: - 扫描（收集列表，供 UI 手动选择）

    /// 扫描附近 BLE 设备，收集满 timeout 秒后返回列表。
    /// 返回的列表按「像车的设备优先 + RSSI 强度」排序。
    public func scanForDevices(timeout: TimeInterval = 8) async throws -> [DiscoveredDevice] {
        try await waitForBluetoothReady()

        discovered.removeAll()
        discoveredPeripherals.removeAll()
        scanStopped = false

        let list: [DiscoveredDevice] = try await withCheckedThrowingContinuation { cont in
            self.scanContinuation = cont
            self.central.scanForPeripherals(withServices: nil, options: nil)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self = self else { return }
                self.finishScan()
            }
        }
        return list
    }

    /// 结束扫描并返回收集到的列表。
    private func finishScan() {
        guard !scanStopped else { return }
        scanStopped = true
        if central.isScanning { central.stopScan() }

        let list = Array(discovered.values).sorted { a, b in
            if a.isLikelyVehicle != b.isLikelyVehicle { return a.isLikelyVehicle }
            return a.rssi > b.rssi
        }
        scanContinuation?.resume(returning: list)
        scanContinuation = nil
    }

    /// 用户从列表里选中一台设备，连接它。
    public func connectToDevice(id: String) async throws -> String {
        try await waitForBluetoothReady()

        guard let peripheral = discoveredPeripherals[id] else {
            throw BFGError.invalidFrame("所选设备已失效，请重新扫描")
        }
        let name = discovered[id]?.name ?? peripheral.name ?? ""

        // 复位连接期状态，避免上一次连接残留
        tx = nil
        rx = nil
        notifyReady = false

        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)

        // 连接
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connectedContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard let self = self else { return }
                if let c = self.connectedContinuation {
                    self.connectedContinuation = nil
                    c.resume(throwing: BFGError.invalidFrame("连接超时"))
                }
            }
        }

        // 发现服务 + 特征 + 开启通知
        try await discoverServices()

        // 关键（对齐 Android）：等 CCCD 写入完成、通知真正就绪后才返回，
        // 之后上层才发 PRE_COMM。否则通知未就绪就发数据，车端收不到 → PRE_COMM 返回空。
        try await waitNotifyReady()

        return name
    }

    private func waitForBluetoothReady() async throws {
        if central.state == .poweredOn { return }
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if central.state == .poweredOn { return }
        }
        throw BFGError.invalidFrame("蓝牙未就绪")
    }

    private func discoverServices() async throws {
        peripheral?.discoverServices([Self.serviceUuid])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            serviceDiscoveredContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self = self else { return }
                if let c = self.serviceDiscoveredContinuation {
                    self.serviceDiscoveredContinuation = nil
                    c.resume(throwing: BFGError.invalidFrame("发现服务超时"))
                }
            }
        }
    }

    /// 等待 RX 通知（CCCD 写入）真正就绪，之后才能发数据。
    private func waitNotifyReady() async throws {
        // 如果通知已经就绪（极端情况下回调先到），直接返回
        if notifyReady { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            notifyReadyContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self else { return }
                if let c = self.notifyReadyContinuation {
                    self.notifyReadyContinuation = nil
                    c.resume(throwing: BFGError.invalidFrame("通知就绪超时"))
                }
            }
        }
    }

    /// 通知是否已就绪。
    private var notifyReady = false

    // MARK: - 发送与接收

    private func sendAndWait(_ encrypted: [UInt8], timeoutSeconds: Double = 5) async throws -> [UInt8]? {
        guard let tx = tx, let peripheral = peripheral else {
            throw BFGError.invalidFrame("未连接到车辆")
        }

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
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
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

        // 简化：假设一次通知就是完整帧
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

    /// 判断设备名是否像目标车（含九号字样或 14 位 SN）。
    private static func looksLikeVehicle(_ name: String?) -> Bool {
        guard let n = name, !n.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let v = n.trimmingCharacters(in: .whitespaces)
        if v.range(of: "九号", options: String.CompareOptions.caseInsensitive) != nil { return true }
        if v.range(of: "ninebot", options: String.CompareOptions.caseInsensitive) != nil { return true }
        if v.range(of: "^[A-Z0-9]{14}$", options: String.CompareOptions.regularExpression) != nil { return true }
        return false
    }
}

// MARK: - CBCentralManagerDelegate

extension BleTransport: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // 蓝牙状态变化（扫描前 waitForBluetoothReady 会轮询）
    }

    /// 扫描到外设：全部收集进列表，交给 UI 展示供用户选择。
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name
            ?? ""

        // 跳过无名设备（无法展示、无法选择）
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }

        let id = peripheral.identifier.uuidString
        let device = DiscoveredDevice(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            rssi: RSSI.intValue,
            isLikelyVehicle: Self.looksLikeVehicle(name)
        )
        discovered[id] = device
        discoveredPeripherals[id] = peripheral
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
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("未找到 Nordic UART 服务（所选设备可能不是目标车）"))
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

        guard tx != nil && rx != nil else {
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("缺少 TX 或 RX 特征"))
            serviceDiscoveredContinuation = nil
            return
        }

        // 服务+特征发现完成即 resume；通知就绪由 waitNotifyReady() 单独等待。
        serviceDiscoveredContinuation?.resume()
        serviceDiscoveredContinuation = nil
    }

    /// 通知状态已更新：CCCD 写入完成，可以开始收发数据了。
    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.rxUuid else { return }
        if let error = error {
            notifyReadyContinuation?.resume(throwing: BFGError.invalidFrame("开启通知失败：\(error.localizedDescription)"))
            notifyReadyContinuation = nil
            return
        }
        notifyReady = true
        notifyReadyContinuation?.resume()
        notifyReadyContinuation = nil
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.rxUuid, let data = characteristic.value else { return }
        handleNotify(data)
    }
}
