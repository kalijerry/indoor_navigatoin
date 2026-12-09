import HPASSKit
import SceneKit
import SwiftUI

/// 「导航」页的 3D 视图：只显示，不改定位。
///
/// 场景按地图建一次（地图换了才重建），之后每次界面刷新只把位置、朝向、轨迹、路线推进去，
/// 轨迹和路线没变就不重建几何体。跟随视角下相机跟在人身后、平滑转向；航向不可信时相机不跟着转。
@MainActor
final class Navigate3DModel: ObservableObject {
    private(set) var scene: Store3DScene?
    private var signature = ""

    /// 地图换了就重建场景。
    func ensure(map: StoreMap) -> Store3DScene {
        let sig = "\(Int(map.width))x\(Int(map.height))/\(map.shelves.count)/\(map.crosses.count)/\(map.floor.count)/\(map.others.count)/\(map.floorName ?? "")"
        if let s = scene, sig == signature { return s }
        let s = Store3DScene(map: map)
        scene = s
        signature = sig
        AppLog.i("3D", "导航 3D 场景已建好：\(map.physicalShelves.count) 个障碍物")
        return s
    }

    /// 切回 2D 后释放场景（几千个顶点的几何体和纹理），下次切 3D 再建。
    func release() {
        scene = nil
        signature = ""
    }
}

/// 导航 3D 视图的输入：一次刷新要推给场景的全部状态。
struct Navigate3DState: Equatable {
    var position: Point2?
    var headingRad: Double
    var headingReliable: Bool
    var uncertaintyCm: Double
    var stale: Bool
    var trail: [Point2]
    var route: [Point2]
    var targets: [Point2]
    var follow: Bool
    /// 每加 1 就回到总览视角（「显示全图」按钮）
    var overviewToken: Int
}

struct Navigate3DView: UIViewRepresentable {
    let scene: Store3DScene
    let state: Navigate3DState

    final class Coordinator {
        var overviewToken = -1
        var wasFollowing = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.scene = scene.scene
        v.pointOfView = scene.cameraNode
        v.antialiasingMode = .multisampling2X
        v.backgroundColor = .secondarySystemBackground
        let cc = v.defaultCameraController
        cc.interactionMode = .orbitTurntable
        cc.inertiaEnabled = true
        // 总览手势：不许转到地板下面去、也不许翻过头顶（实测转到地板下就成了「从下往上看」）
        cc.minimumVerticalAngle = 10
        cc.maximumVerticalAngle = 89
        cc.target = scene.contentCenter
        v.rendersContinuously = false
        // 导航页常开：30 帧够看，省电降温
        v.preferredFramesPerSecond = 30
        v.isAccessibilityElement = true
        v.accessibilityLabel = "3D 地图"
        push(to: v, coordinator: context.coordinator, animated: false)
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        if v.scene !== scene.scene { v.scene = scene.scene; v.pointOfView = scene.cameraNode }
        push(to: v, coordinator: context.coordinator, animated: true)
    }

    private func push(to v: SCNView, coordinator c: Coordinator, animated: Bool) {
        let s = scene
        s.setStale(state.stale)
        s.setTrail(state.trail)
        s.setRoute(state.route, targets: state.targets)
        SCNTransaction.begin()
        // 位置每 0.2 s 更新一次：用同样长的动画补帧，人形和相机平滑移动，不跳
        SCNTransaction.animationDuration = animated ? 0.25 : 0
        s.setPose(position: state.position, headingRad: state.headingRad,
                  uncertaintyCm: state.uncertaintyCm, headingReliable: state.headingReliable)
        let following = state.follow && state.position != nil
        if following {
            if !c.wasFollowing { v.defaultCameraController.stopInertia() }
            let f = Store3DScene.navFollow
            s.followAvatar(back: f.back, up: f.up, ahead: f.ahead, targetY: f.targetY, smoothed: true)
        } else if c.overviewToken != state.overviewToken || c.wasFollowing {
            v.defaultCameraController.stopInertia()
            s.setCamera(.overview)
            v.defaultCameraController.target = s.contentCenter
        }
        SCNTransaction.commit()
        c.overviewToken = state.overviewToken
        c.wasFollowing = following
        // 跟随时相机由程序控制；不跟随时可以单指转、双指缩放 / 平移
        v.allowsCameraControl = !following
        if following { v.pointOfView = s.cameraNode }
    }
}
