import SwiftUI
import UniformTypeIdentifiers

enum DuckStyle {
    static let ink = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.38, green: 0.87, blue: 0.81, alpha: 1)
            : UIColor(red: 0.0, green: 0.33, blue: 0.34, alpha: 1)
    })
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let panel = Color(red: 0.035, green: 0.24, blue: 0.26)
    static let brass = Color(red: 1, green: 0.75, blue: 0.19)
}

struct DuckGroupStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            configuration.label.font(.headline).foregroundStyle(DuckStyle.ink)
            configuration.content
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(DuckStyle.surface, in: RoundedRectangle(cornerRadius: 18))
    }
}

@main
struct DuckApp: App {
    var body: some Scene { WindowGroup { ConsoleView() } }
}

@MainActor
struct ConsoleView: View {
    @StateObject private var bluetooth: Bluetooth
    @StateObject private var model: ConsoleModel
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var tab = 0
    @State private var credential = ""
    @State private var rememberRemote = true
    @State private var confirmHome = false
    @State private var chosenSkill: String?
    @State private var confirmRelax = false
    @State private var actionCategory = "互动"
    private struct ScanTarget: Identifiable { let id: String }
    @State private var scanTarget: ScanTarget?
    @State private var fileAfterScan = false
    @State private var pickingOwnerKey = false
    @State private var importKeyID: String?
    @State private var keyFeedback: String?
    @State private var tryingSavedPair = false
    @State private var stick = CGSize.zero
    @State private var heldDirection: DriveDirection?
    @State private var liftBeforeDrive = false
    private var driveTouch: Bool { stickDown || leftDown || rightDown || shiftLeftDown || shiftRightDown }
    @GestureState private var stickDown = false
    @GestureState private var leftDown = false
    @GestureState private var rightDown = false
    @GestureState private var shiftLeftDown = false
    @GestureState private var shiftRightDown = false
    private let remoteTint = DuckStyle.ink
    private let joystickSize: CGFloat = 172
    private let joystickTravel: CGFloat = 48

    private enum DriveDirection {
        case turnLeft, turnRight, shiftLeft, shiftRight
    }

