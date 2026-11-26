@preconcurrency import CoreBluetooth
import CryptoKit
import Foundation
import Security

enum Link: String, Hashable {
    case kissqy = "kissqy 状态"
    case remote = "蓝牙遥控"

    var service: CBUUID {
        CBUUID(string: self == .kissqy ? "6F5D2A10-3B47-4C8E-9A1F-2D7E8C4B6019" :
            "8574C501-404B-4843-AF14-5195053B00A8")
    }

    var characteristic: CBUUID {
        CBUUID(string: self == .kissqy ? "6F5D2A11-3B47-4C8E-9A1F-2D7E8C4B6019" :
            "8574C502-404B-4843-AF14-5195053B00A8")
    }
}

struct NearbyDuck: Identifiable {
    let peripheral: CBPeripheral
    let link: Link
    let name: String
    var id: String { "\(peripheral.identifier.uuidString)-\(link)" }
}

private enum RemoteCredentials {
    private static func query(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.microduck.iphone.remote",
            kSecAttrAccount as String: id.uuidString
        ]
    }

    // On upgrades the previous version saved the credential, but no preferred device.
    static func onlySavedDevice() -> UUID? {
        let request: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.microduck.iphone.remote",
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]], rows.count == 1,
              let account = rows.first?[kSecAttrAccount as String] as? String else { return nil }
        return UUID(uuidString: account)
    }

    static func read(for id: UUID) -> String? {
        var attributes = query(for: id)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ credential: String, for id: UUID) -> Bool {
        let attributes = query(for: id)
        let values: [String: Any] = [
            kSecValueData as String: Data(credential.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        return SecItemAdd(attributes.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ id: UUID) -> Bool {
        let status = SecItemDelete(query(for: id) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// Installed locally on the owner's phone. Public observation pairing never grants motor access.
enum HomeCredential {
    enum Source {
        case file(URL)
        case code(String)
    }

    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.microduck.iphone.home", kSecAttrAccount as String: id]
    }

    private static func readFile(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard properties.isRegularFile == true, (64...66).contains(properties.fileSize ?? 0) else {
            throw WireError.refused("请选择配置 DuckUp 时保存的 duck-home.key 文件")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 67) ?? Data()
    }

    static func store(_ source: Source, for id: String) throws -> SymmetricKey {
        let bytes: Data
        switch source {
        case .file(let url): bytes = try Wire.ownerKeyBytes(readFile(url), for: id)
        case .code(let code): bytes = try Wire.ownerCodeBytes(code, for: id)
        }
        var item = query(id)
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard (status == errSecSuccess || status == errSecDuplicateItem), savedBytes(id) == bytes else {
            throw WireError.refused("钥匙未能存入本机钥匙串，请解锁 iPhone 后重试")
        }
        return SymmetricKey(data: bytes)
    }

    private static func savedBytes(_ id: String) -> Data? {
        var read = query(id)
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(read as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, data.count == 32 else { return nil }
        return data
    }

    static func key(for id: String) -> SymmetricKey? {
        guard id.count == 16 else { return nil }
        // Keep the one-time staging path used by earlier builds.
        let staging = URL.cachesDirectory.appendingPathComponent("duck-home.key")
        if FileManager.default.fileExists(atPath: staging.path), let key = try? store(.file(staging), for: id) {
            try? FileManager.default.removeItem(at: staging)
            return key
        }
        return savedBytes(id).map { SymmetricKey(data: $0) }
    }
}

@MainActor
final class Bluetooth: NSObject, ObservableObject {
    @Published private(set) var devices: [NearbyDuck] = []
    @Published private(set) var mode: Link?
    @Published private(set) var phase = "选择附近的鸭子"
    @Published private(set) var awaitingCredential = false
    @Published private(set) var authorized = false
    @Published private(set) var apiVersion: Int?
    @Published private(set) var busy = false

    private var central: CBCentralManager?
    private var peer: CBPeripheral?
    private var pipe: CBCharacteristic?
    private var buffer = LineBuffer()
    private var key: SymmetricKey?
    private(set) var ownerKeyID: String?
    @Published private(set) var hasHomeKey = false
    private var supportsOwnerSession = false
    private var nonce: String?
    private var serial = 0
    private var pending: Pending?
    private var timer: Task<Void, Never>?
    private var connectionTimer: Task<Void, Never>?
    private var usingSavedKey = true
    private var foreground = true
    private var resumeTarget: NearbyDuck?

    private let preferredKey = "bluetooth.rememberedDuckBase"
    private var restoreID: UUID?
    private var retryTask: Task<Void, Never>?
    private var retries = 0
    private var checkedRecoveryPreference = false

    func start() {
        guard central == nil else { return }
        if let preferred = UserDefaults.standard.string(forKey: preferredKey) {
            restoreID = UUID(uuidString: preferred)
        } else {
            restoreID = RemoteCredentials.onlySavedDevice()
        }
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value, let peer, let mode {
            resumeTarget = NearbyDuck(peripheral: peer, link: mode, name: peer.name ?? "机械鸭")
        }
        if value {
            reconnectIfNeeded()
            if peer == nil, resumeTarget == nil, restoreID != nil, central?.state == .poweredOn { startScan() }
        }
    }

    func receivedForegroundStatus(isDuckBase: Bool) {
        guard foreground, authorized, let peer, let mode else { return }
        retries = 0
        guard isDuckBase, mode == .remote else {
            resumeTarget = nil
            return
        }
        guard !checkedRecoveryPreference else { return }
        checkedRecoveryPreference = true
        if RemoteCredentials.read(for: peer.identifier) != nil {
            resumeTarget = NearbyDuck(peripheral: peer, link: mode, name: "Duck Base")
            UserDefaults.standard.set(peer.identifier.uuidString, forKey: preferredKey)
            usingSavedKey = true
        } else {
            resumeTarget = nil
        }
    }

    func disconnectByUser() {
        cancelRecovery()
        UserDefaults.standard.set("", forKey: preferredKey)
        close()
    }

    private func reconnectIfNeeded() {
        guard foreground, let target = resumeTarget, peer == nil, central?.state == .poweredOn,
              retryTask == nil, retries < 3 else { return }
        retries += 1
        retryTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(retries))
            guard !Task.isCancelled else { return }
            retryTask = nil
            guard foreground, peer == nil, central?.state == .poweredOn,
                  resumeTarget?.id == target.id else { return }
            if target.peripheral.state == .disconnecting {
                reconnectIfNeeded()
            } else {
                beginConnection(target, usingSavedKey: usingSavedKey)
            }
        }
    }

    private func cancelRecovery() {
        restoreID = nil
        resumeTarget = nil
        retries = 0
        retryTask?.cancel()
        retryTask = nil
    }

    private struct Pending {
        let continuation: CheckedContinuation<[String: Any], Error>
        let accept: ([String: Any]) -> Bool
        let frame: Data
        var offset = 0
        var writeAcknowledged = false
        var reply: [String: Any]?
    }

    func scan() {
        cancelRecovery()
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
            phase = "正在启动蓝牙"
        } else {
            startScan()
        }
    }

    private func startScan() {
        guard let central else { return }
        switch central.state {
        case .poweredOn:
            devices.removeAll()
            central.scanForPeripherals(
                withServices: [Link.kissqy.service, Link.remote.service],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
            phase = "正在寻找附近的鸭子"
        case .poweredOff: phase = "请在设置中打开蓝牙"
        case .unauthorized: phase = "请在设置中允许蓝牙访问"
        case .unsupported: phase = "此设备不支持蓝牙连接"
        default: phase = "蓝牙正在准备"
        }
    }

    func connect(_ duck: NearbyDuck, usingSavedKey: Bool = true) {
        cancelRecovery()
        beginConnection(duck, usingSavedKey: usingSavedKey)
    }

    private func beginConnection(_ duck: NearbyDuck, usingSavedKey: Bool) {
        close("正在连接 \(duck.name)", recover: false)
        central?.stopScan()
        self.usingSavedKey = usingSavedKey
        mode = duck.link
        peer = duck.peripheral
        duck.peripheral.delegate = self
        central?.connect(duck.peripheral)
        connectionTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.close("连接超时")
        }
    }

    func close(_ message: String = "蓝牙连接已断开", recover: Bool = true) {
        let oldPeer = peer
        peer = nil
        if let oldPeer { central?.cancelPeripheralConnection(oldPeer) }
        central?.stopScan()
        connectionTimer?.cancel()
        awaitingCredential = false
        checkedRecoveryPreference = false
        authorized = false
        mode = nil
        apiVersion = nil
        key = nil
        ownerKeyID = nil
        hasHomeKey = false
        supportsOwnerSession = false
        nonce = nil
        pipe = nil
        buffer = LineBuffer()
        finish(.failure(WireError.disconnected))
        phase = message
        if recover { reconnectIfNeeded() }
    }

    var savedRemoteCredential: String? {
        guard mode == .remote, usingSavedKey, let id = peer?.identifier else { return nil }
        return RemoteCredentials.read(for: id)
    }

    func hasSavedCredential(for duck: NearbyDuck) -> Bool {
        duck.link == .remote && RemoteCredentials.read(for: duck.peripheral.identifier) != nil
    }

    func forgetCredential(for duck: NearbyDuck) {
        guard duck.link == .remote else { return }
        if UserDefaults.standard.string(forKey: preferredKey) == duck.peripheral.identifier.uuidString {
            UserDefaults.standard.set("", forKey: preferredKey)
        }
        if restoreID == duck.peripheral.identifier || resumeTarget?.id == duck.id { cancelRecovery() }
        phase = RemoteCredentials.forget(duck.peripheral.identifier) ? "已移除此遥控桥的本机配对" : "本机配对无法移除，请再试一次"
    }

    func authenticate(_ credential: String, rememberRemote: Bool = false) async throws {
        guard awaitingCredential, let mode, let connectedPeer = peer else { throw WireError.disconnected }
        var stored = true
        switch mode {
        case .kissqy:
            guard credential.utf8.count == 6, credential.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw WireError.refused("请输入鸭子的 6 位 PIN")
            }
            let reply = try await vendor("system.authenticate", params: ["pin": credential])
            guard reply["authenticated"] as? Bool == true else { throw WireError.authentication }
        case .remote:
            guard let key = Wire.key(credential) else { throw WireError.refused("请输入 Duck Base 的 6 位配对码，或 Duck RC 的 64 位密钥") }
            let reply = try await exchange(Wire.frame(["hello": 1])) { $0["nonce"] is String }
            guard peer === connectedPeer, awaitingCredential else { throw WireError.disconnected }
            guard let nonce = reply["nonce"] as? String, Wire.isNonce(nonce) else { throw WireError.malformed }
            self.key = key
            self.nonce = nonce
            serial = 0
            let capabilities = try await remote("status")
            guard peer === connectedPeer, awaitingCredential else { throw WireError.disconnected }
            ownerKeyID = capabilities["base_home_key"] as? String
            supportsOwnerSession = capabilities["base_remote_version"] as? Int == 1
            if let id = ownerKeyID, let ownerKey = HomeCredential.key(for: id) {
                if supportsOwnerSession { try await openOwnerSession(ownerKey, peer: connectedPeer) }
                hasHomeKey = true
            }
        }
        guard peer === connectedPeer, awaitingCredential else { throw WireError.disconnected }
        if mode == .remote, rememberRemote {
            stored = RemoteCredentials.save(credential.trimmingCharacters(in: .whitespacesAndNewlines),
                                             for: connectedPeer.identifier)
        }
        authorized = true
        awaitingCredential = false
        phase = stored ? mode.rawValue + "已连接" : "已连接，本机未能记住配对密钥"
    }

    func importOwnerKey(_ source: HomeCredential.Source, for id: String) async throws {
        guard authorized, mode == .remote, let connectedPeer = peer, ownerKeyID == id else {
            throw WireError.refused("连接已变化，请重新选择鸭子")
        }
        let ownerKey = try HomeCredential.store(source, for: id)
        if supportsOwnerSession {
            do { try await openOwnerSession(ownerKey, peer: connectedPeer) }
            catch {
                if peer === connectedPeer { close("钥匙已保存，请重新连接以验证遥控") }
                throw error
            }
        }
        hasHomeKey = true
    }

    private func openOwnerSession(_ ownerKey: SymmetricKey, peer connectedPeer: CBPeripheral) async throws {
        let reply = try await exchange(Wire.frame(["hello": 1, "profile": "control"])) { $0["nonce"] is String }
        guard peer === connectedPeer else { throw WireError.disconnected }
        guard let challenge = reply["nonce"] as? String, Wire.isNonce(challenge) else { throw WireError.malformed }
        key = ownerKey
        nonce = challenge
        serial = 0
        let confirmed = try await remote("status")
        guard peer === connectedPeer else { throw WireError.disconnected }
        guard confirmed["duck_base"] as? Bool == true, confirmed["action_controls"] as? Int == 1 else {
            throw WireError.authentication
        }
    }

    func vendor(_ method: String, params: [String: Any]? = nil) async throws -> [String: Any] {
        serial += 1
        let id = serial
        var request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        request["params"] = params
        let response = try await exchange(Wire.frame(request)) { $0["id"] as? Int == id }
        if let error = response["error"] as? [String: Any] {
            throw WireError.refused(error["message"] as? String ?? "设备拒绝读取")
        }
        guard let result = response["result"] as? [String: Any] else { throw WireError.malformed }
        return result
    }

    func remote(_ command: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let key, let nonce else { throw WireError.authentication }
        guard !busy else { throw WireError.busy }
        serial += 1
        let seq = serial
        var body = params
        if command == "base_home" || command == "base_relax" {
            guard let id = body.removeValue(forKey: "keyID") as? String, let secret = HomeCredential.key(for: id) else {
                serial -= 1
                throw WireError.refused("此 iPhone 尚未配置动作密钥")
            }
            let data = Data("duck-base/home/v1:\(nonce):\(seq):\(command)".utf8)
            body["proof"] = HMAC<SHA256>.authenticationCode(for: data, using: secret)
                .map { String(format: "%02x", $0) }.joined()
        }
        body["command"] = command
        let response = try await exchange(Wire.request(body, key: key, nonce: nonce, seq: seq)) {
            $0["seq"] as? Int == seq
        }
        let result: [String: Any]
        do {
            result = try Wire.response(response, key: key, nonce: nonce, seq: seq)
        } catch {
            close("遥控设备校验失败，请重新连接")
            throw error
        }
        if let reason = result["error"] as? String { throw WireError.refused(reason) }
        guard let data = result["result"] as? [String: Any] else { throw WireError.malformed }
        return data
    }

    private func exchange(_ frame: Data, accept: @escaping ([String: Any]) -> Bool) async throws -> [String: Any] {
        guard peer != nil, pipe?.isNotifying == true else { throw WireError.disconnected }
        guard pending == nil else { throw WireError.busy }
        return try await withCheckedThrowingContinuation { continuation in
            pending = Pending(continuation: continuation, accept: accept, frame: frame)
            busy = true
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.finish(.failure(WireError.timeout))
                self.close("设备响应超时，请重新连接")
            }
            sendChunk()
        }
    }

    private func sendChunk() {
        guard let pending, let peer, let pipe, pending.offset < pending.frame.count else { return }
        // Bound each acknowledged write to one ATT payload. Long writes may
        // arrive as prepare writes with offsets rather than ordinary fragments.
        let maximum = min(512, peer.maximumWriteValueLength(for: .withoutResponse),
                          peer.maximumWriteValueLength(for: .withResponse))
        guard maximum > 0 else {
            close("蓝牙协商失败")
            return
        }
        let next = min(pending.frame.count, pending.offset + maximum)
        let chunk = Data(pending.frame[pending.offset..<next])
        self.pending?.offset = next
        peer.writeValue(chunk, for: pipe, type: .withResponse)
    }

    private func finish(_ result: Result<[String: Any], Error>) {
        timer?.cancel()
        let continuation = pending?.continuation
        pending = nil
        busy = false
        continuation?.resume(with: result)
    }
}

