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
/// 扫描策略：只收录名字含 14 位 SN 的车辆；同时把「已被系统蓝牙连接」的
/// 九号通道设备（retrieveConnectedPeripherals）也纳入列表 —— 官方 App 常驻
/// 后台会把车连走，此时车不再广播，单纯 scanForPeripherals 永远扫不到。
///
/// 连接时序（对齐 Android 版）：
/// 发现服务 → 发现特征 → 开启 RX 通知 → **等 CCCD 写入完成** → 才发 PRE_COMM。
public final class BleTransport: NSObject, BFGTransport {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?

    private var enc: Encryption2?
    private var sessionReady = false
    private var sendCounter = 1

    /// 诊断日志出口（由 UI 接到 AppLogger）。
    public var onLog: ((String) -> Void)?

    // 待处理的请求（一次只有一个）
    private var pendingContinuation: CheckedContinuation<[UInt8]?, Error>?
    private var pendingBuffer: [UInt8] = []

    // 通知去重（对齐 Android：150ms 内同样的帧直接丢弃）
    private var lastNotifyHex = ""
    private var lastNotifyAt: TimeInterval = 0

    /// 配对探测阶段：收到的帧全部丢弃（对齐原版 WAIT_PAIR_AUTH_RETRIES）。
    private var discardIncoming = false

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

    private var notifyReady = false

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    /// 当前连接上是否已有可用会话（配对成功或恢复会话后为 true）。
    ///
    /// 车端一旦完成 SET_PWD / AUTH，同一条连接上就进入加密会话状态；
    /// 此时再发 PRE_COMM 会被忽略或直接断连。所以读取前必须先看这个标志，
    /// 有会话就直接发读命令，没有才握手。
    public var isConnected: Bool {
        guard let p = peripheral else { return false }
        return p.state == .connected && tx != nil && notifyReady
    }

    /// 当前连接上是否已有可用的加密会话。
    public var hasActiveSession: Bool { isConnected && sessionReady }

