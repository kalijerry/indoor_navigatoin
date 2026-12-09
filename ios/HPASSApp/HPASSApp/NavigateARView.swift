import ARKit
import AVFoundation
import Combine
import HPASSKit
import SceneKit
import SwiftUI

/// AR 实景导航：举起手机，在摄像头画面的地面上画出前方的路线箭头和目的地标。
///
/// **摄像头只负责显示，不参与定位**：这里的 ARSession 是自己开的，位姿只用来把地图对到画面上（`ARNavAligner`），
/// 不喂给定位引擎。所以开不开 AR，定位结果都和摄像头关闭时一样。
/// （开发者打开了「视觉增强」、引擎自己已经开着摄像头时，直接借用引擎的会话来显示，不再开第二个。）
///
/// 宁可不画，也不画错：没对齐（还没走够几步）、定位信号弱、画面跟踪不正常时都隐藏路线，只给文字提示。
/// 手机过热、相机没权限、放下手机看地面超过 3 秒时退回地图。
@MainActor
final class NavARController: ObservableObject {
    enum Phase: Equatable {
        case needsPermission, denied, running
    }

    @Published private(set) var phase: Phase = .needsPermission
    @Published private(set) var status: ARNavAligner.Status = .waitingForFix
    @Published private(set) var progress: Double = 0
    /// 有没有导航路线（没选目的地时也能打开 AR，只是没东西可画）
    @Published private(set) var hasRoute = false
    /// 要求退回地图（原因给上层显示）
    @Published var exitReason: String?

    let overlay = NavAROverlay()
    let ownSession = ARSession()
    private let aligner = ARNavAligner()
    private var timer: Timer?
    private var started = Date()
    private var ownRunning = false
    private var lowSince: Date?
    private var floorY: Double?
    private var statusSince = Date()
    private var readyLogged = false
    private var sessionObserver: NavARSessionObserver?

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: phase = .running
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                Task { @MainActor in self.phase = ok ? .running : .denied }
            }
        default: phase = .denied
        }
    }

    /// 选显示用的会话：引擎已开着摄像头就借用，否则用自己的。
    func session(engine: MagneticEngine) -> ARSession {
        engine.arRunningNow ? engine.arSession : ownSession
    }

    func start(engine: MagneticEngine) {
        started = Date()
        aligner.reset()
        readyLogged = false
        floorY = nil
        AppLog.i("AR导航", "打开 AR 导航（摄像头只用于显示，不参与定位）")
        ensureOwnSession(engine: engine)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick(engine: engine) }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if ownRunning { ownSession.pause(); ownRunning = false }
        ownSession.delegate = nil
        sessionObserver = nil
        overlay.root.isHidden = true
        AppLog.i("AR导航", "关闭 AR 导航，用了 \(Int(Date().timeIntervalSince(started))) 秒")
    }

    private func ensureOwnSession(engine: MagneticEngine) {
        if engine.arRunningNow {
            if ownRunning { ownSession.pause(); ownRunning = false; aligner.reset() }
            return
        }
        guard !ownRunning else { return }
        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity
        cfg.planeDetection = [.horizontal]
        cfg.isLightEstimationEnabled = false
        let obs = NavARSessionObserver { [weak self] in
            // 打断（来电、切后台）后坐标系会重置：重新对齐
            Task { @MainActor in
                self?.aligner.reset()
                AppLog.i("AR导航", "画面被打断后恢复，重新对齐")
            }
        }
        sessionObserver = obs
        ownSession.delegate = obs
        ownSession.run(cfg, options: [.resetTracking, .removeExistingAnchors])
        ownRunning = true
        aligner.reset()
    }

    private func tick(engine: MagneticEngine) {
        // 引擎的摄像头开关变了（视觉增强按姿态启停）：换会话
        ensureOwnSession(engine: engine)
        if [.serious, .critical].contains(ProcessInfo.processInfo.thermalState) {
            exitReason = "手机温度较高，已关闭 AR，回到地图"
            return
        }
        let s = session(engine: engine)
        guard let frame = s.currentFrame else { return }
        let cam = frame.camera.transform
        let a = Point2(Double(cam.columns.3.x) * 100, Double(cam.columns.3.z) * 100)
        let normal: Bool
        if case .normal = frame.camera.trackingState { normal = true } else { normal = false }

        // 放下手机：相机朝下很陡（看脚下）持续 3 秒 → 回地图
        let forwardY = -Double(cam.columns.2.y)
        if forwardY < -0.9 {
            lowSince = lowSince ?? Date()
            if let l = lowSince, Date().timeIntervalSince(l) >= 3 {
                exitReason = "手机放下了，回到地图"
                return
            }
        } else {
            lowSince = nil
        }

        updateFloor(frame: frame, cameraY: Double(cam.columns.3.y))
        let routeNow = engine.navRoute != nil
        if routeNow != hasRoute { hasRoute = routeNow }
        let trusted = engine.locState == .tracking && engine.isTracking && !engine.searching
        let st = aligner.update(tSec: Date().timeIntervalSince(started), map: engine.position,
                                positionTrusted: trusted, ar: a, trackingNormal: normal)
        if st != status {
            AppLog.i("AR导航", "状态 \(Self.describe(status)) → \(Self.describe(st))（\(Int(Date().timeIntervalSince(statusSince))) 秒）")
            status = st
            statusSince = Date()
        }
        if case .walkToAlign(let p) = st { progress = p }
        if st == .ready, !readyLogged {
            readyLogged = true
            AppLog.i("AR导航", "已对齐，用时 \(Fmt.f(Date().timeIntervalSince(started), 1)) 秒，残差 \(Int(aligner.residualCm ?? -1)) cm")
        }
        let show = st == .ready && aligner.transform != nil
        overlay.root.isHidden = !show
        guard show, let tr = aligner.transform, let p = engine.position else { return }
        overlay.setTransform(tr, floorY: floorY ?? Double(cam.columns.3.y) - 1.35)
        let route = engine.navRoute
        overlay.setRoute(route.map { RouteAhead.slice($0.nodes.map(\.point), from: p, lengthCm: 2500) } ?? [],
                         target: route?.nodes.last(where: \.isTarget)?.point ?? route?.nodes.last?.point,
                         near: p)
    }

    /// 地面高度：相机下方 0.5～2.2 m 内最低的水平面；没识别到就按手机离地 1.35 m 估。平滑，避免路线上下跳。
    private func updateFloor(frame: ARFrame, cameraY: Double) {
        var best: Double?
        for case let pl as ARPlaneAnchor in frame.anchors where pl.alignment == .horizontal {
            let y = Double(pl.transform.columns.3.y)
            let below = cameraY - y
            guard below > 0.5, below < 2.2 else { continue }
            best = min(best ?? y, y)
        }
        guard let y = best else { return }
        floorY = floorY.map { $0 + (y - $0) * 0.2 } ?? y
    }

    static func describe(_ s: ARNavAligner.Status) -> String {
        switch s {
        case .waitingForFix: return "等定位"
        case .walkToAlign: return "对齐中"
        case .ready: return "已对齐"
        case .positionLost: return "定位信号弱"
        case .trackingLimited: return "画面跟踪不好"
        }
    }
}

