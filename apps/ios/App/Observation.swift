import SwiftUI
import SceneKit

struct RangeMap {
    let time: Int64
    let mm: [Int]
    init?(_ value: Any?) {
        guard let dict = value as? [String: Any], let t = dict["t"] as? Int64,
              let mm = dict["mm"] as? [Int], mm.count == 64 else { return nil }
        time = t
        self.mm = mm
    }
}

struct MeasuredPose {
    let angles: [Float?]
    let gravity: SIMD3<Float>?
    let yaw: Float?
    init?(_ value: Any?) {
        guard let dict = value as? [String: Any], let raw = dict["j"] as? [Any],
              raw.count == 15 else { return nil }
        angles = raw.map { ($0 as? NSNumber)?.floatValue }
        guard angles.enumerated().allSatisfy({ $0.offset == 9 || $0.element?.isFinite == true }) else { return nil }
        if let g = dict["g"] as? [NSNumber], g.count == 3 {
            gravity = SIMD3(g[0].floatValue, g[1].floatValue, g[2].floatValue)
        } else { gravity = nil }
        yaw = (dict["yaw"] as? NSNumber)?.floatValue
    }
}

struct ObservationSample {
    var pose: MeasuredPose?
    var tof: RangeMap?
    var image: UIImage?
    var imageTime: Int64 = 0
    var imageRange: RangeMap?
    var now: Int64 = 0
    var received = Date.distantPast
    var frameTicket: String?
    var cameraState = "waiting"
    private var incoming: Int64 = 0
    private var buffer = Data()
    var request: [String: Any] { ["seen": imageTime, "image_t": incoming, "offset": buffer.count] }

    mutating func receive(_ dict: [String: Any]) {
        guard let boardNow = dict["now"] as? Int64 else { self = Self(); return }
        if boardNow < now { self = Self() }
        now = boardNow
        received = Date()
        pose = MeasuredPose(dict["pose"])
        tof = RangeMap(dict["tof"])
        frameTicket = dict["frame_ticket"] as? String
        cameraState = dict["camera_state"] as? String ?? "waiting"
        guard let frame = dict["image"] as? [String: Any], let t = frame["t"] as? Int64,
              let offset = frame["at"] as? Int, let length = frame["n"] as? Int,
              (1...16000).contains(length), let encoded = frame["data"] as? String,
              let data = Data(base64Encoded: encoded), data.count <= 1200 else { return }
        if offset == 0 { incoming = t; buffer.removeAll(keepingCapacity: true) }
        guard incoming == t, offset == buffer.count, offset + data.count <= length else {
            incoming = 0; buffer.removeAll(); return
        }
        buffer.append(data)
        if buffer.count == length {
            if let picture = UIImage(data: buffer) {
                image = picture
                imageTime = t
                imageRange = RangeMap(frame["tof"])
            }
            incoming = 0
            buffer.removeAll(keepingCapacity: true)
        }
    }

    func age(_ stamp: Int64, at date: Date) -> Double {
        Double(now - stamp) / 1e9 + max(0, date.timeIntervalSince(received))
    }
}

