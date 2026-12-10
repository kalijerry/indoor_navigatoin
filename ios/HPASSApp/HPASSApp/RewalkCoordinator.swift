import AVFoundation
import CoreMotion
import HPASSKit
import SwiftUI

/// 只有这个协调器把「下一趟」变成一次真实录制。进度与待补记指针一起存，先写会话再记完成。
@MainActor
final class RewalkCoordinator: ObservableObject {
    struct Entry: Codable, Identifiable {
        var plan: RewalkPlan
        let mapID: String
        var id: UUID { plan.id }
    }

    struct Pending: Codable {
        let planID: UUID
        let walkID: UUID
        let sessionID: String
        let startedAt: Date
        let timeZone: TimeZone
        // App 升级后容器绝对路径可能变化。
        let relativeDirectory: String
    }

    private struct Book: Codable {
        var entries: [Entry] = []
        var selected: UUID?
        var pending: Pending?
    }
    private let key = "hpass.rewalk.book.v1"
    @Published private var book = Book()
    @Published private(set) var checking = false
    @Published private(set) var recording: RewalkRecording?
    @Published private(set) var loadFailed = false
    @Published var message: String?
    let calibration = MagCalibrationCenter()
    private var attempt: UUID?

    var entries: [Entry] { book.entries }
    var selected: Entry? { entries.first { $0.id == (book.pending?.planID ?? book.selected) } }
    var pending: Pending? { book.pending }
    var busy: Bool { checking || recording != nil || pending != nil }

    init() {
        guard let data = UserDefaults.standard.data(forKey: key) else { return }
        do { book = try JSONDecoder().decode(Book.self, from: data) }
        catch { loadFailed = true; message = "无法读取复走计划，已保留原档；请勿卸载或覆盖。" }
    }

    private func persist(_ value: Book) throws {
        guard !loadFailed else { throw Issue("计划无法读取，未覆盖原档。") }
        UserDefaults.standard.set(try JSONEncoder().encode(value), forKey: key)
        book = value
    }

    func create(route: String, segment: String) {
        guard !busy, let mapID = MapLibrary.shared.activeId else {
            message = "先到地图库选好本段所在的地图。"; return
        }
        let route = route.trimmingCharacters(in: .whitespacesAndNewlines)
        let segment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !route.isEmpty, !segment.isEmpty else { message = "请填写路线名和路段名。"; return }
        let entry = Entry(plan: RewalkPlan(route: route, segment: segment), mapID: mapID)
        var copy = book
        copy.entries.append(entry)
        copy.selected = entry.id
        do { try persist(copy); message = nil } catch { message = error.localizedDescription }
    }

    func select(_ id: UUID) {
        guard !busy else { return }
        var copy = book
        copy.selected = id
        do { try persist(copy); message = nil } catch { message = error.localizedDescription }
    }

    // 普通导航会随首页自动启动；允许先做无副作用的检查，再结束它。不能接管测试会话。
    var ordinaryLive: Bool {
        let engine = AppEngines.shared.magnetic
        return engine.phase == .live && engine.liveExtraMeta == nil && engine.onLiveStopped == nil && !engine.reviewMode
            && SensorArbiter.shared.current == "地磁定位"
    }

    private func check(_ entry: Entry, allowOrdinaryLive: Bool = false) throws {
        guard AppMode.shared.developer, !DemoMode.isOn, AppEngines.shared.hasVenueMap,
              MapLibrary.shared.activeId == entry.mapID else {
            throw Issue("请在开发者模式选回本段的场地地图，再开始复走。")
        }
        if let reason = entry.plan.reasonCannotStart(at: Date()) { throw Issue(reason) }
        if entry.plan.nextWalk?.role == .blind && MagMapStore.shared.field == nil {
            throw Issue("盲评需要当前场地的磁场图；请先安装地图再试。")
        }
        if ordinaryLive, let calibration = AppEngines.shared.magnetic.calibrationHint {
            throw Issue(calibration + "。不要中断偏置核验；完成后再开始复走。")
        }
        let idle = SensorArbiter.shared.current == nil && AppEngines.shared.magnetic.phase == .idle
        guard (idle || (allowOrdinaryLive && ordinaryLive)), !AppEngines.shared.survey.isRunning else {
            throw Issue("传感器正被占用。请先结束现有定位、采集或测试，再开始独立的一趟。")
        }
        let motion = CMMotionManager()
        guard motion.isDeviceMotionAvailable, motion.isMagnetometerAvailable,
              ARKitLogger.isSupported else { throw Issue("设备缺少 AR 世界跟踪、运动传感器或磁力计。") }
        let disk = try FileManager.default.attributesOfFileSystem(forPath: MapLibrary.docs.path)
        guard let free = disk[.systemFreeSize] as? NSNumber, free.int64Value >= 200 * 1024 * 1024 else {
            throw Issue("无法确认至少 200 MiB 的可用空间，请清理存储后重试。")
        }
    }

