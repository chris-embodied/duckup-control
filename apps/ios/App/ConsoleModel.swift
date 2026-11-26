import Foundation
import SwiftUI

struct DuckStatus {
    let walkModel: String?
    let isDuckBase: Bool
    let readOnlyBase: Bool
    let baseHomeKey: String?
    let baseHomeReady: Bool
    let baseHomeState: String?
    let observationVersion: Int
    let health: [String: Any]
    let sensorsFresh: Bool?
    let fallen: Bool?
    let homed: Bool?
    let policy: String?
    let armed: Bool
    let enabled: Bool
    let continuousControl: Bool
    let relaxWithoutOwner: Bool
    let relaxState: String?
    let moveLimits: Velocity?
    let skills: [String]?
    let actionControls: Bool
    let seatedStand: Bool
    let sitting: Bool
    let expressions: [String: String]
    let zeroApplied: Bool?

    init(_ payload: [String: Any], bridged: Bool) {
        walkModel = payload["walk_model"] as? String
        readOnlyBase = bridged && payload["read_only"] as? Bool == true
        isDuckBase = readOnlyBase || payload["duck_base"] as? Bool == true
        baseHomeKey = payload["base_home_key"] as? String
        baseHomeReady = payload["base_home_ready"] as? Bool == true
        baseHomeState = payload["base_home_state"] as? String
        observationVersion = bridged ? (payload["observation_version"] as? Int ?? 0) : 0
        health = bridged ? payload["health"] as? [String: Any] ?? [:] : payload
        sensorsFresh = payload["fresh"] as? Bool
        fallen = payload["fallen"] as? Bool
        homed = payload["homed"] as? Bool
        policy = payload["policy"] as? String
        armed = payload["armed"] as? Bool == true
        enabled = payload["enabled"] as? Bool == true
        continuousControl = payload["continuous_control"] as? Bool == true
        relaxWithoutOwner = payload["relax_without_owner"] as? Bool == true
        relaxState = payload["relax_state"] as? String
        moveLimits = Velocity(bridgeLimits: payload["move_limits"] as? [String: Double])
        actionControls = payload["action_controls"] as? Int == 1
        seatedStand = payload["seated_stand"] as? Bool == true
        sitting = payload["sitting"] as? Bool == true
        expressions = payload["expressions"] as? [String: String] ?? [:]
        zeroApplied = payload["zero_applied"] as? Bool
        skills = payload["skills"] as? [String]
    }

    var busErrors: Int? { (health["bus"] as? [String: Any])?["consecutive_errors"] as? Int }
    var imuReady: Bool? { (health["imu"] as? [String: Any])?["ready"] as? Bool }
    var healthy: Bool { health["healthy"] as? Bool == true }
    var volts: Double? { (health["battery"] as? [String: Any])?["volts"] as? Double }
    var motorTemperature: Double? { (health["motors"] as? [String: Any])?["max_c"] as? Double }
    var boardTemperature: Double? { health["cpu_temp_c"] as? Double }
    var hertz: Double? { (health["control_loop"] as? [String: Any])?["achieved_hz"] as? Double }
    var canArm: Bool { !readOnlyBase && sensorsFresh == true && fallen == false && healthy && busErrors == 0 && imuReady == true }
    var driving: Bool { policy == "walk" || policy == "stand" }
}

struct Velocity: Equatable {
    var x = 0.0
    var y = 0.0
    var yaw = 0.0
    static let legacyLimits = Velocity(x: 0.15, y: 0.10, yaw: 0.60)
    static let webLimits = Velocity(x: 0.30, y: 0.30, yaw: 1.50)

    init(x: Double = 0, y: Double = 0, yaw: Double = 0) {
        self.x = x
        self.y = y
        self.yaw = yaw
    }

    init?(bridgeLimits: [String: Double]?) {
        guard let x = bridgeLimits?["vx"], let y = bridgeLimits?["vy"], let yaw = bridgeLimits?["vyaw"],
              x.isFinite, y.isFinite, yaw.isFinite, x > 0, y > 0, yaw > 0 else {
            return nil
        }
        self = Velocity(x: min(x, Self.webLimits.x), y: min(y, Self.webLimits.y), yaw: min(yaw, Self.webLimits.yaw))
    }

    var params: [String: Any] { ["vx": x, "vy": y, "vyaw": yaw] }
}