/// 只关心会话被打断后恢复（坐标系重置）。
final class NavARSessionObserver: NSObject, ARSessionDelegate {
    let onResume: () -> Void
    init(onResume: @escaping () -> Void) { self.onResume = onResume }
    func sessionInterruptionEnded(_ session: ARSession) { onResume() }
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { false }
}

/// AR 里画的东西：前方 25 m 路线（地上蓝带 + 白箭头）和目的地红标。坐标 = 地图 cm / 100，y = 离地高度。
@MainActor
final class NavAROverlay {
    let root = SCNNode()
    private let routeNode = SCNNode()
    private let targetNode = SCNNode()
    private var builtFrom: Point2?
    private var routeKey = ""

    init() {
        root.addChildNode(routeNode)
        root.addChildNode(targetNode)
        root.isHidden = true
    }

    func setTransform(_ t: MapARTransform, floorY: Double) {
        let tr = t.sceneTranslationM
        root.position = SCNVector3(tr.x, floorY, tr.z)
        root.eulerAngles = SCNVector3(0, t.sceneRotationY, 0)
    }

    /// 路线变了、或人往前走了 1 m 以上才重建。
    func setRoute(_ ahead: [Point2], target: Point2?, near p: Point2) {
        let key = "\(ahead.last.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-")/\(target.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-")"
        if key == routeKey, let b = builtFrom, b.distance(to: p) < 100 { return }
        routeKey = key
        builtFrom = p
        routeNode.childNodes.forEach { $0.removeFromParentNode() }
        targetNode.childNodes.forEach { $0.removeFromParentNode() }
        if ahead.count >= 2 {
            // 起点往前让出 0.8 m：脚下的一段在画面外，画了只会贴着镜头闪
            let trimmed = Self.dropLeading(ahead, cm: 80)
            if let band = Store3DScene.ribbon(trimmed, halfWidthM: 0.3, y: 0.02) {
                let m = SCNMaterial()
                m.diffuse.contents = UIColor(red: 0.0, green: 0.55, blue: 1.0, alpha: 0.55)
                m.lightingModel = .constant
                m.isDoubleSided = true
                m.writesToDepthBuffer = false
                band.firstMaterial = m
                routeNode.addChildNode(SCNNode(geometry: band))
            }
            if let arrows = Store3DScene.chevrons(trimmed, spacingCm: 120, sizeM: 0.25, y: 0.03) {
                let w = SCNMaterial()
                w.diffuse.contents = UIColor.white
                w.lightingModel = .constant
                w.isDoubleSided = true
                arrows.firstMaterial = w
                routeNode.addChildNode(SCNNode(geometry: arrows))
            }
        }
        if let t = target, t.distance(to: p) <= 3000 {
            let red = SCNMaterial()
            red.diffuse.contents = UIColor.systemRed
            red.lightingModel = .constant
            let pole = SCNCylinder(radius: 0.04, height: 1.8)
            pole.firstMaterial = red
            let pn = SCNNode(geometry: pole)
            pn.position = SCNVector3(t.x / 100, 0.9, t.y / 100)
            let ball = SCNSphere(radius: 0.15)
            ball.firstMaterial = red
            let bn = SCNNode(geometry: ball)
            bn.position = SCNVector3(t.x / 100, 1.95, t.y / 100)
            // 目的地的球慢慢上下浮动，远处也容易看到
            let up = SCNAction.moveBy(x: 0, y: 0.15, z: 0, duration: 0.8)
            up.timingMode = .easeInEaseOut
            bn.runAction(.repeatForever(.sequence([up, up.reversed()])))
            targetNode.addChildNode(pn)
            targetNode.addChildNode(bn)
        }
    }