// DUCK/2 from the kissqy V260 console. Geometry attribution is shown in the viewer.
private struct DuckGeometry {
    let data: Data
    var offset = 0
    enum Invalid: Error { case format }
    mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        guard offset + MemoryLayout<T>.size <= data.count else { throw Invalid.format }
        defer { offset += MemoryLayout<T>.size }
        return T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }
    mutating func f() throws -> Float { try Float(bitPattern: number(UInt32.self)) }
    mutating func vector() throws -> SIMD3<Float> { try SIMD3(f(), f(), f()) }
    mutating func quaternion() throws -> simd_quatf {
        let w = try f()
        return try simd_normalize(simd_quatf(vector: SIMD4(vector(), w)))
    }
    mutating func bytes(_ n: Int) throws -> Data {
        guard n <= data.count - offset else { throw Invalid.format }
        defer { offset += n }
        return data.subdata(in: offset..<offset+n)
    }

    mutating func build(_ root: SCNNode) throws -> [PoseHinge] {
        guard try number(UInt32.self) == 0x4b435544, try number(UInt32.self) == 2 else { throw Invalid.format }
        let nm = try number(UInt16.self), nb = try number(UInt16.self), np = try number(UInt16.self)
        _ = try number(UInt16.self)
        var shapes: [SCNGeometry] = [], bodies: [SCNNode] = [], hinges: [PoseHinge] = []
        for _ in 0..<nm {
            let nv = Int(try number(UInt32.self)), nt = Int(try number(UInt32.self))
            let vertices = try bytes(nv*12), normals = try bytes(nv*12), indices = try bytes(nt*12)
            func source(_ d: Data, _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
                SCNGeometrySource(data: d, semantic: semantic, vectorCount: nv, usesFloatComponents: true,
                                  componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            }
            let triangles = SCNGeometryElement(data: indices, primitiveType: .triangles, primitiveCount: nt, bytesPerIndex: 4)
            shapes.append(SCNGeometry(sources: [source(vertices,.vertex), source(normals,.normal)], elements: [triangles]))
        }
        for _ in 0..<nb {
            let parent = Int(try number(Int16.self)), joint = Int(try number(Int16.self))
            let node = SCNNode()
            node.simdPosition = try vector()
            node.simdOrientation = try quaternion()
            let axis = try vector()
            guard parent >= -1, parent < bodies.count, (-1..<15).contains(joint) else { throw Invalid.format }
            (parent < 0 ? root : bodies[parent]).addChildNode(node)
            bodies.append(node)
            if joint >= 0 { hinges.append(PoseHinge(node: node, index: joint, rest: node.simdOrientation, axis: simd_normalize(axis))) }
        }
        for _ in 0..<np {
            let body = Int(try number(UInt16.self)), mesh = Int(try number(UInt16.self))
            let r = try number(UInt8.self), g = try number(UInt8.self), b = try number(UInt8.self)
            _ = try number(UInt8.self)
            guard bodies.indices.contains(body), shapes.indices.contains(mesh),
                  let geometry = shapes[mesh].copy() as? SCNGeometry else { throw Invalid.format }
            let node = SCNNode(geometry: geometry)
            node.simdPosition = try vector()
            node.simdOrientation = try quaternion()
            let material = SCNMaterial()
            material.diffuse.contents = UIColor(red: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1)
            material.isDoubleSided = true
            geometry.materials = [material]
            bodies[body].addChildNode(node)
        }
        guard offset == data.count else { throw Invalid.format }
        return hinges
    }
}

private struct PoseHinge {
    let node: SCNNode
    let index: Int
    let rest: simd_quatf
    let axis: SIMD3<Float>
}

