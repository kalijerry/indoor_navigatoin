import ARKit
import Darwin
import Foundation
import HPASSKit

/// A handle to one real recorder directory, never the "last session" from a previous run.
@MainActor
final class RewalkRecording {
    let directory: URL
    let startedAt: Date
    var sessionID: String { directory.lastPathComponent }
    private let plan: RewalkPlan
    private let walk: RewalkWalk
    private var truthCamera: ARKitLogger?
    private var truthAnchors: CSVWriter?
    private var firstPin: (map: Point2, ar: Point2)?
    private(set) var truthAnchorCount = 0

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    /// Per **attempt**, not per scheduled walk. A same-second retry cannot overwrite a partial take.
    static func freshSuffix() -> String { "_rewalk_" + UUID().uuidString }

    /// Even a partial recording with no readable meta must not be uploaded or included in ordinary map builds.
    nonisolated static func isReserved(_ dir: URL) -> Bool {
        var parts = dir.lastPathComponent.split(separator: "_")
        if parts.last == "files" { parts.removeLast() }
        guard let attempt = parts.popLast() else { return false }
        return parts.last == "rewalk" && UUID(uuidString: String(attempt)) != nil
    }

    static func start(plan: RewalkPlan, walk: RewalkWalk) throws -> RewalkRecording {
        let engines = AppEngines.shared
        guard plan.nextWalk == walk else { throw Failure("这不是当前待走的趟次。") }
        guard ARKitLogger.isSupported else { throw Failure("设备不支持 AR 世界跟踪，不能记录独立真值。") }
        guard SensorArbiter.shared.current == nil, engines.magnetic.phase == .idle, !engines.survey.isRunning else {
            throw Failure("请先结束正在使用传感器的会话，再开始复走。")
        }
        guard let bias = MagBiasStore.loadValid() else { throw Failure("磁偏置存档已失效，请重新校准并核验。") }
        let info: [String: Any] = [
            "plan_id": plan.id.uuidString, "walk_id": walk.id.uuidString, "walk_kind": walk.role.rawValue,
            "route": plan.route, "segment": plan.segment, "direction": walk.direction.rawValue,
            "time_zone": TimeZone.current.identifier, "ar_role": "truth_only",
            "bias_saved_ms": bias.savedMs, "bias_source": bias.source,
            "annotation_saved": false
        ]
        if walk.role != .blind {
            let survey = engines.survey
            survey.start(note: "", rewalk: info)
            guard survey.isRunning, let dir = survey.recorder.currentSessionDir else {
                throw Failure(survey.lastError ?? "采集会话未启动。")
            }
            do { return try Self(directory: dir, plan: plan, walk: walk) }
            catch { survey.stop(); throw error }
        }

        guard MagMapStore.shared.field != nil else { throw Failure("当前地图没有磁场图，不能盲评冷启动。") }
        let engine = engines.magnetic
        engine.startLive(rewalk: info)
        guard engine.phase == .live else { throw Failure(engine.lastError ?? "实时定位未启动。") }
        do {
            guard let dir = engine.liveSessionDir else { throw Failure("实时会话目录未创建，请检查存储空间。") }
            let record = try Self(directory: dir, plan: plan, walk: walk)
            // This logger has NO pose, depth, relocalization or OCR callbacks into MagneticEngine.
            // Even if another screen takes the sensors, stopLive closes this camera and both files.
            let camera = ARKitLogger()
            camera.onError = { message in
                Task { @MainActor in
                    engine.rewalkCameraFailed("AR 真值相机中断：\(message)", directory: dir)
                }
            }
            record.truthCamera = camera
            engine.onLiveStopped = { record.closeTruth() }
            record.truthAnchors = try CSVWriter(url: dir.appendingPathComponent("anchors.csv"),
                                                 header: "t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note")
            try camera.start(dir: dir)
            engine.startColdSearch()
            guard engine.isTracking else { throw Failure(engine.lastError ?? "盲评冷启动失败。") }
            return record
        } catch {
            engine.stopLive()
            throw error
        }
    }