    /// 去掉折线开头 `cm` 长的一段。
    static func dropLeading(_ pts: [Point2], cm: Double) -> [Point2] {
        guard pts.count >= 2 else { return pts }
        var left = cm
        var i = 1
        var cur = pts[0]
        while i < pts.count {
            let l = cur.distance(to: pts[i])
            if l > left {
                cur = cur + (pts[i] - cur) * (left / l)
                return [cur] + pts[i...]
            }
            left -= l
            cur = pts[i]
            i += 1
        }
        return []
    }
}

/// 摄像头画面 + 叠加。
struct NavARSceneView: UIViewRepresentable {
    let session: ARSession
    let overlay: NavAROverlay

    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        v.session = session
        v.scene = SCNScene()
        v.scene.rootNode.addChildNode(overlay.root)
        v.automaticallyUpdatesLighting = false
        v.rendersCameraGrain = false
        v.preferredFramesPerSecond = 30
        return v
    }

    func updateUIView(_ v: ARSCNView, context: Context) {
        if v.session !== session { v.session = session }
        if overlay.root.parent == nil { v.scene.rootNode.addChildNode(overlay.root) }
    }
}

/// 全屏 AR 导航页。`bottom` 是导航页同一张转向卡片。
struct NavigateARView<Bottom: View>: View {
    @ObservedObject var engine: MagneticEngine
    let onClose: (String?) -> Void
    @ViewBuilder let bottom: () -> Bottom

    @StateObject private var ctl = NavARController()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch ctl.phase {
            case .running:
                NavARSceneView(session: ctl.session(engine: engine), overlay: ctl.overlay)
                    .ignoresSafeArea()
                    .onAppear { ctl.start(engine: engine) }
                    .onDisappear { ctl.stop() }
            case .needsPermission:
                ProgressView().tint(.white)
            case .denied:
                VStack(spacing: DS.Spacing.m) {
                    Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.white)
                    Text("AR 导航需要摄像头权限").font(DS.Typography.title).foregroundStyle(.white)
                    Text("画面只在本机处理、不上传。定位本身不需要摄像头，不开 AR 也能正常导航。")
                        .font(.callout).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center)
                    Button("去设置里打开") {
                        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                    }
                    .buttonStyle(.dsPrimary)
                }
                .padding(DS.Spacing.xl)
            }
            VStack(spacing: DS.Spacing.s) {
                HStack {
                    Button {
                        Haptics.tap()
                        onClose(nil)
                    } label: {
                        Label("地图", systemImage: "map")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, DS.Spacing.m)
                            .frame(minHeight: 40)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭 AR，回到地图")
                    Spacer()
                }
                if ctl.phase == .running, let hint = hint {
                    HStack(spacing: DS.Spacing.s) {
                        if case .walkToAlign = ctl.status {
                            ProgressView(value: ctl.progress).frame(width: 44)
                        }
                        Text(hint).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, DS.Spacing.m)
                    .padding(.vertical, DS.Spacing.s)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .transition(.opacity)
                }
                Spacer()
                if ctl.hasRoute {
                    bottom()
                    .padding(DS.Spacing.l)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.sheet, style: .continuous))
                }
            }
            .padding(.horizontal, DS.Spacing.m)
            .padding(.vertical, DS.Spacing.s)
            .animation(.easeInOut(duration: 0.25), value: ctl.status)
        }
        .onAppear { ctl.checkPermission() }
        .onChange(of: ctl.exitReason) { r in if let r { onClose(r) } }
        .onChange(of: engine.phase) { p in if p != .live { onClose(nil) } }
    }

    private var hint: String? {
        switch ctl.status {
        case .waitingForFix: return "正在确认你的位置…"
        case .walkToAlign: return "举着手机沿路线往前走几步，路线就会出现在地上"
        case .positionLost: return "定位信号弱，路线暂时隐藏"
        case .trackingLimited: return "画面太暗或晃动太快，路线暂时隐藏"
        case .ready: return ctl.hasRoute ? nil : "还没选目的地：点左上角「地图」，搜索一个地点后再打开 AR，路线会画在地上"
        }
    }
}