struct DuckPoseView: UIViewRepresentable {
    static let meshData = NSDataAsset(name: "DuckModel")?.data
    let pose: MeasuredPose
    let imuLive: Bool
    final class Coordinator {
        let root = SCNNode()
        fileprivate var hinges = [PoseHinge]()
        var headingOrigin: Float?
        var framed = false
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        let scene = SCNScene()
        view.scene = scene
        view.backgroundColor = UIColor.secondarySystemGroupedBackground
        view.autoenablesDefaultLighting = true
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling2X
        let root = context.coordinator.root
        scene.rootNode.addChildNode(root)
        if let data = Self.meshData {
            var decoder = DuckGeometry(data: data)
            context.coordinator.hinges = (try? decoder.build(root)) ?? []
        }
        let eye = SCNNode()
        eye.camera = SCNCamera()
        eye.camera?.zNear = 0.01
        eye.camera?.fieldOfView = 34
        scene.rootNode.addChildNode(eye)
        view.pointOfView = eye
        view.defaultCameraController.worldUp = SCNVector3(0,0,1)
        return view
    }
    func updateUIView(_ view: SCNView, context: Context) {
        let c = context.coordinator
        for h in c.hinges {
            if let q = pose.angles[h.index] { h.node.simdOrientation = h.rest * simd_quatf(angle: q, axis: h.axis) }
        }
        if imuLive, let g = pose.gravity {
            let tilt = simd_quatf(from: simd_normalize(g), to: SIMD3(0,0,-1))
            let v = tilt.vector
            let tiltYaw = atan2(2*(v.w*v.z+v.x*v.y), 1-2*(v.y*v.y+v.z*v.z))
            if c.headingOrigin == nil { c.headingOrigin = pose.yaw }
            let yaw = (pose.yaw ?? 0) - (c.headingOrigin ?? 0)
            c.root.simdOrientation = simd_quatf(angle: yaw-tiltYaw, axis: SIMD3(0,0,1)) * tilt
        }
        if !c.framed, let eye = view.pointOfView {
            // Frame the first measured pose in world space, including a duck lying down.
            var low = SIMD3<Float>(repeating: .infinity), high = -low
            c.root.enumerateChildNodes { node, _ in
                guard let mesh = node.geometry else { return }
                let (a,b) = mesh.boundingBox
                for x in [a.x,b.x] { for y in [a.y,b.y] { for z in [a.z,b.z] {
                    let point = node.simdConvertPosition(SIMD3(x,y,z), to: nil)
                    low = simd_min(low, point)
                    high = simd_max(high, point)
                }}}
            }
            guard low.x.isFinite else { return }
            let center = (low + high) / 2
            let distance = max(0.26, simd_length(high-low) * 1.65)
            eye.simdPosition = center + distance * simd_normalize(SIMD3(0.7,-1,0.34))
            eye.look(at: SCNVector3(center), up: SCNVector3(0,0,1), localFront: SCNVector3(0,0,-1))
            view.defaultCameraController.target = SCNVector3(center)
            c.framed = true
        }
    }
}