    /// 重新连接已断开的设备（保留 peripheral 引用，不依赖扫描缓存）。
    public func reconnect() async throws {
        guard let p = peripheral else {
            throw BFGError.invalidFrame("没有可重连的设备，请重新扫描")
        }
        tx = nil
        rx = nil
        notifyReady = false
        sessionReady = false
        pendingContinuation = nil
        pendingBuffer = []

        if p.state != .connected {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connectedContinuation = cont
                central.connect(p, options: nil)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self = self else { return }
                    if let c = self.connectedContinuation {
                        self.connectedContinuation = nil
                        c.resume(throwing: BFGError.invalidFrame("重连超时"))
                    }
                }
            }
        }
        try await discoverServices()
        try await waitNotifyReady()
        log("重连完成，GATT 就绪")
    }

    private func log(_ s: String) {
        onLog?(s)
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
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

    public func resetSessionCounter(_ value: Int) {
        sendCounter = max(1, min(value, 0xFFFF))
    }

    public func sendPreComm(_ plain: [UInt8]) async throws -> [UInt8]? {
        guard let enc = enc else { throw BFGError.sessionNotEstablished }
        let encrypted = try enc.encryptPreComm(plain)
        log("TX PRE_COMM \(encrypted.count)B \(Self.hex(encrypted))")
        guard let reply = try await sendAndWait(encrypted) else {
            log("RX PRE_COMM 超时，无回复")
            return nil
        }
        let decrypted = try enc.decryptPreComm(reply)
        log("RX PRE_COMM \(reply.count)B → 明文 \(decrypted.count)B（含身份数据，不打印）")
        return decrypted
    }

    public func sendHandshake(_ plain: [UInt8]) async throws -> [UInt8]? {
        return try await sendAndWait(plain)
    }

    public func sendSession(_ plain: [UInt8], timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let ctr = nextCounter()
        let encrypted = try enc.encryptSn(plain, counter: ctr)
        log("TX ctr=\(ctr) \(Self.describe(plain))")
        guard let reply = try await sendAndWait(encrypted, timeoutSeconds: timeoutSeconds) else {
            log("RX ctr=\(ctr) 超时，无回复")
            return nil
        }
        return try decodeSessionReply(reply, enc: enc)
    }

    /// 只等下一帧通知，不发送任何数据（对齐 Android：SET_PWD 后被动等车端按键确认）。
    public func awaitNotify(timeoutSeconds: Double) async throws -> [UInt8]? {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        guard let reply = try await sendAndWait(nil, timeoutSeconds: timeoutSeconds) else {
            log("RX 等待推送超时（\(Int(timeoutSeconds))s）")
            return nil
        }
        return try decodeSessionReply(reply, enc: enc)
    }

    /// 只加密发出，不等待应答（配对探测用）。
    public func sendSessionFireAndForget(_ plain: [UInt8]) throws {
        guard let enc = enc, sessionReady else { throw BFGError.sessionNotEstablished }
        let ctr = nextCounter()
        let encrypted = try enc.encryptSn(plain, counter: ctr)
        log("TX ctr=\(ctr) \(Self.describe(plain))（不等回复）")
        try write(encrypted)
    }

    /// 进入/退出「丢弃收到的帧」模式（配对探测阶段）。
    public func setDiscardIncoming(_ discard: Bool) {
        discardIncoming = discard
    }

    private func decodeSessionReply(_ reply: [UInt8], enc: Encryption2) throws -> [UInt8] {
        let decoded = try enc.decryptSn(reply)
        log("RX \(reply.count)B ctr=\(decoded.counter) mac=\(decoded.macOk ? "OK" : "FAIL") → \(Self.hex(decoded.plain))")
        guard decoded.macOk else {
            throw BFGError.invalidFrame("会话应答 MAC 校验失败（车端返回帧无法用当前密钥解密，通常是密钥或计数器不同步）")
        }
        // 对齐 Android：nextCounter = max(nextCounter, rx.counter + 1)
        if decoded.counter + 1 > sendCounter {
            sendCounter = min(decoded.counter + 1, 0xFFFF)
        }
        return decoded.plain
    }

    private static func describe(_ plain: [UInt8]) -> String {
        // AUTH / SET_PWD 含身份与密钥，不打印内容
        if plain.count >= 6, plain[5] == 0x5D || plain[5] == 0x5C {
            let cmd = plain[5] == 0x5D ? "AUTH" : "SET_PWD"
            return "\(cmd) \(plain.count)B（内容已隐藏）"
        }
        return Self.hex(plain)
    }

    // MARK: - 扫描（只收录 14 位 SN 的车辆）

    /// 扫描附近 BLE 设备，只保留名字含 14 位 SN 的车辆。
    ///
    /// 两个来源合并：
    /// 1. `scanForPeripherals` —— 正在广播的车
    /// 2. `retrieveConnectedPeripherals(withServices:)` —— 已被系统蓝牙连上的车
    public func scanForDevices(timeout: TimeInterval = 12) async throws -> [DiscoveredDevice] {
        try await waitForBluetoothReady()

        discovered.removeAll()
        discoveredPeripherals.removeAll()
        scanStopped = false

        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUuid])
        log("系统蓝牙已连接的九号通道设备：\(connected.count) 台")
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
        if let old = discovered[id], old.systemConnected, !systemConnected { return }
        discovered[id] = DiscoveredDevice(id: id, name: sn, rawName: original, rssi: rssi,
                                          systemConnected: systemConnected)
        discoveredPeripherals[id] = peripheral
    }

    /// 从名字里抽 14 位 SN（允许「九号电动 4LDAG2629J0590」这类前后缀）。
    /// 名字里抽不到时，再在广播原始字节里找一段 14 位纯字母数字的 ASCII。
    public static func extractFourteenCharSN(_ rawName: String?, advBytes: [UInt8]? = nil) -> String? {
        if let rawName = rawName {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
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
            guard slice.allSatisfy({
                (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
            }) else { continue }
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

        tx = nil
        rx = nil
        notifyReady = false
        pendingContinuation = nil
        pendingBuffer = []

        self.peripheral = peripheral
        peripheral.delegate = self

        if peripheral.state != .connected {
            log("发起 BLE 连接 → \(rawName)")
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
        } else {
            log("该设备已由系统蓝牙连接，直接接管")
        }

        try await discoverServices()
        try await waitNotifyReady()
        log("GATT 就绪：TX/RX 已找到，通知已开启")
        return rawName
    }

    private func waitForBluetoothReady() async throws {
        if central.state == .poweredOn { return }
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if central.state == .poweredOn { return }
        }
        throw BFGError.invalidFrame("蓝牙未就绪（请在 设置 → 蓝牙 中打开）")
    }

    private func discoverServices() async throws {
        log("发现 GATT 服务…")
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

    private func waitNotifyReady() async throws {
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

    // MARK: - 发送与接收

    /// payload 为 nil 时只等待下一帧通知，不发送。
    ///
    /// 关键：先挂好 continuation 再写数据，避免车端回得极快时通知先到、
    /// 没有 continuation 接住而被丢弃。
    private func sendAndWait(_ payload: [UInt8]?, timeoutSeconds: Double = 5) async throws -> [UInt8]? {
        guard peripheral != nil else {
            throw BFGError.invalidFrame("未连接到车辆")
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[UInt8]?, Error>) in
            pendingContinuation = cont
            pendingBuffer = []

            if let payload = payload {
                do {
                    try write(payload)
                } catch {
                    pendingContinuation = nil
                    cont.resume(throwing: error)
                    return
                }
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(timeoutSeconds, 0.1) * 1_000_000_000))
                guard let self = self else { return }
                if let c = self.pendingContinuation {
                    self.pendingContinuation = nil
                    c.resume(returning: nil)
                }
            }
        }
    }

    private func write(_ payload: [UInt8]) throws {
        guard let tx = tx, let peripheral = peripheral else {
            throw BFGError.invalidFrame("TX 特征未就绪")
        }
        // 对齐 Android：TX 支持「无响应写」就用它，否则用「有响应写」。
        let useWithoutResponse = tx.properties.contains(.writeWithoutResponse)
        let writeType: CBCharacteristicWriteType = useWithoutResponse ? .withoutResponse : .withResponse
        let maxLength = max(1, peripheral.maximumWriteValueLength(for: writeType))

        var offset = 0
        while offset < payload.count {
            let end = min(offset + maxLength, payload.count)
            let chunk = Array(payload[offset..<end])
            peripheral.writeValue(Data(chunk), for: tx, type: writeType)
            offset = end
        }
    }

    private func handleNotify(_ data: Data) {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return }

        let h = Self.hex(bytes)
        let now = Date().timeIntervalSince1970
        if h == lastNotifyHex && now - lastNotifyAt < 0.15 { return }
        lastNotifyHex = h
        lastNotifyAt = now

        // 配对探测阶段不消费任何回包（原版在此状态直接 return）
        if discardIncoming {
            log("RX \(bytes.count)B（探测阶段，丢弃）")
            return
        }

        pendingBuffer.append(contentsOf: bytes)

        // 一次通知就是一整帧（对齐 Android handleNotify）
        guard let continuation = pendingContinuation else {
            log("RX（无等待者，丢弃）\(bytes.count)B")
            pendingBuffer = []
            return
        }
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
        log("蓝牙状态：\(central.state.rawValue)")
    }

    /// 扫描到外设：名字（或广播原始字节）里含 14 位 SN 才收录。
    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name

        var advBytes: [UInt8] = []
        if let d = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            advBytes.append(contentsOf: [UInt8](d))
        }
        if let m = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for v in m.values { advBytes.append(contentsOf: [UInt8](v)) }
        }

        register(peripheral: peripheral, rawName: name, rssi: RSSI.intValue,
                 systemConnected: false, advBytes: advBytes.isEmpty ? nil : advBytes)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("BLE 已连接")
        connectedContinuation?.resume()
        connectedContinuation = nil
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectedContinuation?.resume(throwing: BFGError.invalidFrame("连接失败：\(error?.localizedDescription ?? "未知")"))
        connectedContinuation = nil
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("BLE 已断开 \(error?.localizedDescription ?? "")")
        // 断连后会话失效，必须清掉，否则下次读取会误以为还有会话而不重新握手
        sessionReady = false
        notifyReady = false
        tx = nil
        rx = nil
        if let c = pendingContinuation {
            pendingContinuation = nil
            c.resume(throwing: BFGError.invalidFrame("车辆断开连接"))
        }
        if let c = connectedContinuation {
            connectedContinuation = nil
            c.resume(throwing: BFGError.invalidFrame("连接中断"))
        }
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
                log("TX 特征属性=0x\(String(char.properties.rawValue, radix: 16))")
            } else if char.uuid == Self.rxUuid {
                rx = char
                peripheral.setNotifyValue(true, for: char)
            }
        }

        guard tx != nil && rx != nil else {
            serviceDiscoveredContinuation?.resume(throwing: BFGError.invalidFrame("缺少 TX 或 RX 特征"))
            serviceDiscoveredContinuation = nil
            return
        }

        serviceDiscoveredContinuation?.resume()
        serviceDiscoveredContinuation = nil
    }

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