    init() {
        let link = Bluetooth()
        _bluetooth = StateObject(wrappedValue: link)
        _model = StateObject(wrappedValue: ConsoleModel(bluetooth: link))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 7) {
                    Image("DuckMark").resizable().scaledToFit().frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
                    Text("鸭控台").font(.headline.weight(.bold))
                }
                Spacer()
                Button {
                    tab = 3
                } label: {
                    Label(connectionLabel, systemImage: "dot.radiowaves.left.and.right")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 11).padding(.vertical, 7)
                        .background(remoteTint.opacity(0.09), in: Capsule())
                        .frame(minHeight: 44)
                }
                if model.canRelax { relaxButton }
            }
            .padding(.horizontal, 20)
            if let status = model.status, status.fallen == true || !status.healthy || status.sensorsFresh == false {
                Button { cancelGesture(); tab = 2 } label: {
                    Label(status.fallen == true ? "鸭子已跌倒，请托稳扶正" : "传感器反馈异常，查看状态",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.plain).background(.orange.opacity(0.16))
            }
            Group {
                switch tab {
                case 1: actionsPage
                case 2: observePage
                case 3: devicePage
                default: remotePage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 0) {
                tabButton("遥控", icon: "gamecontroller", index: 0)
                tabButton("动作", icon: "sparkles", index: 1)
                tabButton("观察", icon: "waveform.path", index: 2)
                tabButton("设备", icon: "antenna.radiowaves.left.and.right", index: 3)
            }
            .padding(.horizontal, 10)
            .background(.regularMaterial)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .tint(remoteTint)
        .groupBoxStyle(DuckGroupStyle())
        .task { bluetooth.start(); await model.pump() }
        .onChange(of: tab) { _, next in cancelGesture(); model.observing = next == 2 }
        .onChange(of: motionReady) { _, ready in if !ready { cancelGesture() } }
        .onChange(of: driveTouch) { _, down in if !down { liftBeforeDrive = false } }
        .onChange(of: stickDown) { _, down in
            if !down && heldDirection == nil { cancelGesture() }
        }
        .onChange(of: leftDown) { _, down in if !down && heldDirection == .turnLeft { cancelGesture() } }
        .onChange(of: rightDown) { _, down in if !down && heldDirection == .turnRight { cancelGesture() } }
        .onChange(of: shiftLeftDown) { _, down in if !down && heldDirection == .shiftLeft { cancelGesture() } }
        .onChange(of: shiftRightDown) { _, down in if !down && heldDirection == .shiftRight { cancelGesture() } }
        .onChange(of: scene) { _, phase in
            if phase != .active { cancelGesture() }
            model.sceneActive(phase == .active)
        }
        .onChange(of: bluetooth.authorized) { _, ready in
            if !ready { model.linkLost(); keyFeedback = nil }
        }
        .onChange(of: bluetooth.awaitingCredential) { _, ready in
            if ready, let saved = bluetooth.savedRemoteCredential {
                tryingSavedPair = true
                Task {
                    await model.authenticate(saved)
                    tryingSavedPair = false
                }
            }
        }
        .sheet(item: $scanTarget, onDismiss: {
            if fileAfterScan {
                fileAfterScan = false
                pickingOwnerKey = true
            }
        }) { target in
            OwnerKeyScanner(accept: { code in
                try await model.importOwnerKey(.code(code), for: target.id)
                keyFeedback = "遥控钥匙已存入这部 iPhone。"
                scanTarget = nil
            }, useFile: {
                importKeyID = target.id
                fileAfterScan = true
                scanTarget = nil
            })
        }
        .fileImporter(isPresented: $pickingOwnerKey, allowedContentTypes: [UTType(filenameExtension: "key") ?? .data, .data]) { selection in
            guard let id = importKeyID else { return }
            importKeyID = nil
            switch selection {
            case .success(let url):
                Task {
                    do {
                        try await model.importOwnerKey(.file(url), for: id)
                        keyFeedback = "遥控钥匙已存入这部 iPhone。"
                    } catch {
                        keyFeedback = error.localizedDescription
                    }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { keyFeedback = "无法打开所选文件，请重试。" }
            }
        }
        .confirmationDialog(chosenSkill.map(skillLabel) ?? "动作", isPresented: Binding(
            get: { chosenSkill != nil }, set: { if !$0 { chosenSkill = nil } }),
            titleVisibility: .visible, presenting: chosenSkill) { skill in
            Button("执行" + skillLabel(skill)) { send(.skill(skill)) }
            Button("取消", role: .cancel) {}
        } message: { skill in
            Text(skill.hasPrefix("roller") ? "此动作需要对应轮足硬件。确认已安装后再执行。" : "请确认鸭子周围留有动作空间。")
        }
        .alert("让鸭子进入起始站姿？", isPresented: $confirmHome) {
            Button("取消", role: .cancel) {}
            Button("准备站姿") { send(.home) }
        } message: {
            Text("托稳机身后再继续，腿部关节会移动到 HOME 位置。")
        }
        .alert("舵机卸力", isPresented: $confirmRelax) {
            Button("取消", role: .cancel) {}
            Button("确认卸力", role: .destructive) { send(.relax) }
        } message: {
            Text("卸力后鸭子会失去支撑。请先托住机身。")
        }
    }

    private var relaxButton: some View {
        Button(role: .destructive) {
            liftBeforeDrive = driveTouch
            cancelGesture()
            confirmRelax = true
        } label: {
            Text(model.pendingAction == .relax ? "正在卸力" : "卸力")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.09), in: Capsule())
                .frame(minWidth: 52, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .accessibilityLabel("舵机卸力")
        .disabled(model.pendingAction != nil)
    }

    private var connectionLabel: String {
        guard bluetooth.authorized else { return "未连接" }
        if model.status?.readOnlyBase == true && !bluetooth.hasHomeKey { return "观察已连接" }
        return bluetooth.mode == .remote ? "遥控已连接" : "只读连接"
    }

    private func tabButton(_ label: String, icon: String, index: Int) -> some View {
        Button { tab = index } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 18, weight: tab == index ? .semibold : .regular))
                    .frame(width: 52, height: 26)
                    .background(tab == index ? remoteTint.opacity(0.12) : Color.clear, in: Capsule())
                Text(label).font(.caption.weight(tab == index ? .bold : .regular))
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tab == index ? remoteTint : Color.secondary)
        .accessibilityLabel(label)
        .accessibilityAddTraits(tab == index ? [.isSelected] : [])
    }

    private var remotePage: some View {
        page("遥控", scrollEnabled: !motionReady || typeSize.isAccessibilitySize) {
            if model.status?.readOnlyBase == true {
                baseNotice
            } else if !bluetooth.authorized && bluetooth.mode == nil {
                connectionPrompt("连接你的机械鸭", hint: "给鸭子上电，打开手机蓝牙，即可在附近找到它。")
            } else {
                remoteStatusCard
            }
            if model.status?.armed == true && model.status?.enabled == true && model.status?.driving == true {
                VStack(spacing: 12) {
                    joystick.frame(maxWidth: .infinity)
                    HStack(spacing: 10) {
                        directionButton("左移", icon: "arrow.left", direction: .shiftLeft, pressed: $shiftLeftDown,
                                        velocity: Velocity(y: model.selectedLimits.y))
                        directionButton("右移", icon: "arrow.right", direction: .shiftRight, pressed: $shiftRightDown,
                                        velocity: Velocity(y: -model.selectedLimits.y))
                    }
                    HStack(spacing: 10) {
                        directionButton("左转", icon: "arrow.counterclockwise", direction: .turnLeft, pressed: $leftDown,
                                        velocity: Velocity(yaw: model.selectedLimits.yaw))
                        directionButton("右转", icon: "arrow.clockwise", direction: .turnRight, pressed: $rightDown,
                                        velocity: Velocity(yaw: -model.selectedLimits.yaw))
                    }
                }
                .padding(14)
                .background(DuckStyle.surface, in: RoundedRectangle(cornerRadius: 20))
                speedCard
            }
            if let message = model.message {
                Text(message)
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-feedback")
            }
        }
    }

    private func findDuck() {
        tab = 3
        if bluetooth.mode == nil { bluetooth.scan() }
    }

    private func connectionPrompt(_ title: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Image("DuckMark").resizable().scaledToFit().frame(width: 80, height: 80)
                .clipShape(RoundedRectangle(cornerRadius: 22)).accessibilityHidden(true)
            Text(title).font(.title2.bold()).foregroundStyle(.white)
            Text(hint).font(.subheadline).foregroundStyle(.white.opacity(0.88))
            Button(action: findDuck) {
                Label("查找鸭子", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(Color.black).background(DuckStyle.brass, in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(DuckStyle.panel, in: RoundedRectangle(cornerRadius: 22))
    }

    private var readOnlyConnected: Bool {
        bluetooth.authorized && bluetooth.mode == .kissqy
    }

    private var remoteStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: motionReady ? "gamecontroller.fill" : "gamecontroller")
                    .font(.title3).foregroundStyle(remoteTint)
                    .frame(width: 40, height: 40)
                    .background(remoteTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(remoteTitle).font(.title3.bold())
                    if let walk = model.status?.walkModel { Text("步态 · " + walk).font(.caption).foregroundStyle(.secondary) }
                    Text(remoteHint).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if model.status?.armed == true {
                    Button("退出") {
                        cancelGesture()
                        model.requestStop()
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("退出手机遥控")
                }
            }
            if readOnlyConnected {
                HStack {
                    Button("查看状态") { tab = 2 }.frame(minHeight: 44)
                    Spacer()
                    Button("连接设置") { tab = 3 }
                }
            } else if !bluetooth.authorized {
                remoteButton("继续连接") { tab = 3 }
            } else if model.pendingAction != nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 40)
            } else if model.status?.sitting == true, model.status?.seatedStand == true {
                standButton
            } else if model.controlAvailable(model.status), model.status?.policy != "homing",
                      !(model.status?.armed == true && model.status?.enabled == true) {
                if model.status?.homed == true {
                    remoteButton("开始遥控") { send(.start) }
                } else {
                    remoteButton("准备站姿") { confirmHome = true }
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private var standButton: some View {
        remoteButton(model.status?.armed == true ? "站起来" : "接管并站起来") { send(.stand) }
            .disabled(!model.canStand)
    }

    private func remoteButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.headline).frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
    }

    private var remoteTitle: String {
        guard bluetooth.authorized else { return "等待连接" }
        guard bluetooth.mode == .remote else { return "仅查看状态" }
        guard let status = model.status else { return "等待读取状态" }
        if model.refreshingAfterResume { return "正在刷新鸭子状态" }
        if status.fallen == true { return "请扶正鸭子" }
        if !status.canArm { return "遥控暂不可用" }
        if model.stopping { return "正在停止移动" }
        if model.pendingAction == .stand { return "正在起身" }
        if model.pendingAction == .relax { return "正在卸力" }
        if model.pendingAction == .home || status.policy == "homing" { return "正在调整站姿" }
        if model.pendingAction == .start { return "正在启用遥控" }
        if status.sitting { return "已坐下" }
        if motionReady { return "遥控中" }
        if status.armed && status.enabled { return "正在切换到步行" }
        return status.homed == true ? "站姿已就绪" : "先准备站姿"
    }

    private var remoteHint: String {
        guard bluetooth.authorized else { return "选择 Duck RC 连接后可遥控。" }
        if readOnlyConnected { return "查看状态，或在连接设置中切换到 Duck RC。" }
        if model.refreshingAfterResume { return "等待读取最新姿态。" }
        guard let status = model.status else { return "正在读取鸭子的实时反馈。" }
        if status.fallen == true { return "双脚放平并托稳机身。" }
        if !status.canArm { return "在「观察」中检查姿态传感器和舵机连接。" }
        if status.sitting { return "等动作结束，点「站起来」恢复站姿。" }
        if motionReady { return status.continuousControl ? "按住移动，松手停止" : "旧版遥控桥每次最多 20 秒" }
        if status.policy == "homing" || model.pendingAction == .home { return "请托稳机身，等待站姿到位。" }
        if status.homed != true { return "托稳机身，双脚平放，再点「准备站姿」。" }
        return "点「开始遥控」后，用摇杆移动。"
    }

    private var motionReady: Bool { model.motionReady }

    private var speedCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("摇杆推到底时的速度").font(.caption.weight(.semibold))
            Text(String(format: "前后 %.2f · 侧移 %.2f m/s · 转向 %.0f°/s",
                        model.selectedLimits.x, model.selectedLimits.y,
                        model.selectedLimits.yaw * 180 / .pi))
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            if model.status?.moveLimits == nil {
                Text("鸭端未回报速度上限，暂用兼容值。").font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private var joystick: some View {
        ZStack {
            Circle().fill(remoteTint.opacity(0.07))
            Circle().strokeBorder(remoteTint.opacity(0.30), lineWidth: 1)
            Circle().strokeBorder(remoteTint.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                .padding(24)
            VStack { Text("前进"); Spacer(); Text("后退") }.padding(10)
                .foregroundStyle(.secondary).font(.caption.weight(.medium))
            HStack { Text("左移"); Spacer(); Text("右移") }.padding(10)
                .foregroundStyle(.secondary).font(.caption.weight(.medium))
            Circle().fill(DuckStyle.panel).frame(width: 54, height: 54)
                .overlay(Circle().fill(DuckStyle.brass).frame(width: 14, height: 14))
                .shadow(color: .black.opacity(0.15), radius: 3, y: 2)
                .offset(stick)
        }
        .frame(width: joystickSize, height: joystickSize)
        .contentShape(Circle())
        .highPriorityGesture(DragGesture(minimumDistance: 0).updating($stickDown) { _, down, _ in down = true }.onChanged { value in
            guard motionReady, !liftBeforeDrive, heldDirection == nil else { return }
            let dx = value.location.x - joystickSize / 2
            let dy = value.location.y - joystickSize / 2
            let radius = hypot(dx, dy)
            let factor = min(1, joystickTravel / max(1, radius))
            stick = CGSize(width: dx * factor, height: dy * factor)
            let fy = -stick.height / joystickTravel
            let lx = -stick.width / joystickTravel
            let forward = abs(fy) < 0.1 ? 0 : fy
            let lateral = abs(lx) < 0.1 ? 0 : lx
            model.move(Velocity(x: forward * model.selectedLimits.x, y: lateral * model.selectedLimits.y))
        }.onEnded { _ in
            stick = .zero
            if heldDirection == nil { model.endGesture() }
        })
        .accessibilityLabel("移动摇杆")
        .accessibilityHint("按住并拖动，松开后归零")
        .opacity(motionReady ? 1 : 0.45)
    }

    private func directionButton(_ title: String, icon: String, direction: DriveDirection,
                                 pressed: GestureState<Bool>, velocity: Velocity) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(heldDirection == direction ? remoteTint.opacity(0.24) : remoteTint.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 0)
                .updating(pressed) { _, down, _ in down = true }
                .onChanged { _ in
                guard motionReady, !liftBeforeDrive, !stickDown, stick == .zero,
                      heldDirection == nil || heldDirection == direction else { return }
                heldDirection = direction
                model.move(velocity)
            }.onEnded { _ in
                if heldDirection == direction { cancelGesture() }
            })
            .accessibilityHint("按住执行，松开后停止")
            .opacity(motionReady ? 1 : 0.45)
    }

    private func skillLabel(_ id: String) -> String {
        if id == "sit_toggle" { return model.status?.sitting == true ? "站起来" : "坐下" }
        let labels = ["ground_pick": "低头探地", "kick_left": "左脚踢球", "kick_right": "右脚踢球",
                      "roulade": "前滚翻",
                      "flamingo": "单脚站", "stand_test": "起身"]
        return model.status?.expressions[id] ?? labels[id] ?? id
    }

    private func holdSection(_ title: String, _ controls: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 8) {
                ForEach(controls, id: \.0) { id, label in
                    HeldControl(label: label, selected: model.held == id, begin: { model.hold(id) },
                                end: { if model.held == id { model.endGesture() } })
                }
            }.disabled(!model.actionsReady)
        }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    private func skillGroup(_ title: String, names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))]) {
                ForEach(names, id: \.self) { id in
                    Button {
                        if ["roulade", "stand_test"].contains(id) || id.hasPrefix("roller") {
                            chosenSkill = id
                        } else { send(.skill(id)) }
                    } label: {
                        Text(skillLabel(id)).font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }.buttonStyle(.bordered)
                    .disabled(model.held != nil || model.pendingAction != nil || model.stopping ||
                        !(model.actionsReady || (id == "sit_toggle" && model.status?.sitting == true &&
                            model.controlAvailable(model.status) && model.status?.enabled == true)))
                }
            }
        }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    private var baseNotice: some View {
        VStack(spacing: 12) {
            if model.status?.baseHomeKey != nil && !bluetooth.hasHomeKey {
                Text("在「设备」导入这台鸭子的遥控钥匙即可解锁动作。").font(.subheadline)
                remoteButton("前往设备") { tab = 3 }
            } else if let state = model.status?.baseHomeState {
                LabeledContent("舵机反馈", value: state)
                remoteButton("HOME 站立") { confirmHome = true }
                    .disabled(model.status?.baseHomeReady != true || model.pendingAction != nil)
                if model.status?.baseHomeReady == false && state == "已卸力" {
                    Text("请扶正机身，等待舵机和 IMU 就绪。").font(.footnote)
                }
            } else { Text("DuckUp 提供硬件状态、测距和摄像头画面。") }
            remoteButton("打开观察") { tab = 2 }
        }
    }

    private var actionsPage: some View {
        page("动作") {
            if model.status?.readOnlyBase == true {
                baseNotice
            } else if let status = model.status, status.actionControls {
                if status.sitting && status.seatedStand {
                    standButton
                } else if !status.armed || !status.enabled {
                    remoteButton(status.homed == true ? "前往遥控，开始操控" : "前往遥控，准备站姿") { tab = 0 }
                }
                if let message = model.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                Picker("动作分类", selection: $actionCategory) {
                    ForEach(["互动", "全身动作", "表情"], id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented)
                switch actionCategory {
                case "全身动作":
                    let available = (status.skills ?? []).filter { id in
                        id != "play_dead" && id != "roller_stand" &&
                        status.expressions[id] == nil && !(status.seatedStand && status.sitting && id == "sit_toggle")
                    }
                    if available.isEmpty {
                        Text("鸭子暂未提供全身动作。").foregroundStyle(.secondary)
                    } else { skillGroup("点一下执行", names: available) }
                case "表情":
                    if status.expressions.isEmpty {
                        Text("鸭子暂未提供表情。").foregroundStyle(.secondary)
                    } else { skillGroup("点一下播放", names: status.expressions.keys.sorted()) }
                default:
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 1 : 2)) {
                        Button { send(.chirp) } label: {
                            Label("叫一声", systemImage: "speaker.wave.2.fill").frame(maxWidth: .infinity, minHeight: 32)
                        }.buttonStyle(.borderedProminent)
                        .disabled(!status.armed || model.pendingAction != nil || model.held != nil || model.stopping)
                        HeldControl(label: "按住长叫", selected: model.held == "long_call",
                                    begin: { model.hold("long_call") },
                                    end: { if model.held == "long_call" { model.endGesture() } })
                            .disabled(!model.actionsReady)
                    }
                    holdSection("头颈与嘴 · 按住操作", [
                        ("look_left","向左看"), ("look_right","向右看"), ("look_up","抬头"), ("look_down","低头"),
                        ("tilt_left","向左歪头"), ("tilt_right","向右歪头"), ("neck_forward","向前伸颈"),
                        ("neck_back","向后收颈"), ("mouth_open","张嘴")])
                }
            } else if bluetooth.authorized {
                ContentUnavailableView(readOnlyConnected ? "当前连接只能看状态" : "正在等动作清单", systemImage: "sparkles",
                    description: Text(readOnlyConnected ? "到「设备」切换至 Duck RC，即可操控动作。" : "请确认鸭子已上电，Duck RC 已就绪。"))
                if readOnlyConnected { remoteButton("前往设备") { tab = 3 } }
            } else {
                connectionPrompt("和鸭子互动", hint: "连接 Duck RC 后，可以让它转头、叫一声，或做一个表情。")
            }
        }
    }

    private var observePage: some View {
        page("观察") {
            if let status = model.status {
                ObservationPanel(status: status, sample: model.sample,
                                 refreshing: model.refreshingAfterResume, bridged: bluetooth.mode == .remote)
            } else if bluetooth.authorized {
                ProgressView("正在读取鸭子状态").frame(maxWidth: .infinity, minHeight: 100)
                if let message = model.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            } else {
                connectionPrompt("看看鸭子的状态", hint: "连接后可查看供电电压、关节姿态和头部摄像头。")
            }
        }
    }

    private var devicePage: some View {
        page("设备") {
            if bluetooth.authorized {
                GroupBox {
                    LabeledContent("蓝牙设备", value: model.status?.isDuckBase == true ? "Duck Base" : bluetooth.mode == .remote ? "Duck RC" : model.duckName)
                    Text(model.status?.readOnlyBase == true ? (bluetooth.hasHomeKey ? "可准备站姿、卸力和查看状态。" : "可查看硬件状态和实拍画面。") : bluetooth.mode == .remote ? "可遥控、执行动作和查看传感器。" : "此连接可查看硬件状态。遥控请连接 Duck RC。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    let offersRemote = bluetooth.mode == .remote && (model.status?.readOnlyBase != true || bluetooth.hasHomeKey)
                    remoteButton(offersRemote ? "打开遥控" : "打开观察") {
                        tab = offersRemote ? 0 : 2
                    }
                    if readOnlyConnected {
                        Button("切换到 Duck RC") {
                            bluetooth.disconnectByUser()
                            model.linkLost()
                            bluetooth.scan()
                        }.frame(minHeight: 44)
                    }
                } label: { Label("已连接", systemImage: "checkmark.circle.fill") }
                if model.status?.readOnlyBase == true, !bluetooth.hasHomeKey, let id = bluetooth.ownerKeyID {
                    GroupBox {
                        Text("扫描制卡时生成的二维码，授权这部 iPhone 控制这台鸭子。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        remoteButton("扫描遥控钥匙") {
                            keyFeedback = nil
                            scanTarget = ScanTarget(id: id)
                        }
                        Button("从文件导入") {
                            keyFeedback = nil
                            importKeyID = id
                            pickingOwnerKey = true
                        }
                    } label: { Label("遥控权限", systemImage: "key") }
                }
                if let note = keyFeedback { Text(note).font(.footnote).foregroundStyle(.secondary) }
                if let version = bluetooth.apiVersion {
                    DisclosureGroup("连接详情") {
                        LabeledContent("kissqy 接口版本", value: String(version))
                    }.padding().background(DuckStyle.surface, in: RoundedRectangle(cornerRadius: 16))
                }
            } else if bluetooth.mode != nil {
                GroupBox {
                    if tryingSavedPair || !bluetooth.awaitingCredential {
                        ProgressView(tryingSavedPair ? "正在使用已保存的配对信息" : bluetooth.phase)
                    } else {
                        SecureField(bluetooth.mode == .kissqy ? "6 位 PIN 码" : "6 位配对码或 64 位密钥", text: $credential)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        if bluetooth.mode == .remote { Toggle("在此 iPhone 上记住配对", isOn: $rememberRemote) }
                        Button("配对并连接") {
                            let value = credential
                            Task { await model.authenticate(value, rememberRemote: rememberRemote)
                                if bluetooth.authorized { credential = "" }
                            }
                        }.buttonStyle(.borderedProminent).disabled(credential.isEmpty || bluetooth.busy)
                    }
                    if let message = model.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                } label: { Label(bluetooth.mode == .remote ? "连接机械鸭" : "连接 kissqy 状态服务", systemImage: "link") }
            } else {
                GroupBox {
                    Text(bluetooth.phase).font(.subheadline).foregroundStyle(.secondary)
                    remoteButton(bluetooth.devices.isEmpty ? "查找附近的鸭子" : "重新查找") { bluetooth.scan() }
                    ForEach(bluetooth.devices.filter { $0.link == .remote }) { device in
                        Divider()
                        deviceRow(device)
                    }
                } label: { Label("附近的机械鸭", systemImage: "antenna.radiowaves.left.and.right") }
                let vendorDevices = bluetooth.devices.filter { $0.link == .kissqy }
                if !vendorDevices.isEmpty {
                    DisclosureGroup("只看状态 · kissqy") {
                        ForEach(vendorDevices) { device in deviceRow(device) }
                    }.padding().background(DuckStyle.surface, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            if bluetooth.mode != nil {
                Button(bluetooth.authorized ? "断开连接" : "取消连接") {
                    cancelGesture()
                    bluetooth.disconnectByUser()
                    model.linkLost()
                    credential = ""
                }.frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    private func deviceRow(_ device: NearbyDuck) -> some View {
        let remembered = bluetooth.hasSavedCredential(for: device)
        return Button {
            credential = ""
            rememberRemote = true
            bluetooth.connect(device)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.name)
                    Text(remembered ? "已配对，点按连接" : device.name == "Duck Base" ? "连接后可查看状态" : device.link == .kissqy ? "只读状态" : "可遥控和查看状态")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption)
            }
            .frame(minHeight: 44)
        }
        .contextMenu {
            if remembered {
                Button("重新配对") {
                    credential = ""
                    rememberRemote = true
                    bluetooth.connect(device, usingSavedKey: false)
                }
                Button("忘记本机配对", role: .destructive) {
                    bluetooth.forgetCredential(for: device)
                }
            }
        }
    }

    private func page<Content: View>(_ title: String, scrollEnabled: Bool = true,
                                     @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                content()
            }.frame(maxWidth: 540, alignment: .leading).frame(maxWidth: .infinity).padding(.horizontal, 18).padding(.vertical, 14)
        }
        .scrollDisabled(!scrollEnabled)
        .defaultScrollAnchor(.top)
    }

    private func send(_ action: RemoteAction) {
        Task { await model.operate(action) }
    }

    private func cancelGesture() {
        stick = .zero
        heldDirection = nil
        model.endGesture()
    }
}

private struct HeldControl: View {
    let label: String
    let selected: Bool
    let begin: () -> Void
    let end: () -> Void
    @GestureState private var pressed = false

    var body: some View {
        Text(label).font(.subheadline).frame(maxWidth: .infinity, minHeight: 44)
            .background(DuckStyle.ink.opacity(selected ? 0.26 : 0.09), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in state = true })
            .onChange(of: pressed) { _, down in if down { begin() } else { end() } }
            .onDisappear { end() }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("按住执行，松开复位")
    }
}
