import AppKit
import Foundation
import HPASSKit
import Metal
import SceneKit

// 导航页 3D 视图离屏检查（CI，macOS）。
//
// 用 App 里同一个 Store3DScene 和同一组跟随相机参数（Store3DScene.navFollow），在合成的办公室地图上
// 模拟一个人沿走廊走、拐进房间、掉头，每一步检查：
//   1. 相机不横滚（相机的「右」方向是水平的）—— 2026-12-09 实测地平线歪了，就是横滚累积
//   2. 相机在地板上方
//   3. 人形在画面里、在中线偏上（下面有抽屉）
// 再输出几张截图（跟随、总览）到输出目录。有一项不过就以非 0 退出。
//
// 用法：swift run render3d [输出目录]（先把 ios/HPASSApp/HPASSApp/Store3DScene.swift 复制到 Sources/render3d/）

/// App 里涂色图层的类型（SurveyEngine.swift），这里只要能编译
final class PaintLayer {
    let image: CGImage
    let rect: CGRect
    init(image: CGImage, rect: CGRect) { self.image = image; self.rect = rect }
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "out", isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// MARK: 合成办公室（cm）：北边三间房，南边一条走廊

func wall(_ a: Point2, _ b: Point2, type: String = "MapWall") -> (shapeType: String, x: Double, y: Double, width: Double, height: Double, rotation: Double) {
    let c = (a + b) * 0.5
    return (type, c.x, c.y, a.distance(to: b), 12, atan2(b.y - a.y, b.x - a.x) * 180 / .pi)
}
var others = [
    wall(Point2(0, 0), Point2(2000, 0)), wall(Point2(0, 700), Point2(2000, 700)),
    wall(Point2(0, 0), Point2(0, 700)), wall(Point2(2000, 0), Point2(2000, 700)),
    wall(Point2(0, 400), Point2(300, 400)), wall(Point2(400, 400), Point2(1550, 400)), wall(Point2(1650, 400), Point2(2000, 400)),
    wall(Point2(800, 0), Point2(800, 400)), wall(Point2(1200, 0), Point2(1200, 400)),
]
others.append(wall(Point2(300, 400), Point2(400, 400), type: "MapDoor"))
others.append(wall(Point2(1550, 400), Point2(1650, 400), type: "MapDoor"))
let furniture = [
    ShelfRect(code: "Room-table-1", x: 300, y: 150, width: 200, height: 100, rotation: 0, heightCm: 75),
    ShelfRect(code: "Room-storage-1", x: 1000, y: 60, width: 300, height: 50, rotation: 0, heightCm: 200),
    ShelfRect(code: "Room-table-2", x: 1600, y: 200, width: 200, height: 100, rotation: 0, heightCm: 75),
]
let map = StoreMap(floorName: "1F", width: 2000, height: 700, shelves: furniture, crosses: [], others: others)

let scene = Store3DScene(map: map)
let route = [Point2(100, 550), Point2(1600, 550), Point2(1600, 200)]
scene.setRoute(route, targets: [route.last!])

// MARK: 走一圈

var path: [(Point2, Double)] = []      // 位置（cm）、航向（0 = 地图 +y，dx = sin）
func add(from a: Point2, to b: Point2, step: Double = 40) {
    let d = a.distance(to: b), h = atan2(b.x - a.x, b.y - a.y)
    var s = 0.0
    while s < d { path.append((a + (b - a) * (s / d), h)); s += step }
}
add(from: Point2(100, 550), to: Point2(1600, 550))      // 往东走廊
add(from: Point2(1600, 550), to: Point2(1600, 200))     // 左转进会议室
add(from: Point2(1600, 200), to: Point2(1600, 600))     // 掉头出来
add(from: Point2(1600, 600), to: Point2(200, 600))      // 往西走回去

let f = Store3DScene.navFollow
var failures: [String] = []
var trail: [Point2] = []
let size = CGSize(width: 390, height: 844)
let fov = Double(Store3DScene.fov) * .pi / 180
var worstRoll = 0.0, worstAvatarY = (lo: 1.0, hi: 0.0)

for (i, (p, h)) in path.enumerated() {
    trail.append(p)
    scene.setTrail(trail)
    scene.setPose(position: p, headingRad: h, uncertaintyCm: 150, headingReliable: true)
    scene.followAvatar(back: f.back, up: f.up, ahead: f.ahead, targetY: f.targetY, smoothed: true)
    let cam = scene.cameraNode
    let right = cam.worldRight
    let roll = abs(Double(right.y))
    worstRoll = max(worstRoll, roll)
    if roll > 1e-3 { failures.append("第 \(i) 步：相机横滚（right.y = \(roll)）") }
    if Double(cam.worldPosition.y) < 2 { failures.append("第 \(i) 步：相机太低（y = \(cam.worldPosition.y)）") }
    // 人形在屏幕上的位置（0 = 顶，1 = 底）
    let local = cam.convertPosition(SCNVector3(p.x / 100, 0.25, p.y / 100), from: nil)
    let z = -Double(local.z)
    guard z > 0.1 else { failures.append("第 \(i) 步：人形在相机后面"); continue }
    let ny = Double(local.y) / z / tan(fov / 2)
    let nx = Double(local.x) / z / (tan(fov / 2) * Double(size.width / size.height))
    let sy = 0.5 - ny / 2, sx = 0.5 + nx / 2
    worstAvatarY = (min(worstAvatarY.lo, sy), max(worstAvatarY.hi, sy))
    // 拐弯时相机平滑转向，人会暂时偏一点；只要求一直在画面里、在抽屉（下 45%）上面
    if !(0.12...0.55).contains(sy) || !(0.1...0.9).contains(sx) {
        failures.append("第 \(i) 步：人形不在画面上半部（x \(String(format: "%.2f", sx))，y \(String(format: "%.2f", sy))）")
    }
}
print("步数 \(path.count)，最大横滚 \(worstRoll)，人形纵向位置 \(String(format: "%.2f", worstAvatarY.lo))～\(String(format: "%.2f", worstAvatarY.hi))")

// MARK: 截图

func snapshot(_ name: String) {
    guard let dev = MTLCreateSystemDefaultDevice() else { print("没有 Metal 设备，跳过截图 \(name)"); return }
    let r = SCNRenderer(device: dev, options: nil)
    r.scene = scene.scene
    r.pointOfView = scene.cameraNode
    let img = r.snapshot(atTime: 0, with: CGSize(width: size.width * 2, height: size.height * 2), antialiasingMode: .multisampling4X)
    guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: outDir.appendingPathComponent("\(name).png"))
    print("截图 \(name).png")
}

// 走廊中间、刚拐进房间、掉头后各一张
for (name, k) in [("follow_corridor", path.count / 5), ("follow_room", path.count * 2 / 5), ("follow_back", path.count * 3 / 4)] {
    let (p, h) = path[k]
    for _ in 0..<12 {     // 让平滑的相机朝向追上
        scene.setPose(position: p, headingRad: h, uncertaintyCm: 150, headingReliable: true)
    }
    scene.setTrail(Array(trail.prefix(k + 1)))
    scene.followAvatar(back: f.back, up: f.up, ahead: f.ahead, targetY: f.targetY, smoothed: true)
    snapshot(name)
}
scene.setCamera(.overview)
snapshot("overview")

if failures.isEmpty {
    print("3D 相机检查通过")
} else {
    print("3D 相机检查不通过（\(failures.count) 项）：")
    for f in failures.prefix(30) { print("  " + f) }
    exit(1)
}