    private init(directory: URL, plan: RewalkPlan, walk: RewalkWalk) throws {
        let (meta, _) = try Self.readMeta(directory, plan: plan, walk: walk)
        guard let ms = meta["start_ms"] as? NSNumber else { throw Failure("会话缺少开始时间。") }
        self.directory = directory
        self.startedAt = Date(timeIntervalSince1970: ms.doubleValue / 1000)
        self.plan = plan
        self.walk = walk
    }

    var isRunning: Bool {
        let e = AppEngines.shared
        return walk.role == .blind ? (e.magnetic.phase == .live && e.magnetic.liveSessionDir == directory)
            : (e.survey.isRunning && e.survey.recorder.currentSessionDir == directory)
    }

    /// Offline alignment only: the operator may mark the first known point *after* a blind start.
    func markTruth(at point: Point2) throws {
        guard isRunning, let frame = truthCamera?.session.currentFrame, let writer = truthAnchors,
              case .normal = frame.camera.trackingState,
              abs(ProcessInfo.processInfo.systemUptime - frame.timestamp) < 0.5 else {
            throw Failure("没有新鲜、跟踪正常的 AR 位姿。请在已知点稳住手机再标记。")
        }
        let p = frame.camera.transform.columns.3
        let ar = Point2(Double(p.x) * 100, Double(p.z) * 100)
        if truthAnchorCount == 1, let first = firstPin {
            let mapDistance = point.distance(to: first.map), arDistance = ar.distance(to: first.ar)
            guard mapDistance >= 500, arDistance > 0, (0.9...1.1).contains(mapDistance / arDistance) else {
                throw Failure("第二个真值点须距第一个至少 5 m，地图间距与 AR 位移须一致（±10%）。请核对位置再标记。")
            }
        }
        let t = Int64(((Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime + frame.timestamp) * 1000).rounded())
        let kind = truthAnchorCount == 0 ? "start" : "reanchor"
        writer.append("\(t),\(kind),\(Fmt.f(point.x, 1)),\(Fmt.f(point.y, 1)),\(Fmt.f(ar.x, 1)),\(Fmt.f(ar.y, 1)),,已知点真值")
        writer.flush()
        if firstPin == nil { firstPin = (point, ar) }
        truthAnchorCount += 1
    }

    private func closeTruth() {
        truthCamera?.stop(); truthCamera = nil
        truthAnchors?.close(); truthAnchors = nil
    }

    func stop() {
        guard isRunning else { return }
        if walk.role == .blind { AppEngines.shared.magnetic.stopLive() }
        else { AppEngines.shared.survey.stop() }
    }

    func saveAnnotation(tags: [String], note: String) throws {
        try Self.saveAnnotation(directory: directory, plan: plan, walk: walk, tags: tags, note: note)
    }

    private static func readMeta(_ dir: URL, plan: RewalkPlan, walk: RewalkWalk) throws -> ([String: Any], [String: Any]) {
        let blind = walk.role == .blind
        let expectedRoot = blind ? LiveSessionUploader.tracksRoot : Recorder.sessionsRoot
        guard isReserved(dir), dir.deletingLastPathComponent().standardizedFileURL.path == expectedRoot.standardizedFileURL.path,
              let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
              let meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = meta["rewalk"] as? [String: Any],
              info["plan_id"] as? String == plan.id.uuidString, info["walk_id"] as? String == walk.id.uuidString,
              info["walk_kind"] as? String == walk.role.rawValue, info["route"] as? String == plan.route,
              info["segment"] as? String == plan.segment, info["direction"] as? String == walk.direction.rawValue,
              meta["survey"] as? Bool == !blind, (meta["live"] as? Bool ?? false) == blind else {
            throw Failure("复走会话目录、类型或计划编号不符，不能把它记作本趟。")
        }
        return (meta, info)
    }