enum RemoteAction: Equatable {
    case home, start, stand, relax, chirp, skill(String)
}

@MainActor
final class ConsoleModel: ObservableObject {
    @Published private(set) var status: DuckStatus?
    @Published private(set) var duckName = "我的机械鸭"
    @Published private(set) var message: String?
    @Published private(set) var intent = Velocity()
    @Published private(set) var stopping = false
    @Published private(set) var pendingAction: RemoteAction?
    @Published private(set) var supportsUnarmedRelax = false
    private var releasingControl = false
    @Published private(set) var active = true
    @Published private(set) var refreshingAfterResume = false
    @Published private(set) var held: String?
    @Published private(set) var sample = ObservationSample()
    var observing = false { didSet { if !observing { sample = ObservationSample() } } }
    private var waitingForZero = false

    private let bluetooth: Bluetooth
    private var operation: Operation = .idle
    private var generation = 0

    private enum Operation: Equatable { case idle, reading, command }

    init(bluetooth: Bluetooth) { self.bluetooth = bluetooth }

    func authenticate(_ credential: String, rememberRemote: Bool = false) async {
        guard operation == .idle else { return }
        operation = .reading
        defer { operation = .idle }
        let epoch = generation
        message = nil
        do {
            try await bluetooth.authenticate(credential, rememberRemote: rememberRemote)
            if bluetooth.mode == .kissqy {
                let info = try await bluetooth.vendor("system.info")
                if generation == epoch, let name = info["name"] as? String { duckName = name }
            }
            if generation == epoch { await readStatus() }
        } catch {
            message = error.localizedDescription
        }
    }

    func importOwnerKey(_ source: HomeCredential.Source, for id: String) async throws {
        let epoch = generation
        while operation != .idle, generation == epoch, bluetooth.authorized {
            try await Task.sleep(for: .milliseconds(30))
        }
        guard generation == epoch, bluetooth.authorized, pendingAction == nil else {
            throw WireError.refused("连接已变化，请重新选择鸭子")
        }
        operation = .reading
        defer { operation = .idle }
        try await bluetooth.importOwnerKey(source, for: id)
        await readStatus()
    }

    func linkLost() {
        generation += 1
        intent = Velocity()
        stopping = false
        releasingControl = false
        status = nil
        sample = ObservationSample()
        supportsUnarmedRelax = false
        refreshingAfterResume = false
        held = nil
        waitingForZero = false
        duckName = "我的机械鸭"
    }

