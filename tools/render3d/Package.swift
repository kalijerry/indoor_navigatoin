// swift-tools-version:5.9
// 3D 场景离屏检查：在 Mac 上用 App 里的 Store3DScene 渲染导航页 3D 视图，检查相机（不横滚、在地板上方、人在画面里），
// 并输出几张截图。Store3DScene.swift 由 CI 从 ios/HPASSApp/HPASSApp 复制进来（不重复提交）。
import PackageDescription

let package = Package(
    name: "render3d",
    platforms: [.macOS(.v13)],
    dependencies: [.package(path: "../../ios/HPASSKit")],
    targets: [
        .executableTarget(name: "render3d", dependencies: [.product(name: "HPASSKit", package: "HPASSKit")]),
    ]
)