    /// Bounded memory; in the common case we only inspect the first few rows of large sensor logs.
    private static func hasRow(_ dir: URL, _ name: String, where matches: ([Substring]) -> Bool) -> Bool {
        guard let file = fopen(dir.appendingPathComponent(name).path, "r") else { return false }
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line); fclose(file) }
        _ = getline(&line, &capacity, file) // header
        while getline(&line, &capacity, file) > 0, let row = line {
            if matches(String(cString: row).trimmingCharacters(in: .newlines)
                .split(separator: ",", omittingEmptySubsequences: false)) { return true }
        }
        return false
    }

    private static func hasNormalPose(_ dir: URL) -> Bool {
        hasRow(dir, "arkit_pose.csv") { $0.count >= 9 && $0[8] == "2" && Int64($0[0]) != nil }
    }

    var hasARTruth: Bool { Self.hasNormalPose(directory) }

    /// Reopen the *same* finished take on retry/relaunch. Only an atomic note write may advance the plan.
    static func saveAnnotation(directory: URL, plan: RewalkPlan, walk: RewalkWalk, tags: [String], note: String) throws {
        var (meta, info) = try readMeta(directory, plan: plan, walk: walk)
        guard let start = meta["start_ms"] as? NSNumber, let end = meta["end_ms"] as? NSNumber,
              end.int64Value >= start.int64Value, meta["in_progress"] as? Bool != true else {
            throw Failure("会话没有完整停止记录，不能计入进度。请重走这一趟。")
        }
        let isNormal = hasNormalPose(directory)
        var reason: String?
        if let issue = info["capture_error"] as? String {
            reason = issue
        } else if !isNormal || !hasRow(directory, "imu.csv", where: { $0.count >= 10 && Int64($0[0]) != nil })
            || !hasRow(directory, "mag_raw.csv", where: { $0.count >= 4 && Int64($0[0]) != nil }) {
            reason = "缺少实录惯导、原始磁场或跟踪正常的 AR 位姿。"
        } else if !hasRow(directory, "anchors.csv", where: { $0.count >= 7 && $0[1] == "start" }) {
            reason = "缺少已知点真值锚。"
        } else if walk.role == .blind {
            let events = meta["mag_calibration_events"] as? [[String: Any]] ?? []
            if meta["mag_pollution"] as? Bool == true || events.contains(where: {
                guard let kind = $0["kind"] as? String else { return false }
                return ["start", "rejected", "timeout"].contains(kind)
            }) {
                reason = "盲评途中磁偏置失效或重新校准，即使后来恢复也不能计为整趟；请重新体检。"
            } else if !hasRow(directory, "anchors.csv", where: { $0.count >= 7 && $0[1] == "reanchor" })
                || !FileManager.default.fileExists(atPath: directory.appendingPathComponent("track.csv").path) {
                reason = "盲评缺少第二个已知点真值锚或实时定位记录。"
            }
        } else if meta["quality_kept"] as? Bool != true {
            reason = meta["quality_reason"] as? String ?? "采集质量未通过。"
        }
        var calendar = Calendar(identifier: .gregorian)
        if let id = info["time_zone"] as? String, let zone = TimeZone(identifier: id) { calendar.timeZone = zone }
        let date = Date(timeIntervalSince1970: start.doubleValue / 1000)
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        if let y = c.year, let m = c.month, let d = c.day { info["local_day"] = String(format: "%04d-%02d-%02d", y, m, d) }
        info["day_part"] = RewalkDayPart(date: date, calendar: calendar).rawValue
        info["session_id"] = directory.lastPathComponent
        info["normal_ar_recorded"] = isNormal
        if let reason { info["recording_issue"] = reason }
        else { info.removeValue(forKey: "recording_issue") }
        info["tags"] = tags
        info["note"] = note
        info["annotation_saved"] = true
        meta["rewalk"] = info
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("meta.json"), options: .atomic)
        if let reason { throw Failure("备注已保存，但本次不计入：\(reason) 请重走这一趟。") }
    }
}