    func sceneActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        bluetooth.setForeground(active)
        if !active {
            generation += 1
            sample = ObservationSample()
            // Invalidate any suspended arm → enable sequence and discard manual input.
            // Keep the BLE session, its credential and the last displayed status.
            if bluetooth.authorized && bluetooth.mode == .remote &&
                (status?.armed == true || pendingAction != nil || held != nil || intent != Velocity()) {
                stopping = true
            }
            intent = Velocity()
            held = nil
            waitingForZero = false
            refreshingAfterResume = bluetooth.authorized
        }
    }

    func controlAvailable(_ status: DuckStatus?) -> Bool {
        active && !refreshingAfterResume && bluetooth.authorized && bluetooth.mode == .remote && status?.canArm == true
    }

    var motionReady: Bool {
        controlAvailable(status) && status?.armed == true
            && status?.enabled == true && status?.driving == true
            && !stopping && pendingAction == nil
    }

    var canRelax: Bool {
        active && bluetooth.authorized && bluetooth.mode == .remote &&
            ((status?.baseHomeKey != nil && bluetooth.hasHomeKey) || supportsUnarmedRelax || status?.armed == true)
    }

    var selectedLimits: Velocity { status?.moveLimits ?? .legacyLimits }

    var canStand: Bool {
        controlAvailable(status) && status?.seatedStand == true && status?.sitting == true &&
            status?.policy == "sit" && status?.skills?.contains("sit_toggle") == true &&
            held == nil && intent == Velocity() && !stopping && pendingAction == nil
    }

    var actionsReady: Bool {
        status?.actionControls == true && motionReady && intent == Velocity()
    }

    func hold(_ name: String) {
        guard actionsReady, held == nil else { return }
        waitingForZero = false
        message = nil
        held = name
        Task {
            guard held == name, active, motionReady, operation == .idle else { return }
            await transmit("hold", params: ["name": name])
        }
    }

    func move(_ velocity: Velocity) {
        guard motionReady, held == nil else { return }
        if velocity == Velocity() { endGesture() }
        else if intent != velocity { waitingForZero = false; message = nil; intent = velocity }
    }

    func endGesture() {
        if held != nil || intent != Velocity() { requestStop(release: false) }
    }

    func requestStop(release: Bool = true) {
        held = nil
        intent = Velocity()
        guard bluetooth.authorized, bluetooth.mode == .remote, status?.armed == true else {
            if pendingAction != nil, bluetooth.authorized, bluetooth.mode == .remote {
                bluetooth.close("本次遥控已取消，请重新连接")
                linkLost()
                message = "已断开手机遥控。已发出的站姿调整可能仍在进行。"
                return
            }
            message = bluetooth.authorized && bluetooth.mode == .remote
                ? "本次没有手机遥控权，请重新申请"
                : "当前连接无法确认停止移动"
            return
        }
        stopping = true
        releasingControl = releasingControl || release
    }

    func operate(_ action: RemoteAction) async {
        guard pendingAction == nil, active, bluetooth.authorized, bluetooth.mode == .remote else { return }
        if action != .relax && refreshingAfterResume { return }
        if action == .relax {
            guard canRelax else { return }
            held = nil
            waitingForZero = false
            intent = Velocity()
            stopping = false
            releasingControl = false
        } else {
            guard !stopping, intent == Velocity(), held == nil else { return }
        }
        let epoch = generation
        pendingAction = action
        defer { pendingAction = nil }
        message = nil
        // Finish the in-flight request before sending the next signed command.
        while operation != .idle, actionIsCurrent(epoch) {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard operation == .idle, actionIsCurrent(epoch) else { return }
        operation = .command
        defer { operation = .idle }
        do {
            if let id = status?.baseHomeKey, status?.readOnlyBase == true {
                guard action == .relax || (action == .home && status?.baseHomeReady == true) else { return }
                _ = try await bluetooth.remote(action == .relax ? "base_relax" : "base_home", params: ["keyID": id])
                if generation == epoch { message = "已发出请求，等候关节反馈。" }
            } else if action == .relax {
                _ = try await bluetooth.remote("relax")
                if generation == epoch {
                    message = "卸力请求已发出，等待舵机确认。"
                }
            } else if action == .stand {
                guard controlAvailable(status), status?.seatedStand == true, status?.sitting == true else { return }
                if status?.armed != true {
                    _ = try await bluetooth.remote("arm")
                    guard actionIsCurrent(epoch) else { return }
                }
                _ = try await bluetooth.remote("stand")
                message = "已请求起身，等待主控回报站姿。"
            } else if case .skill(let name) = action {
                guard status?.armed == true, status?.enabled == true, status?.actionControls == true,
                      controlAvailable(status) else { return }
                _ = try await bluetooth.remote("skill", params: ["name": name])
                message = "主控已接收动作请求"
            } else if action == .chirp {
                guard status?.armed == true, status?.actionControls == true else { return }
                _ = try await bluetooth.remote("chirp")
                message = "主控已接收叫声请求"
            } else {
                guard controlAvailable(status), status?.policy != "homing" else { return }
                if action == .start {
                    guard status?.homed == true else { return }
                }
                if status?.armed != true {
                    _ = try await bluetooth.remote("arm")
                    guard actionIsCurrent(epoch) else { return }
                }
                _ = try await bluetooth.remote(action == .home ? "home" : "enable")
                if generation == epoch, action == .home { message = "正在调整起始站姿。" }
            }
        } catch {
            if generation == epoch {
                message = action == .relax ? "未确认卸力，请托稳机身并关闭电源。" : error.localizedDescription
            }
        }
        if actionIsCurrent(epoch) { await readStatus() }
    }

    private func actionIsCurrent(_ epoch: Int) -> Bool {
        generation == epoch && active && bluetooth.authorized && !stopping && !Task.isCancelled
    }

    func updateStatus() async {
        guard operation == .idle, pendingAction == nil, intent == Velocity(), held == nil, !stopping,
              active, bluetooth.authorized else { return }
        operation = .reading
        defer { operation = .idle }
        await readStatus()
    }

    private func readStatus() async {
        let epoch = generation
        let bridged = bluetooth.mode == .remote
        do {
            let result = if bridged { try await bluetooth.remote("status") }
                else { try await bluetooth.vendor("robot.health") }
            guard active, generation == epoch, bluetooth.authorized else { return }
            refreshingAfterResume = false
            let now = DuckStatus(result, bridged: bridged)
            bluetooth.receivedForegroundStatus(isDuckBase: now.isDuckBase)
            supportsUnarmedRelax = now.relaxWithoutOwner
            if bridged, status?.armed == true, !now.armed, now.relaxState == nil {
                message = "本次遥控已结束。"
            }
            if now.relaxState != status?.relaxState {
                switch now.relaxState {
                case "pending": message = "卸力请求已发出，等待舵机确认。"
                case "confirmed": message = "舵机已回报卸力。"
                case "unconfirmed": message = "未收到舵机卸力确认，请托稳机身并关闭电源。"
                default: break
                }
            }
            if now.homed == true && now.policy != "homing" && status?.homed != true && now.armed {
                message = nil
            }
            if status?.sitting == true && !now.sitting && now.driving && now.canArm {
                message = "主控已回到站立／行走模式。"
            }
            status = now
            if waitingForZero && now.zeroApplied == true {
                message = "主控已回报零速度，舵机继续支撑。"
                waitingForZero = false
            }
            if bridged, (!now.canArm || !now.armed), (intent != Velocity() || held != nil) { requestStop() }
        } catch {
            if generation == epoch {
                status = nil
                held = nil
                intent = Velocity()
                message = error.localizedDescription
            }
        }
    }

    // At most one in-flight request. A released gesture never leaves queued velocity writes.
    func pump() async {
        var nextRead = ContinuousClock.now
        var lastObserve = ContinuousClock.now
        while !Task.isCancelled {
            if (active || stopping) && bluetooth.authorized && operation == .idle {
                if stopping {
                    let release = releasingControl
                    await transmit(release ? "release" : "stop")
                    // A button press during the in-flight zero still needs to release control.
                    if release || !releasingControl {
                        stopping = false
                        releasingControl = false
                        if release { status = nil }
                    }
                    nextRead = .now
                } else if pendingAction == nil, let held {
                    await transmit("hold", params: ["name": held])
                } else if pendingAction == nil, intent != Velocity() {
                    await transmit("move", params: intent.params)
                } else if .now >= nextRead || refreshingAfterResume {
                    await updateStatus()
                    nextRead = .now + .seconds(1)
                } else if observing, pendingAction == nil, status?.observationVersion ?? 0 >= 1,
                          .now >= lastObserve + .milliseconds(220) {
                    let epoch = generation
                    operation = .reading
                    do {
                        let reply = try await bluetooth.remote("observe", params: sample.request)
                        if active, observing, generation == epoch { sample.receive(reply) }
                    } catch {
                        if active, observing, generation == epoch { sample = ObservationSample() }
                    }
                    operation = .idle
                    lastObserve = .now
                } else if pendingAction == nil, status?.actionControls == true, status?.armed == true,
                          status?.enabled == true, status?.canArm == true {
                    // V260 checks for recent neutral pad input before and during certain skills.
                    await transmit("idle")
                }
            }
            try? await Task.sleep(for: .milliseconds(bluetooth.mode == .remote ? 120 : 250))
        }
    }

    private func transmit(_ command: String, params: [String: Any] = [:]) async {
        operation = .command
        defer { operation = .idle }
        let epoch = generation
        do {
            _ = try await bluetooth.remote(command, params: params)
            if command == "stop", epoch == generation {
                waitingForZero = status?.actionControls == true
                message = waitingForZero ? "已发送零速度，等待主控回报。" : "主控已接收零速度。"
            }
            if command == "release", epoch == generation { message = "已发送零速度并退出遥控，舵机可能仍保持扭矩" }
        } catch WireError.refused(let reason) {
            guard epoch == generation else { return }
            held = nil
            intent = Velocity()
            message = WireError.refused(reason).localizedDescription
            if active { await readStatus() }
        } catch {
            guard epoch == generation else { return }
            intent = Velocity()
            // Closing on a failed motion reply lets the bridge revoke the session.
            bluetooth.close("遥控已中断，请重新连接")
            linkLost()
            message = "无法确认 \(command == "move" ? "移动" : "停止")，\(error.localizedDescription)"
        }
    }
}
