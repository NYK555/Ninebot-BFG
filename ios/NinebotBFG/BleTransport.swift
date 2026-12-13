import Foundation
import CoreBluetooth
import BFGCore

/// 扫描发现的一台 BLE 设备（用于设备列表展示与手动选择）。
///
/// 只收录名字（或广播原始字节）里含 14 位字母数字 SN 的设备，
/// 也就是九号车辆；路边共享单车、耳机之类一律不收录。
public struct DiscoveredDevice: Identifiable, Equatable {
    public let id: String            // CBPeripheral.identifier UUID 字符串
    public let name: String          // 抽出来的 14 位 SN
    public let rawName: String       // 原始蓝牙名（密钥派生必须用这个）
    public let rssi: Int
    /// 该设备已由系统蓝牙连接（例如九号官方 App / 系统设置里连着）。
    /// 这类设备通常不再广播，只能通过 retrieveConnectedPeripherals 拿到。
    public let systemConnected: Bool

    public var displayName: String { name }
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

    // MARK: - 扫描（只收录 14 位 SN 的车辆）

    /// 扫描附近 BLE 设备，只保留名字含 14 位 SN 的车辆。
    ///
    /// 两个来源合并：
    /// 1. `scanForPeripherals` —— 正在广播的车
    /// 2. `retrieveConnectedPeripherals(withServices:)` —— 已被系统蓝牙连上的车
    ///    （九号官方 App 常驻后台会把车连走，此时车不再广播，第 1 步永远扫不到）
    ///
    /// 返回前会去掉广播名里的中文前缀（「九号电动 4LDAG2629J0590」→ `4LDAG2629J0590`）。
    public func scanForDevices(timeout: TimeInterval = 8) async throws -> [DiscoveredDevice] {
        try await waitForBluetoothReady()

        discovered.removeAll()
        discoveredPeripherals.removeAll()
        scanStopped = false

        // 先把系统已连接的九号通道设备收进来
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUuid])
        for p in connected {
            register(peripheral: p, rawName: p.name, rssi: 0, systemConnected: true)
        }

        let list: [DiscoveredDevice] = try await withCheckedThrowingContinuation { cont in
            self.scanContinuation = cont
            self.central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self = self else { return }
                self.finishScan()
            }
        }
        return list
    }

    /// 结束扫描并返回收集到的列表（系统已连接的排前面）。
    private func finishScan() {
        guard !scanStopped else { return }
        scanStopped = true
        if central.isScanning { central.stopScan() }

        let list = Array(discovered.values).sorted { a, b in
            if a.systemConnected != b.systemConnected { return a.systemConnected }
            return a.rssi > b.rssi
        }
        scanContinuation?.resume(returning: list)
        scanContinuation = nil
    }

    /// 收录一台设备；名字（或广播原始字节）里找不到 14 位 SN 就丢弃。
    private func register(peripheral: CBPeripheral, rawName: String?, rssi: Int,
                          systemConnected: Bool, advBytes: [UInt8]? = nil) {
        guard let sn = Self.extractFourteenCharSN(rawName, advBytes: advBytes) else { return }
        let id = peripheral.identifier.uuidString
        let trimmed = (rawName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let original = trimmed.isEmpty ? sn : trimmed
        // 同一台设备既可能被广播扫到，也可能被系统连接列表拿到；优先保留「系统已连接」这条。
        if let old = discovered[id], old.systemConnected, !systemConnected { return }
        discovered[id] = DiscoveredDevice(id: id, name: sn, rawName: original, rssi: rssi,
                                          systemConnected: systemConnected)
        discoveredPeripherals[id] = peripheral
    }

    /// 从名字里抽 14 位 SN（允许「九号电动 4LDAG2629J0590」「NB-4LDAG2629J0590」这类前后缀）。
    /// 名字里抽不到时，再在广播原始字节里找一段 14 位纯字母数字的 ASCII。
    public static func extractFourteenCharSN(_ rawName: String?, advBytes: [UInt8]? = nil) -> String? {
        if let rawName = rawName {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                // 连续 14 位字母数字，且两侧不是字母数字（避免从更长的串里截一半）
                let pattern = "(?<![A-Za-z0-9])[A-Za-z0-9]{14}(?![A-Za-z0-9])"
                if let r = name.range(of: pattern, options: .regularExpression) {
                    let sn = String(name[r]).uppercased()
                    if DeviceRecord.isFourteenCharSN(sn) { return sn }
                }
            }
        }
        guard let bytes = advBytes, bytes.count >= 14 else { return nil }
        for start in 0...(bytes.count - 14) {
            let slice = Array(bytes[start..<(start + 14)])
            guard slice.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }) else { continue }
            let sn = String(bytes: slice, encoding: .ascii)?.uppercased() ?? ""
            if DeviceRecord.isFourteenCharSN(sn) { return sn }
        }
        return nil
    }

    /// 用户从列表里选中一台设备，连接它。返回原始蓝牙名（密钥派生要用它）。
    public func connectToDevice(id: String) async throws -> String {
        try await waitForBluetoothReady()

        guard let peripheral = discoveredPeripherals[id] else {
            throw BFGError.invalidFrame("所选设备已失效，请重新扫描")
        }
        let device = discovered[id]
        let rawName = device?.rawName ?? peripheral.name ?? ""

        // 复位连接期状态，避免上一次连接残留
        tx = nil
        rx = nil
        notifyReady = false

        self.peripheral = peripheral
        peripheral.delegate = self

        // 已由系统连着的车（官方 App / 设置里连着）：再 connect 一次即可接管，不必断开。
        if peripheral.state != .connected {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connectedContinuation = cont
                central.connect(peripheral, options: nil)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self = self else { return }
                    if let c = self.connectedContinuation {
                        self.connectedContinuation = nil
                        c.resume(throwing: BFGError.invalidFrame(
                            "连接超时；若车辆已被九号官方 App 占用，请先在系统蓝牙里断开它再重试"))
                    }
                }
            }
        }

        // 发现服务 + 特征 + 开启通知
        try await discoverServices()

        // 关键（对齐 Android）：等 CCCD 写入完成、通知真正就绪后才返回，
        // 之后上层才发 PRE_COMM。否则通知未就绪就发数据，车端收不到 → PRE_COMM 返回空。
        try await waitNotifyReady()

        return rawName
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

        // 一次通知就是一整帧（对齐 Android handleNotify：不拼包，只做 150ms 去重）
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

    /// 扫描到外设：名字（或广播原始字节）里含 14 位 SN 才收录，其余（共享单车、耳机等）直接忽略。
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name

        // 广播原始字节：有些车广播名是「九号电动」之类，SN 只藏在 manufacturer/service data 里
        var advBytes: [UInt8] = []
        for key in [CBAdvertisementDataManufacturerDataKey, CBAdvertisementDataServiceDataKey] {
            if let d = advertisementData[key] as? Data { advBytes.append(contentsOf: [UInt8](d)) }
            if let m = advertisementData[key] as? [CBUUID: Data] {
                for v in m.values { advBytes.append(contentsOf: [UInt8](v)) }
            }
        }

        register(peripheral: peripheral, rawName: name, rssi: RSSI.intValue,
                 systemConnected: false, advBytes: advBytes.isEmpty ? nil : advBytes)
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