extension Bluetooth: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            close()
        } else if resumeTarget != nil {
            reconnectIfNeeded()
            return
        }
        if foreground { startScan() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        for link in [Link.remote, .kissqy] where services.contains(link.service) {
            let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Microduck"
            let duck = NearbyDuck(peripheral: peripheral, link: link, name: name)
            if !devices.contains(where: { $0.id == duck.id }) { devices.append(duck) }
            if foreground, peer == nil, link == .remote, name == "Duck Base",
               restoreID == peripheral.identifier, hasSavedCredential(for: duck) {
                restoreID = nil
                resumeTarget = duck
                beginConnection(duck, usingSavedKey: true)
                return
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peer == peripheral, let mode else { return }
        peripheral.discoverServices([mode.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peer == peripheral { close("蓝牙连接失败，可重新扫描") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if peer == peripheral { close() }
        reconnectIfNeeded()
    }
}

extension Bluetooth: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peer == peripheral, let mode else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == mode.service }), error == nil else {
            close("未找到所选蓝牙服务")
            return
        }
        peripheral.discoverCharacteristics([mode.characteristic], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peer == peripheral, let mode else { return }
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == mode.characteristic }),
              error == nil else {
            close("未找到机器人通信接口")
            return
        }
        pipe = characteristic
        if mode == .kissqy { peripheral.readValue(for: characteristic) }
        else { peripheral.setNotifyValue(true, for: characteristic) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peer == peripheral, pipe == characteristic else { return }
        guard characteristic.isNotifying, error == nil else {
            close("无法订阅机器人响应")
            return
        }
        connectionTimer?.cancel()
        awaitingCredential = true
        phase = "等待输入连接凭据"
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer == peripheral, pipe == characteristic else { return }
        if error != nil {
            close("蓝牙写入失败")
        } else if let pending, pending.offset == pending.frame.count {
            self.pending?.writeAcknowledged = true
            if let reply = pending.reply { finish(.success(reply)) }
        } else {
            sendChunk()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer == peripheral, pipe == characteristic else { return }
        guard let data = characteristic.value, error == nil else {
            close("无法读取蓝牙响应")
            return
        }
        if mode == .kissqy, !characteristic.isNotifying {
            guard data.count == 1, let version = data.first else { close("无法识别 kissqy 接口版本"); return }
            apiVersion = Int(version)
            peripheral.setNotifyValue(true, for: characteristic)
            return
        }
        do {
            for line in try buffer.append(data) {
                guard let message = try? Wire.object(line), let pending,
                      pending.accept(message) else { continue }
                if pending.writeAcknowledged { finish(.success(message)) }
                else { self.pending?.reply = message }
            }
        } catch {
            // A stale notification at subscribe time can contain a partial previous reply.
            // Newline framing lets the next complete response be consumed independently.
            if authorized, mode == .remote { close("遥控响应格式错误") }
        }
    }
}