    func start(replacingOrdinaryLive: Bool) async {
        guard !busy, !loadFailed, let entry = selected, let walk = entry.plan.nextWalk else { return }
        let token = UUID()
        attempt = token
        checking = true
        message = nil
        do {
            try check(entry, allowOrdinaryLive: replacingOrdinaryLive)
            try await Self.permissions()
            guard attempt == token else { return }
            try check(entry, allowOrdinaryLive: replacingOrdinaryLive)
            if replacingOrdinaryLive && ordinaryLive {
                AppEngines.shared.magnetic.stopNavigation()
                AppEngines.shared.magnetic.stopLive()
            }
            try check(entry)
            calibration.gate(onFailure: { [weak self] text in self?.finishCheck(token, error: text) }) { [weak self] in
                guard let self, self.attempt == token else { return }
                do {
                    try self.check(entry)
                    guard UIApplication.shared.applicationState == .active, MagBiasStore.loadValid() != nil else {
                        throw Issue("请保持前台并完成磁偏置体检，再开始复走。")
                    }
                    let run = try RewalkRecording.start(plan: entry.plan, walk: walk)
                    do {
                        if let reason = entry.plan.reasonCannotStart(at: run.startedAt) { throw Issue(reason) }
                        let prefix = MapLibrary.docs.standardizedFileURL.path + "/"
                        let path = run.directory.standardizedFileURL.path
                        guard path.hasPrefix(prefix) else { throw Issue("找不到本次会话目录。") }
                        var copy = self.book
                        copy.pending = Pending(planID: entry.id, walkID: walk.id, sessionID: run.sessionID,
                                               startedAt: run.startedAt, timeZone: .current,
                                               relativeDirectory: String(path.dropFirst(prefix.count)))
                        try self.persist(copy)
                        self.recording = run
                    } catch { run.stop(); throw error }
                    self.finishCheck(token, error: nil)
                } catch { self.finishCheck(token, error: error.localizedDescription) }
            }
        } catch { finishCheck(token, error: error.localizedDescription) }
    }

    func cancelCheck() {
        guard checking else { return }
        attempt = nil
        checking = false
        calibration.cancelVerifiedGate()
        message = "已取消，未开始录制。"
    }

    private func finishCheck(_ token: UUID, error: String?) {
        guard attempt == token else { return }
        attempt = nil
        checking = false
        message = error
    }

    private static func permissions() async throws {
        let camera = AVCaptureDevice.authorizationStatus(for: .video)
        if camera == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw Issue("复走需要相机权限来记录 AR 真值。") }
        } else if camera != .authorized { throw Issue("请在系统设置中允许本 App 使用相机。") }
        if CMPedometer.authorizationStatus() == .notDetermined {
            // CoreMotion 没有独立的请求授权按钮；一次只读查询触发系统运动权限框。
            let pedometer = CMPedometer()
            let now = Date()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                pedometer.queryPedometerData(from: now.addingTimeInterval(-60), to: now) { _, _ in
                    withExtendedLifetime(pedometer) { continuation.resume() }
                }
            }
        }
        guard CMPedometer.authorizationStatus() == .authorized else {
            throw Issue("运动权限未获准。请在系统设置 → 隐私与安全性 → 运动与健身中允许本 App。")
        }
    }

    func stop() {
        recording?.stop()
        recording = nil
    }

    /// 质量保护等也可能从引擎内部停录。
    func checkForStop() {
        if let recording, !recording.isRunning {
            let engines = AppEngines.shared
            let blind = selected?.plan.nextWalk?.role == .blind
            message = blind ? engines.magnetic.lastError : (engines.survey.qualityStopReason ?? engines.survey.lastError)
            stop()
        }
    }

    func save(tags: [String], note: String) {
        guard recording == nil, let p = pending, let i = entries.firstIndex(where: { $0.id == p.planID }),
              let walk = entries[i].plan.nextWalk, walk.id == p.walkID else {
            message = "待补记的会话与计划不一致，未计入进度。"; return
        }
        var copy = book
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = p.timeZone
        do {
            try copy.entries[i].plan.complete(walkID: p.walkID, sessionID: p.sessionID, date: p.startedAt,
                                              notes: note, tags: tags, calendar: calendar)
            let directory = MapLibrary.docs.appendingPathComponent(p.relativeDirectory, isDirectory: true)
            guard directory.lastPathComponent == p.sessionID else { throw Issue("待补记的目录与会话编号不符，未计入。") }
            try RewalkRecording.saveAnnotation(directory: directory, plan: entries[i].plan, walk: walk, tags: tags, note: note)
            copy.pending = nil
            try persist(copy)
            message = nil
        } catch { message = error.localizedDescription }
    }

    /// 不删采集文件。中断或无法核验的会话不能计为一票，也不能卡住其后的补走。
    func discardPending() {
        guard recording == nil, pending != nil else { return }
        var copy = book
        copy.pending = nil
        do { try persist(copy); message = "本趟未计入计划，原始文件保留。请重走当前趟。" }
        catch { message = error.localizedDescription }
    }

    private struct Issue: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