struct ObservationPanel: View {
    let status: DuckStatus
    let sample: ObservationSample
    let refreshing: Bool
    let bridged: Bool
    @Environment(\.scenePhase) private var scene
    @AppStorage("duck.camera.address") private var host = "duckbase.local"
    @StateObject private var baseFrames = BaseFrames()
    @State private var editingAddress = false
    @State private var input = ""
    @State private var wantsVideo = true
    @State private var stream = CameraStream.connecting
    @State private var attempt = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox {
                let busLive = status.busErrors == 0 && status.sensorsFresh != false
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], alignment: .leading, spacing: 14) {
                    reading("供电电压", busLive ? measure(status.volts, "%.2f V") : "—")
                    reading("主板温度", measure(status.boardTemperature, "%.1f ℃"))
                    reading("舵机最高温度", busLive ? measure(status.motorTemperature, "%.0f ℃") : "—")
                    if status.isDuckBase {
                        reading("在线舵机", "\(status.health["servo_count"] as? Int ?? 0)/15")
                    } else { reading("控制频率", measure(status.hertz, "%.1f Hz")) }
                }
                Divider()
                row("总线连续读失败", status.busErrors.map(String.init) ?? "—")
                row("IMU", status.imuReady.map { $0 ? "就绪" : "未就绪" } ?? "—")
            } label: { Label("供电与硬件", systemImage: "cpu") }
            if status.observationVersion >= 1 {
                TimelineView(.periodic(from: .now, by: 0.5)) { tick in
                    let current = !refreshing && tick.date.timeIntervalSince(sample.received) < 1.5
                    let liveGravity = status.imuReady == true && ((status.health["imu"] as? [String: Any])?["consecutive_stale_blocks"] as? Int ?? 0) < 25
                    GroupBox {
                        if current, let pose = sample.pose, status.busErrors == 0 {
                            if DuckPoseView.meshData != nil {
                                DuckPoseView(pose: pose, imuLive: liveGravity)
                                    .frame(height: 245).clipShape(RoundedRectangle(cornerRadius: 10))
                                    .accessibilityLabel("机械鸭实测关节姿态，可拖动旋转")
                                Text(liveGravity && pose.gravity != nil ? "实测关节与机身倾角 · 拖动旋转" : "实测关节 · 机身倾角暂无反馈")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("此版本未附三维外观模型").foregroundStyle(.secondary)
                            }
                            if let mouth = pose.angles[9] {
                                row("嘴部反馈", String(format: "%.1f°", mouth * 180 / .pi))
                            }
                        } else { waiting("正在等待关节位置", icon: "cube.transparent") }
                    } label: { Label("三维姿态", systemImage: "cube") }
                    GroupBox {
                        let hasPicture = !refreshing && sample.imageTime > 0 && sample.age(sample.imageTime, at: tick.date) < 4
                        Picker("摄像头来源", selection: $wantsVideo) {
                            Text("Wi-Fi 视频").tag(true)
                            Text("蓝牙同步帧").tag(false)
                        }.pickerStyle(.segmented)
                        let videoActive = wantsVideo && scene == .active && !refreshing
                        let playing = videoActive && (status.isDuckBase ? baseFrames.image != nil && tick.date.timeIntervalSince(baseFrames.received) < 2 : stream.playing)
                        GeometryReader { viewport in
                            ZStack {
                                if status.isDuckBase, playing, let image = baseFrames.image {
                                    Image(uiImage: image).resizable().scaledToFit()
                                } else if !status.isDuckBase, videoActive, stream != .failed {
                                    DuckVideo(host: host) { stream = $0 }
                                        .id(attempt)
                                        .accessibilityLabel("鸭子摄像头实时视频")
                                }
                                if !playing, hasPicture, let image = sample.image {
                                    Image(uiImage: image).resizable().scaledToFit()
                                        .accessibilityLabel("鸭子头部摄像头蓝牙预览")
                                }
                            }
                            .frame(width: viewport.size.height, height: viewport.size.width)
                            .rotationEffect(.degrees(90))
                            .position(x: viewport.size.width / 2, y: viewport.size.height / 2)
                        }
                        .aspectRatio(3/4, contentMode: .fit)
                        .overlay {
                            if !playing && (!hasPicture || sample.image == nil) {
                                waiting(sample.cameraState == "unavailable" ? "摄像头暂无新帧" : "等待摄像头采集", icon: "camera")
                                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                            }
                        }
                        if wantsVideo {
                            HStack {
                                if status.isDuckBase {
                                    Text(playing ? "局域网高清画面 · 1280 × 720" : "等待局域网高清画面")
                                } else if case .playing(let w, let h) = stream, playing {
                                    Text("实时视频 · \(w) × \(h)").monospacedDigit()
                                } else if stream == .failed {
                                    Button("重试 Wi-Fi 视频") { restartVideo() }
                                } else {
                                    Text("正在连接 Wi-Fi 视频…")
                                }
                                Spacer()
                                if !status.isDuckBase { Button("视频地址") { input = host; editingAddress = true } }
                            }.font(.caption)
                        }
                        if !playing, hasPicture {
                            row("蓝牙预览", String(format: "%.1f 秒前", max(0,sample.age(sample.imageTime, at: tick.date))))
                        }
                        let matched = !playing && hasPicture ? sample.imageRange : nil
                        let latest = sample.tof.flatMap { !refreshing && sample.age($0.time, at: tick.date) < 1.5 ? $0 : nil }
                        if let range = matched ?? latest {
                            let valid = range.mm.filter { $0 > 0 }
                            HStack(alignment: .top, spacing: 16) {
                                Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                                    ForEach(0..<8) { r in
                                        GridRow {
                                            ForEach(0..<8) { c in
                                                let mm = range.mm[r*8+c]
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(mm == 0 ? Color.secondary.opacity(0.13) :
                                                        Color.teal.opacity(0.2 + 0.8/(1+Double(mm)/650)))
                                                    .frame(width: 12, height: 12)
                                            }
                                        }
                                    }
                                }.accessibilityLabel("八乘八测距热图，颜色越深距离越近")
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("ToF 测距").font(.subheadline.bold())
                                    Text(valid.min().map { String(format: "最近 %.2f m", Double($0)/1000) } ?? "无有效距离")
                                    Text("有效分区 \(valid.count)/64")
                                    if let matched {
                                        Text(String(format: "与画面相差 %.0f ms", abs(Double(matched.time-sample.imageTime))/1e6))
                                    } else { Text(playing ? "实时测距 · 独立采样" : "独立测距 · 未配对") }
                                }.font(.caption).monospacedDigit()
                            }.padding(.top, 8)
                        } else { waiting("等待 8 × 8 测距帧", icon: "sensor") }
                    } label: { Label("摄像头与测距", systemImage: "camera.viewfinder") }
                }
            } else {
                Text(bridged ? "鸭端遥控桥更新后可查看三维姿态、摄像头和测距。" : "连接 Duck RC 可查看三维姿态、摄像头和测距。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            GroupBox {
                row("整机状态", refreshing ? "正在刷新" : (status.healthy ? "正常" : "请检查"))
                if let reason = status.health["reason"] as? String, !status.healthy {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                if status.isDuckBase { row("系统", status.readOnlyBase ? "DuckUp · 只读" : "DuckUp · 遥控") } else if bridged {
                    row("姿态", status.fallen == nil ? "未知" : status.fallen == true ? "已摔倒" : status.sitting == true ? "已坐下" : "未检测到跌倒")
                    row("起始站姿", status.homed.map { $0 ? "已完成" : "未完成" } ?? "未知")
                    row("当前动作", status.policy.map { ["walk":"行走", "stand":"站立", "sit":"坐姿", "held":"保持", "homing":"准备站姿"][$0] ?? $0 } ?? "—")
                    row("手机遥控", status.enabled ? "已启用" : status.armed ? "已接管" : "未接管")
                }
            } label: { Label("运行状态", systemImage: "heart.text.square") }
            if status.observationVersion >= 1 {
                Text("三维模型由 Pollen Robotics 提供，取自 kissqy V260，遵循上游 CC BY-NC-SA。嘴部角度单独显示。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.groupBoxStyle(DuckGroupStyle())
        .onChange(of: sample.frameTicket) { _, token in
            if status.isDuckBase && wantsVideo && scene == .active && !refreshing { baseFrames.fetch(token) }
        }
        .onDisappear { baseFrames.reset() }
        .onChange(of: wantsVideo) { _, _ in restartVideo() }
        .onChange(of: scene) { _, phase in if phase != .active { restartVideo() } }
        .onChange(of: refreshing) { _, value in if value { restartVideo() } }
        .alert("鸭子的 Wi-Fi 地址", isPresented: $editingAddress) {
            TextField("局域网 IP 或 .local 主机名", text: $input)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("连接") {
                if let valid = DuckVideo.localHost(input) { host = valid; restartVideo() }
            }.disabled(DuckVideo.localHost(input) == nil)
        } message: { Text("填写 kissqy 网页中控使用的摄像头主机地址。") }
    }

    private func restartVideo() {
        baseFrames.reset()
        stream = .connecting
        attempt = UUID()
    }

    private func reading(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }

    private func row(_ name: String, _ value: String) -> some View {
        LabeledContent(name, value: value).font(.subheadline).monospacedDigit().padding(.vertical, 2)
    }
    private func measure(_ value: Double?, _ format: String) -> String {
        value.flatMap { $0.isFinite ? String(format: format, $0) : nil } ?? "—"
    }
    private func waiting(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.subheadline).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
    }
}
