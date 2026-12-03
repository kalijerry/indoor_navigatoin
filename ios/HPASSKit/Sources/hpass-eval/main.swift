import Foundation
import HPASSKit

// 定位精度评估：建图会话生成磁场图 + 蓝牙指纹，测试会话冷启动回放，和各自的采集轨迹比。
//
//   swift run -c release hpass-eval --map map.json --build s1,s2 --test t1,t2 [--no-ble] [--json report.json]
//
// 会话目录里要有 imu.csv、arkit_pose.csv、anchors.csv（建图采集会话的格式），mag_raw.csv / ble.csv 可选。
//
//   --motion poses|pdr-imu        粒子滤波的运动：位姿（默认）/ 真实 IMU 计步推算（同 App 实时定位页的 FusionEngine 配置）
//   --start-heading truth|unknown 已知起点（--oracle-start）的起步朝向：真值前 1.5 m 方向（默认）/ 整圆撒开
//   --no-reference               冷启动计步回放不读真值、不按参考时段裁切；CSV 的参考列留空
//   --track-out track.csv         每个运动节拍一行估计 + 参考（tools/lab/office_metrics.py 用）
//   --cadence-out PATH             仅限 pdr-imu；无坐标的逐拍诊断输出，使用私有临时目录中未占用的路径
//   --sequence-audit-out audit.json  盲测首个就绪地磁窗口的限额检索和离线穷举
//   --sequence-audit-min-cm cm  只在指定累积惯导路程后取首个就绪窗口
//   --sequence-audit-field-out field.json  审计专用的全精度地磁图
//   --sequence-geometry-in windows.json --sequence-geometry-out scores.json  离线形状对照，地图须含 magField
//   --sequence-offset-audit-in windows.json --sequence-offset-audit-out scores.json  离线固定整图位姿的偏移先验对照
//   --magnetic-waypoint-in timestamps.json --magnetic-waypoint-out features.json  只回放传感器与地磁特征
//   --carry-motion                pdr-imu 时打开携带无关的运动模型 + 粒子按携带模式重撒 + 步长 K 在线标定（App 同一套接法）
//   --walking-direction           在小地图无罗盘 PDR 档显式打开混合估计（默认保留 #109）
//   --stationary-freeze           pdr-imu 时打开静止冻结（惯导说没在动就算静止；办公室坐着不动用，配合 --rooms）
//   --dr-dump dr.csv              诊断：只对 --test 跑纯计步推算（起点 / 朝向取参考轨迹），逐拍写 CSV，给 tools/bench/dr_decompose.py 拆误差
//   --residuals res.csv           只导出测试会话「实测特征 vs 地图在参考位置」的残差（含参考坐标），不跑定位；
//                                 没有 truth.csv 的会话用它自己的锚点对齐当参考（留一法，tools/bench/map_cv.py 用）
//   --field-out field.json        把建好的磁场图（magField 节点）写出来
//   --carry-k                     pdr-imu + --carry-motion 时按 App 的做法跨会话带着在线标定学到的分模式步长 K（StepScaleStore）：
//                                 测试会话按开始时间排序依次回放，第 k 次回放的每个会话从前一个会话结束时学到的 K 开始
//                                 （第一个会话从 --k-state 读到的、或空 = App 第一次用）。报告带 sequenceIndex
//   --k-state k.json              --carry-k 的初始 / 结束状态（每次回放一份；文件存在就先读，回放完写回）：留一法逐折串起来用
//   --vio-k                       --carry-k 时每个测试会话回放（摄像头关）之后，再用它自己的 ARKit 位姿按 App 的视觉里程计标定
//                                 学一遍 K（这段路当时若是开着摄像头增强定位，App 会学到的；App 测绘时不学 K），带给下一个会话。合成位姿（公开数据集）别用
//   --posterior-k                 对照：按原来的做法把粒子步长比例后验写进 K（StepScaleCalibrator.learnFromPosterior）
//   --step-scale x                诊断：惯导步长整体乘 x（FusionConfig.stepLengthScale）
//   --odo-out odo.csv             诊断：纯推算 + 参考 + 估计 + 粒子步长比例及步长 K；
//                                 有粒子预测时附航向散布和触墙提案计数
//   --no-compass-free-heading     对照实验：关闭小地图无罗盘产品档，允许使用旧档罗盘
//   --fill-radius cm / --gp-length cm / --fill gp|idw   磁场图补空格的试验开关（默认 = 产品设置 150 / 100 / gp）
//   --no-tracking-calibration / --tracking-temperature T   跟踪似然的地图标定：不标定（老地图）/ 直接给温度（默认建图会话两折交叉验证标定）
//   --correlated-likelihood / --no-correlated-likelihood   强制使用 / 禁用 Bz、Bh 相关残差似然；
//                                 不传则沿用产品配置档。噪声参数未按场地拟合：
//   --c1-sigma-v µT  --c1-sigma-e µT  --c1-ell-cm cm  --c1-qb µT²/m  --c1-sigma-b0 µT
//   纯计步、无罗盘 / 无蓝牙冷启动对照：两组都加 --motion pdr-imu --no-cold-compass --no-ble。

func arg(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

let cli = CommandLine.arguments
let blindTrack = cli.contains("--blind-track")
let coldSequence = arg("--cold-sequence") ?? "0"
let sequenceRetrievalDiagnostics = cli.contains("--sequence-retrieval-diagnostics")
let sequenceAuditOut = arg("--sequence-audit-out")
let cadenceOut = arg("--cadence-out")
guard !cli.contains("--cadence-out") || (cli.filter { $0 == "--cadence-out" }.count == 1
    && cadenceOut.map { !$0.isEmpty && !$0.hasPrefix("--") } == true && arg("--motion") == "pdr-imu") else {
    print("--cadence-out requires an unused output path and --motion pdr-imu")
    exit(2)
}
let sequenceAuditMinimumDistance = arg("--sequence-audit-min-cm").flatMap(Double.init)
let resetAtMs = arg("--reset-at-ms").flatMap(Int64.init)
let recoveryWarmStart = cli.contains("--recovery-warm-start")
guard ["0", "1", "2", "3", "4", "5"].contains(coldSequence), !cli.contains("--cold-sequence") || arg("--cold-sequence") != nil else {
    print("--cold-sequence requires 0, 1, 2, 3, 4, or 5")
    exit(2)
}
guard !cli.contains("--reset-at-ms") || (resetAtMs != nil && blindTrack) else {
    print("--reset-at-ms requires an integer timestamp with --blind-track")
    exit(2)
}
guard !recoveryWarmStart || (blindTrack && resetAtMs != nil) else {
    print("--recovery-warm-start requires --blind-track and --reset-at-ms, with one warm_start.csv per test session")
    exit(2)
}
guard !cli.contains("--sequence-audit-out") || (sequenceAuditOut.map { !$0.hasPrefix("--") } == true
       && blindTrack && coldSequence == "0" && resetAtMs == nil && (arg("--runs") ?? "1") == "1") else {
    print("--sequence-audit-out requires a path, --blind-track, --cold-sequence 0, one run, and no forced reset")
    exit(2)
}
guard !cli.contains("--sequence-audit-min-cm") || (sequenceAuditOut != nil
    && sequenceAuditMinimumDistance.map { $0.isFinite && $0 >= 0 } == true) else {
    print("--sequence-audit-min-cm requires a nonnegative finite distance and --sequence-audit-out")
    exit(2)
}
if blindTrack && (arg("--motion") != "pdr-imu" || (arg("--track-out") == nil && sequenceAuditOut == nil) || !cli.contains("--no-ble")
    || ["--oracle-start", "--wifi", "--track-compass", "--cold-compass-deg", "--carry-k", "--k-state", "--vio-k",
        "--dr-dump", "--residual-out"].contains(where: cli.contains)) {
    print("--blind-track requires --motion pdr-imu, --no-ble, and --track-out or --sequence-audit-out, with no oracle or reference-motion options")
    exit(2)
}

func correlatedParameters() -> CorrelatedResidualModel.Parameters? {
    let args = CommandLine.arguments
    let enabled = args.contains("--correlated-likelihood")
    if enabled && args.contains("--no-correlated-likelihood") {
        print("不能同时指定 --correlated-likelihood 和 --no-correlated-likelihood")
        exit(2)
    }
    let defaults = CorrelatedResidualModel.Parameters.exploratory
    var values = ["--c1-sigma-v": defaults.observationSigmaUT,
                  "--c1-sigma-e": defaults.mapErrorSigmaUT,
                  "--c1-ell-cm": defaults.correlationLengthCm,
                  "--c1-qb": defaults.biasVariancePerMeter,
                  "--c1-sigma-b0": defaults.initialBiasSigmaUT]
    for (i, key) in args.enumerated() where key.hasPrefix("--c1-") {
        guard enabled, values[key] != nil, i + 1 < args.count,
              let v = Double(args[i + 1]), v.isFinite else {
            print("参数 \(key) 需要 --correlated-likelihood 和有效的数值")
            exit(2)
        }
        values[key] = v
    }
    guard enabled else { return nil }
    guard let model = CorrelatedResidualModel.Parameters(observationSigmaUT: values["--c1-sigma-v"]!,
            mapErrorSigmaUT: values["--c1-sigma-e"]!, correlationLengthCm: values["--c1-ell-cm"]!,
            biasVariancePerMeter: values["--c1-qb"]!, initialBiasSigmaUT: values["--c1-sigma-b0"]!) else {
        print("C1 的白噪声和相关长度须为正，其他噪声参数须非负")
        exit(2)
    }
    print("C1 地磁似然：" + values.keys.sorted().map { "\($0) \(values[$0]!)" }.joined(separator: " "))
    return model
}

// 逗号分隔的会话目录；某项下面没有 imu.csv 就当成「会话的父目录」，展开成所有子目录（公开数据集基准用）
func list(_ s: String?) -> [URL] {
    (s ?? "").split(separator: ",").flatMap { part -> [URL] in
        let u = URL(fileURLWithPath: String(part))
        if FileManager.default.fileExists(atPath: u.appendingPathComponent("imu.csv").path) { return [u] }
        let kids = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
        return kids.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("imu.csv").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

if let path = arg("--magnetic-waypoint-in") {
    guard let output = arg("--magnetic-waypoint-out") else {
        print("--magnetic-waypoint-in requires --magnetic-waypoint-out")
        exit(2)
    }
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let queries = try JSONDecoder().decode([MagneticWaypointAudit.Query].self, from: data)
        let results = try MagneticWaypointAudit.evaluate(queries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(results).write(to: URL(fileURLWithPath: output), options: .atomic)
        exit(0)
    } catch {
        print("磁场路标诊断失败：\(error)")
        exit(1)
    }
}
if let input = arg("--pdr-only-in") {
    guard let output = arg("--pdr-only-out"), arg("--map") == nil else {
        print("--pdr-only-in requires --pdr-only-out and takes only an IMU CSV")
        exit(2)
    }
    do {
        let rows = try DeadReckoningDump.runUnseeded(imuCSV: URL(fileURLWithPath: input))
        let csv = [DeadReckoningDump.csvHeader] + DeadReckoningDump.csvLines(session: "imu", rows: rows)
        try (csv.joined(separator: "\n") + "\n").write(toFile: output, atomically: true, encoding: .utf8)
        exit(0)
    } catch {
        print("Pure IMU replay failed")
        exit(1)
    }
}
guard let mapPath = arg("--map") else {
    print("用法：hpass-eval --map map.json --build 会话1,会话2 --test 会话3,会话4 [--no-ble] [--json 输出.json]")
    exit(2)
}
do {
    let correlatedLikelihood = correlatedParameters()
    let mapData = try Data(contentsOf: URL(fileURLWithPath: mapPath))
    let map = try StoreDataLoader.loadMap(mapData)
    if let input = arg("--sequence-persistence-in") {
        guard !blindTrack, let output = arg("--sequence-persistence-out"),
              let field = try StoreDataLoader.loadMagneticField(mapData) else {
            print("--sequence-persistence-in requires --sequence-persistence-out and an offline map with magField")
            exit(2)
        }
        let request = try JSONDecoder().decode(SequencePersistenceAudit.Request.self,
                                              from: Data(contentsOf: URL(fileURLWithPath: input)))
        let walkable = SessionEvaluator.walkable(map, rooms: cli.contains("--rooms"))
        let result = try SequencePersistenceAudit.evaluate(request, field: field, walkable: walkable, rooms: walkable?.rooms)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result).write(to: URL(fileURLWithPath: output), options: .atomic)
        exit(0)
    }
    if let input = arg("--sequence-offset-audit-in") {
        guard !blindTrack, let output = arg("--sequence-offset-audit-out"),
              let field = try StoreDataLoader.loadMagneticField(mapData) else {
            print("--sequence-offset-audit-in requires --sequence-offset-audit-out and an offline map with magField")
            exit(2)
        }
        let request = try JSONDecoder().decode(SequenceOffsetAudit.Request.self,
                                              from: Data(contentsOf: URL(fileURLWithPath: input)))
        let result = try SequenceOffsetAudit.evaluate(request, field: field, walkable: SessionEvaluator.walkable(map))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result).write(to: URL(fileURLWithPath: output), options: .atomic)
        exit(0)
    }
    if let input = arg("--sequence-geometry-in") {
        guard !blindTrack, let output = arg("--sequence-geometry-out"),
              let field = try StoreDataLoader.loadMagneticField(mapData) else {
            print("--sequence-geometry-in requires --sequence-geometry-out and an offline map with magField")
            exit(2)
        }
        let request = try JSONDecoder().decode(SequenceGeometryAudit.Request.self,
                                              from: Data(contentsOf: URL(fileURLWithPath: input)))
        let useGeometryRooms = cli.contains("--rooms")
        let walkable = SessionEvaluator.walkable(map, rooms: useGeometryRooms)
        let results = try SequenceGeometryAudit.evaluate(request, field: field, walkable: walkable, rooms: walkable?.rooms)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(results).write(to: URL(fileURLWithPath: output), options: .atomic)
        exit(0)
    }
    if let path = arg("--reference-out") {
        let sessions = list(arg("--test"))
        guard !blindTrack, !sessions.isEmpty else { print("--reference-out requires --test sessions"); exit(2) }
        var rows = ["session,t_ms,x_cm,y_cm"]
        for dir in sessions {
            let label = "\"" + dir.lastPathComponent.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            let points = try SessionEvaluator.acceptanceReference(dir: dir, map: map)
            guard points.count > 1 else { print("No reference path for \(dir.lastPathComponent)"); exit(2) }
            rows += points.map { "\(label),\($0.tMs),\($0.p.x),\($0.p.y)" }
        }
        try (rows.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        exit(0)
    }
    // 诊断：--test 的每个会话只跑纯计步推算（不建图、不定位），逐拍和参考轨迹一起写成 CSV（tools/bench/dr_decompose.py 拆误差）
    if let dp = arg("--dr-dump") {
        var lines = [DeadReckoningDump.csvHeader]
        for t in list(arg("--test")) {
            let rows = try DeadReckoningDump.run(dir: t, map: map, carryMotion: CommandLine.arguments.contains("--carry-motion"))
            lines += DeadReckoningDump.csvLines(session: t.lastPathComponent, rows: rows)
        }
        try (lines.joined(separator: "\n") + "\n").write(toFile: dp, atomically: true, encoding: .utf8)
        print("纯推算已写到 \(dp)")
        exit(0)
    }
    let build = list(arg("--build")), test = list(arg("--test"))
    guard !build.isEmpty, !test.isEmpty else { print("--build 和 --test 都要给"); exit(2) }
    let overlap = Set(build.map { $0.resolvingSymlinksInPath().standardizedFileURL })
        .intersection(test.map { $0.resolvingSymlinksInPath().standardizedFileURL })
    if blindTrack && !overlap.isEmpty { print("--blind-track requires disjoint build and test sessions"); exit(2) }
    if !overlap.isEmpty { print("⚠️ 有会话同时在建图和测试里：\(overlap.map(\.lastPathComponent))，结果会偏乐观") }
    // 标签位置表：建图时和 hpass-build 一样用来修正轨迹 / 质量筛选，测试时用来修正参考轨迹
    var refTags: [String: Point2]?
    if let p = arg("--tag-locations") ?? arg("--esl-locations"), let t = try? String(contentsOfFile: p, encoding: .utf8) {
        let locs = TagLocations.parse(t, map: map)
        var tp: [String: Point2] = [:]
        for e in locs { if let q = e.position { tp[e.id] = q } }
        refTags = tp
        print("参考轨迹：用标签锚定修正")
    }
    // 磁场图默认用云端出图同一份流水线（MultiSessionFusion.buildProduction）的融合核心：全局解偏移 + 标签修正，
    // 不做质量筛选、不排除和主体连不上的分量（原因见 SessionEvaluator.MapBuild.fusion）；
    // --map-build production = 和云端完全一样（磁场图只用主体分量）；sequential = 手机上按顺序逐个对齐的老办法
    let modes: [String: SessionEvaluator.MapBuild] = ["sequential": .sequential, "production": .production, "fusion": .fusion]
    let mapMode = modes[arg("--map-build") ?? "fusion"] ?? .fusion
    // --wifi：Wi-Fi 冷启动（只有 Android 能扫 Wi-Fi；见 WiFiColdStartProfile），用建图会话的 wifi.csv 建指纹
    let useWiFi = CommandLine.arguments.contains("--wifi")
    // 磁场图补空格的试验开关（默认 = 产品的设置）
    if let v = arg("--fill-radius").flatMap(Double.init) { MagneticFieldBuilder.defaultFillRadiusCm = v }
    if let v = arg("--fill").flatMap(MagneticFieldBuilder.FillMethod.init(rawValue:)) { MagneticFieldBuilder.defaultFillMethod = v }
    if let v = arg("--gp-length").flatMap(Double.init) { MagneticFieldBuilder.defaultGPLengthCm = v }
    let built = try SessionEvaluator.buildMaps(sessions: build, map: map, mode: mapMode, tagPositions: refTags ?? [:],
                                               withWiFi: useWiFi)
    var field = built.field
    let bleMap = built.ble
    // 跟踪似然的地图标定（和 hpass-build 出图时同一份，见 SessionEvaluator.trackingCalibration）。只有已知起点的跟踪用得到，
    // 冷启动不算（省时间）。--tracking-temperature T 直接给（≤ 0 = 不标定），--no-tracking-calibration = 老地图（不带标定）
    if let v = arg("--tracking-temperature").flatMap(Double.init) {
        field.trackingTemperature = v > 0 ? v : nil
    } else if CommandLine.arguments.contains("--oracle-start") && !CommandLine.arguments.contains("--no-tracking-calibration") {
        let cal = SessionEvaluator.trackingCalibration(sessions: build, map: map, mode: mapMode, tagPositions: refTags ?? [:])
        field.trackingTemperature = cal?.temperature
        let per = cal?.perDistance.map { String(format: "%.1f m：%d 窗、LLR %.2f、T %.1f", $0.distanceCm / 100, $0.windows, $0.meanLLR, $0.temperature) }
        print("跟踪似然标定：" + (cal.map { String(format: "温度 %.1f", $0.temperature)
            + ($0.temperature <= TrackingCalibration.maxTemperature ? "（计步跟踪用粒子偏移似然）" : "（超过 \(Int(TrackingCalibration.maxTemperature))，照旧）") } ?? "没标定")
              + (per.map { "；" + $0.joined(separator: "，") } ?? ""))
    }
    for r in built.reports {
        let off = r.offsetUT.map { String(format: "，偏移 |B| %+.1f Bz %+.1f Bh %+.1f µT", $0.total, $0.vertical, $0.horizontal) } ?? ""
        print("建图 \(r.name)：样本 \(r.samplesUsed)" + off + (r.warnings.isEmpty ? "" : "，⚠️ \(r.warnings.joined(separator: "；"))"))
    }
    for x in built.rejected { print("建图不用 \(x.name)：\(x.reason)") }
    if let f = field.flatness() {
        print(String(format: "磁场平坦度：1 m 起伏中位 %.1f µT，%.0f%% 的地方 < 2 µT", f.contrastMedianUT, f.flatShare * 100))
    }
    var summary = "建图：\(build.count) 个会话，"
    summary += mapMode == .production ? "合格 \(build.count - built.rejected.count) 个" : "不做质量筛选"
    summary += "，\(built.components) 个连通分量"
    if !built.offMain.isEmpty {
        summary += "，不在主体里 \(built.offMain.count) 个"
        summary += built.magExcluded.isEmpty ? "（仍在磁场图里；云端出图会排除）" : "（磁场图没用）"
    }
    summary += "，磁场 \(field.coveredCells) 格"
    if let t = field.trackingTemperature { summary += String(format: "，跟踪似然标定温度 %.1f", t) }
    print(summary)
    print("磁场图：有数据 \(field.coveredCells) 格；蓝牙指纹：\(bleMap.map { "\($0.tags.count) 个标签" } ?? "无")")
    if useWiFi {
        guard let w = built.wifi else { print("--wifi：建图会话里没有 Wi-Fi 扫描（wifi.csv）"); exit(2) }
        print("Wi-Fi 指纹：\(w.entries.count) 次扫描")
    }
    if CommandLine.arguments.contains("--old-ble") { BLEAssist.defaultTagRanges = false }
    if CommandLine.arguments.contains("--no-pregate") { BLEAssist.defaultPreGate = false }
    if CommandLine.arguments.contains("--no-covgate") { BLEAssist.defaultCoverageGate = false }
    if CommandLine.arguments.contains("--fixed-ble-ranges") { BLEAssist.defaultLearnedRanges = false }
    if let r = bleMap?.learnedRanges {
        print("蓝牙标签范围（学到的，P90）：" + r.map { "≥\(Int($0.minRssi)) dBm \(Int($0.rangeCm / 100)) m" }.joined(separator: "，"))
    }
    var ble = CommandLine.arguments.contains("--no-ble") ? nil : bleMap
    if ble != nil, let p = arg("--tag-locations") ?? arg("--esl-locations"), let t = try? String(contentsOfFile: p, encoding: .utf8) {
        ble = TagLocations.seededBLEMap(TagLocations.parse(t, map: map), learned: bleMap)
        print("蓝牙底图：标签位置表 + 学到的，\(ble!.tags.count) 个标签")
    }
    // 诊断：把建好的磁场图（magField 节点）写出来
    if let fp = arg("--field-out") {
        try JSONSerialization.data(withJSONObject: field.jsonObject()).write(to: URL(fileURLWithPath: fp))
    }
    if let fp = arg("--sequence-audit-field-out"), sequenceAuditOut != nil {
        try JSONSerialization.data(withJSONObject: SequenceGeometryAudit.fieldObject(field), options: [.sortedKeys])
            .write(to: URL(fileURLWithPath: fp), options: .atomic)
    }
    // 诊断：只导出测试会话「实测特征 vs 地图在参考位置」的残差（每 50 cm 一条），不跑定位
    if let rp = arg("--residuals") {
        var csv = "session,t_ms,path_cm,f_total,f_vertical,f_horizontal,m_total,m_vertical,m_horizontal,s_total,s_vertical,s_horizontal,ref_x,ref_y" + "\n"
        func f3(_ v: MagneticFeature?) -> String {
            v.map { String(format: "%.3f,%.3f,%.3f", $0.total, $0.vertical, $0.horizontal) } ?? ",,"
        }
        for t in test {
            for r in try SessionEvaluator.residualSamples(dir: t, field: field, map: map) {
                csv += "\(t.lastPathComponent),\(r.tMs),\(String(format: "%.1f", r.pathCm)),\(f3(r.feature)),\(f3(r.mean)),\(f3(r.sigma)),"
                    + String(format: "%.1f,%.1f", r.reference.x, r.reference.y) + "\n"
            }
        }
        try csv.write(toFile: rp, atomically: true, encoding: .utf8)
        print("残差已写到 \(rp)")
        exit(0)
    }
    // --rooms：办公室地图（有单元 / 门 / 墙）用房间约束（不经门不能换房间）并在估计里带房间，见 RoomGraph
    let useRooms = CommandLine.arguments.contains("--rooms")
    // --no-walkable：诊断，粒子滤波不用可走区域（不撞墙、没有通道走向先验），看墙对某个量（例如步长比例后验）的影响
    let walk = CommandLine.arguments.contains("--no-walkable") ? nil : SessionEvaluator.walkable(map, rooms: useRooms)
    if useRooms { print(walk?.rooms.map { "房间约束：\($0.rooms.count) 个单元、\($0.doors.count) 扇门、\($0.openSeams) 段没墙的分界" } ?? "房间约束：地图没有单元，不用") }
    var out: [EvalReport] = []
    // 粒子滤波有随机性（加上字典遍历顺序每次不同），单次结果波动很大：--runs N 跑 N 次（不同随机种子），报中位和范围
    let runs = max(Int(arg("--runs") ?? "1") ?? 1, 1)
    // 运动来源（只影响 --oracle-start 的跟踪配置档，见 MagneticConfig.tracking）：vio = 视觉里程计，pdr = 计步（默认）
    let odoArg = arg("--odometry") ?? "pdr"
    guard let odometry = OdometrySource(rawValue: odoArg) else { print("--odometry 只能是 vio 或 pdr"); exit(2) }
    if CommandLine.arguments.contains("--oracle-start") { print("跟踪配置档：\(odometry.rawValue)") }
    // 粒子滤波的运动从哪来：poses = arkit_pose.csv（默认，老行为；公开数据集是合成漂移）；
    // pdr-imu = 真实 IMU 走 FusionEngine 计步推算（配置同 App 实时定位页），arkit_pose.csv 可以只有表头
    let motionArg = arg("--motion") ?? "poses"
    guard let motion = SessionEvaluator.MotionSource(rawValue: motionArg) else { print("--motion 只能是 poses 或 pdr-imu"); exit(2) }
    // 已知起点的起步朝向：truth = 真值前 1.5 m 的方向（默认；等于假定手机-行走夹角 δ≈0，只对手持看屏成立），
    // unknown = 整圆撒开（口袋 / 包 / 摆臂，不把真值航向漏给滤波器）
    let noReference = CommandLine.arguments.contains("--no-reference")
    if noReference && (motion != .pdrIMU || CommandLine.arguments.contains("--oracle-start") || CommandLine.arguments.contains("--vio-k")) {
        print("--no-reference 只用于冷启动计步回放")
        exit(2)
    }
    let shArg = arg("--start-heading") ?? "truth"
    guard let startHeading = SessionEvaluator.StartHeading(rawValue: shArg) else { print("--start-heading 只能是 truth 或 unknown"); exit(2) }
    // 只有旧档才从建图会话估罗盘方位；--no-cold-compass 可单独禁止旧档的罗盘。
    let disableCompassFreeHeading = cli.contains("--no-compass-free-heading")
    let walkingDirectionEnabled = cli.contains("--walking-direction") && !cli.contains("--no-walking-direction")
    let oracleStart = cli.contains("--oracle-start")
    let compassFreeProfile = !disableCompassFreeHeading && (!useWiFi || oracleStart)
        && MagneticConfig.magOnlyColdStartAllowed(mapAreaM2: map.width * map.height / 10_000)
    let trackCompass = cli.contains("--track-compass")
    SessionEvaluator.oracleStartSpreadCm = arg("--start-spread").flatMap(Double.init)
    if motion == .pdrIMU, compassFreeProfile {
        print("航向：小场地无罗盘产品档（" + (walkingDirectionEnabled ? "手机航向 + 行进夹角" : "#109 手机相对航向") + "）")
    } else if !blindTrack, motion == .pdrIMU, map.crosses.isEmpty, trackCompass || !oracleStart, !cli.contains("--no-cold-compass") {
        var ests: [(deg: Double, devDeg: Double, n: Int)] = []
        for d in build {
            guard let s = try? SurveySessionLoader.load(d, mapOriginOffsetCm: map.originOffsetCm) else { continue }
            let tr = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: map.crosses).add(s).track
            if let e = MapBearingEstimator.estimateDeclination(session: s, track: tr, bias: SessionEvaluator.usableAppBias(s)) {
                ests.append(e)
                print(String(format: "  罗盘方位 %@：%.0f°（中位偏差 %.0f°，%d 段）", s.name, e.deg, e.devDeg, e.n))
            }
        }
        if let v = arg("--cold-compass-deg").flatMap(Double.init) {
            SessionEvaluator.coldCompassDeclinationDeg = v
        } else if let b = MapBearingEstimator.combine(ests, maxDevDeg: MapBearingEstimator.roomMaxDevDeg) {
            SessionEvaluator.coldCompassDeclinationDeg = b
        }
        if trackCompass { SessionEvaluator.trackCompassDeclinationDeg = SessionEvaluator.coldCompassDeclinationDeg; print("跟踪罗盘：\(SessionEvaluator.trackCompassDeclinationDeg.map { String(format: "%.0f°", $0) } ?? "地图没朝向，不用")") }
        print("冷启动罗盘：" + (SessionEvaluator.coldCompassDeclinationDeg.map { String(format: "地图 +y 方位 %.0f°（一半粒子信罗盘）", $0) } ?? "不用（整圆猜朝向）"))
    }
    if motion == .pdrIMU { print("运动来源：真实 IMU 计步推算（FusionEngine）" + (CommandLine.arguments.contains("--oracle-start") ? "，起步朝向 \(startHeading.rawValue)" : "")) }
    // --track-out：每个运动节拍一行（会话、第几次、时刻、估计、是否有把握、不确定度、参考），给 tools/lab/office_metrics.py
    let trackOut = arg("--track-out")
    // --odo-out：诊断用，每个运动节拍的纯推算 + 参考 + 滤波估计；仅真正预测的节拍附航向/触墙诊断。
    let odoOut = arg("--odo-out")
    // --diag-out：诊断用，每个运动节拍一行估计 + 参考 + 置信度 + 粒子散布 / 航向散布 / 步长比例（每拍多扫一遍粒子，只给诊断）
    let diagOut = arg("--diag-out")
    if diagOut != nil { SessionEvaluator.trackDiagnostics = true }
    var diagLines = ["session,run,t_ms,est_x,est_y,converged,unc_cm,ref_x,ref_y,confidence,spread_cm,heading_spread_deg,scale_median,scale_sigma,odo_x,odo_y,heading_hist,spread_est_cm,mean_x,mean_y"]
    var odoLines = ["session,run,t_ms,odo_x,odo_y,ref_x,ref_y,est_x,est_y,converged,unc_cm,scale_med,scale_sigma,step_k,jump_reason,heading_spread_deg,wall_hits,wall_trials,coasting,wall_motion,display_recovery"]
    let retrievalColumns = sequenceRetrievalDiagnostics
        ? ",sequence_endpoint_count,sequence_retrieval_status,sequence_retrieval_method,sequence_search_index,sequence_search_poses,sequence_search_elapsed_ms" : ""
    var cadenceLines = ["session,run,t_ms,published,reference_available,estimate_present"
                        + ",room_top_mass,room_second_mass,shared_door_near,shared_open_seam"]
    var trackLines = ["session,run,t_ms,est_x,est_y,converged,unc_cm,ref_x,ref_y,room_id,room_mass,carry_mode,frozen,published,forced_reset,sequence_candidates,sequence_handoff"
                      + retrievalColumns]
    struct SequenceAuditEntry: Encodable {
        let session: String
        let observationMs: Int64?
        let magneticSampleMs: Int64?
        let audit: SequenceRetrievalAudit?
    }
    var sequenceAuditEntries: [SequenceAuditEntry] = []
    let carryMotion = CommandLine.arguments.contains("--carry-motion")
    let stationaryFreeze = CommandLine.arguments.contains("--stationary-freeze")
    if motion == .pdrIMU && (carryMotion || stationaryFreeze) {
        print("运动模型：" + [carryMotion ? "携带无关（按携带模式重撒 + K 在线标定）" : nil, stationaryFreeze ? "静止冻结" : nil].compactMap { $0 }.joined(separator: "，"))
    }
    // --carry-k：测试会话按开始时间（imu.csv 第一个时刻）排序，每次回放各自带着学到的 K 往下传
    let carryK = CommandLine.arguments.contains("--carry-k")
    let vioK = CommandLine.arguments.contains("--vio-k")
    let fixedStepScale = arg("--step-scale").flatMap(Double.init) ?? 1
    struct KState: Codable { var sessions = 0; var runs: [String: [String: Double]] = [:] }
    var kState = KState()
    let kStatePath = arg("--k-state")
    if let p = kStatePath, let d = FileManager.default.contents(atPath: p), let st = try? JSONDecoder().decode(KState.self, from: d) {
        kState = st
    }
    func firstImuMs(_ u: URL) -> Int64 {
        guard let txt = try? String(contentsOf: u.appendingPathComponent("imu.csv"), encoding: .utf8) else { return 0 }
        let lines = txt.split(separator: "\n", maxSplits: 2)
        return lines.count > 1 ? Int64(lines[1].split(separator: ",").first ?? "") ?? 0 : 0
    }
    let orderedTest = carryK ? test.sorted { (firstImuMs($0), $0.lastPathComponent) < (firstImuMs($1), $1.lastPathComponent) } : test
    if carryK { print("跨会话带 K：\(orderedTest.count) 个测试会话按时间顺序回放（之前已回放 \(kState.sessions) 个）") }
    for (ti, t) in orderedTest.enumerated() {
        var rs: [EvalReport] = []
        for k in 0..<runs {
            let kIn: [CarryMode: Double] = carryK
                ? Dictionary(uniqueKeysWithValues: (kState.runs[String(k + 1)] ?? [:]).compactMap { kv in CarryMode(rawValue: kv.key).map { ($0, kv.value) } })
                : [:]
            var auditEntry = SequenceAuditEntry(session: t.lastPathComponent, observationMs: nil, magneticSampleMs: nil, audit: nil)
            var r = try SessionEvaluator.evaluate(dir: t, map: map, field: field, ble: ble, walkable: walk,
                                                  crossCheck: !CommandLine.arguments.contains("--no-crosscheck"), configure: { cfg in
                if let correlatedLikelihood { cfg.correlatedLikelihood = correlatedLikelihood }
                else if cli.contains("--no-correlated-likelihood") { cfg.correlatedLikelihood = nil }
                if CommandLine.arguments.contains("--offset") { cfg.offsetInvariant = true }
                if CommandLine.arguments.contains("--hybrid") { cfg.hybridOffset = true }
                if CommandLine.arguments.contains("--absolute") { cfg.offsetInvariant = false }
                if CommandLine.arguments.contains("--no-hybrid") { cfg.hybridOffset = false }
                if let w = arg("--abs").flatMap(Double.init) { cfg.absoluteWeight = w }
                if let w = arg("--win").flatMap(Double.init) { cfg.offsetWindowUpdates = w }
                if let w = arg("--missing").flatMap(Double.init) { cfg.missingDataPenalty = w }
                if CommandLine.arguments.contains("--adaptive") { cfg.adaptiveMagWeight = true }
                if CommandLine.arguments.contains("--wall-slide") { cfg.wallSlide = true }
                if useRooms { cfg.roomConstraints = true; cfg.reportRoom = true }
                if disableCompassFreeHeading { cfg.compassFreeHeading = false }
                // 似然标定的试验开关（默认不给 = 用配置档里的值）
                if let v = arg("--obs-sigma-floor").flatMap(Double.init) { cfg.observationSigmaFloorUT = v }
                if let v = arg("--mag-corr-cm").flatMap(Double.init) { cfg.magneticCorrelationCm = v }
                if let v = arg("--converged-mag-weight").flatMap(Double.init) { cfg.convergedMagWeight = v }
                // 每个粒子自己估偏移（MagneticConfig.particleOffsetFilter）的试验开关
                // （只改跟踪配置档：冷启动的配置档不动）
                if cfg.trackingOdometry != nil, let v = arg("--particle-offset").flatMap(Int.init) { cfg.particleOffsetFilter = v != 0 }
                if let v = arg("--po-q").flatMap(Double.init) { cfg.particleOffsetWalkVarUT2 = v }
                if let v = arg("--po-r").flatMap(Double.init) { cfg.particleOffsetWhiteVarUT2 = v }
                if let v = arg("--po-temp").flatMap(Double.init) { cfg.particleOffsetTemperature = v }
                if let v = arg("--offset-warmup").flatMap(Int.init) { cfg.offsetWarmupUpdates = v }
                if let v = arg("--offset-window").flatMap(Int.init) { cfg.offsetMedianWindow = v }
                if let v = arg("--lost-updates").flatMap(Int.init) { cfg.lostUpdates = v }
                if let v = arg("--lost-confidence").flatMap(Double.init) { cfg.lostConfidence = v }
                if let v = arg("--lost-confidence-prior").flatMap(Double.init) { cfg.lostConfidenceWithExternalPrior = v }
                if let v = arg("--confidence-scale").flatMap(Double.init) { cfg.confidenceScaleCm = v }
                if let v = arg("--cluster-radius").flatMap(Double.init) { cfg.clusterRadiusCm = v }
                // 运动模型的试验开关（默认不给 = 用配置档里的值）
                if let v = arg("--init-scale-sigma").flatMap(Double.init) { cfg.initialScaleSigma = v }
                if let v = arg("--scale-walk").flatMap(Double.init) { cfg.scaleWalkPerM = v }
                if let v = arg("--heading-walk").flatMap(Double.init) { cfg.headingBiasWalkDegPerM = v }
                if let v = arg("--init-heading-sigma").flatMap(Double.init) { cfg.initialHeadingBiasSigmaDeg = v }
                if let v = arg("--pos-noise").flatMap(Double.init) { cfg.positionNoiseFraction = v }
                if let v = arg("--conv-pos-noise").flatMap(Double.init) { cfg.convergedPositionNoiseFraction = v }
                if let v = arg("--particles").flatMap(Int.init) { cfg.particleCount = v }
                if let v = arg("--jump-confirm").flatMap(Int.init) { cfg.jumpConfirmUpdates = v }
                if let v = arg("--keep-near").flatMap(Int.init) { cfg.keepClusterRequiresNear = v != 0 }
                if let v = arg("--blocked-penalty").flatMap(Double.init) { cfg.blockedPenalty = v }
                if CommandLine.arguments.contains("--hard-ble-tracking") { cfg.bleSoftTracking = false }
                if CommandLine.arguments.contains("--ble-soft-no-recover") { cfg.bleSoftLocalRecovery = false }
                if let w = arg("--ble-soft-weight").flatMap(Double.init) { cfg.bleSoftPriorWeight = w }
                if let w = arg("--ble-soft-sigma").flatMap(Double.init) { cfg.bleSoftPriorSigmaCm = w }
                if let w = arg("--ble-soft-range-weight").flatMap(Double.init) { cfg.bleSoftRangeWeight = w }
                // 冷启动收敛门的单项覆盖（实验用；--cold-gate 打开推荐值，这几项再改其中一项）
                if let v = arg("--cold-min-path").flatMap(Double.init) { cfg.coldMinPathCm = v }
                if let v = arg("--cold-mode-ratio").flatMap(Double.init) { cfg.coldModeRatio = v }
                if let v = arg("--cold-streak").flatMap(Int.init) { cfg.coldMinStreak = v }
                if let v = arg("--cold-ess").flatMap(Double.init) { cfg.coldMinEffectiveRatio = v }
                if let v = arg("--cold-temp").flatMap(Double.init) { cfg.coldSearchTemperature = v }
                // 只靠地磁的冷启动不报位置（产品决定，见 MagneticConfig.magOnlyColdStartReports）
                if CommandLine.arguments.contains("--no-mag-only-cold-fix") { cfg.magOnlyColdStartReports = false }
                if let v = arg("--uniform-inject").flatMap(Int.init) { cfg.uniformHeadingForInjection = v != 0 }
                // 冷启动搜索的试验开关（默认按地图面积取，见 SmallMapColdStart）：粒子数、挑战者开关 / 门限 / 粒子数
                if let v = arg("--cold-particles").flatMap(Int.init) { cfg.coldStartParticleCount = v }
                cfg.coldSequenceValidation = coldSequence == "1"
                cfg.coldSequenceVeto = coldSequence == "2"
                cfg.coldSequenceHandoff = coldSequence == "3" || coldSequence == "5"
                cfg.coldSequenceGlobalResetControl = coldSequence == "4"
                cfg.coldSequenceLargeMapRetrieval = coldSequence == "5"
                if let v = arg("--challenger").flatMap(Int.init) { cfg.coldChallenger = v != 0 }
                if let v = arg("--challenger-bf").flatMap(Double.init) { cfg.coldChallengerLogBayesFactor = v }
                if let v = arg("--challenger-particles").flatMap(Int.init) { cfg.coldChallengerParticleCount = v }
            }, seed: UInt64(k + 1), refTagPositions: refTags,
                                                  oracleStart: oracleStart,
                                                  odometry: odometry,
                                                  // 冷启动收敛门：只在冷启动、还没用过蓝牙先验时起作用；--oracle-start 的跟踪从不用
                                                  coldStartGate: CommandLine.arguments.contains("--cold-gate"),
                                                  wifi: useWiFi ? built.wifi : nil, motion: motion, startHeading: startHeading,
                                                  carryMotion: carryMotion, stationaryFreeze: stationaryFreeze,
                                                  walkingDirectionEnabled: walkingDirectionEnabled,
                                                  stepLengthScale: fixedStepScale, learnedStepScales: kIn,
                                                  scaleDiagnostics: odoOut != nil,
                                                  motionDiagnostics: odoOut != nil,
                                                  posteriorStepScale: CommandLine.arguments.contains("--posterior-k"),
                                                  noReference: noReference,
                                                  blindTrack: blindTrack, resetAtMs: resetAtMs,
                                                  recoveryWarmStart: recoveryWarmStart,
                                                  sequenceRetrievalDiagnostics: sequenceRetrievalDiagnostics,
                                                  sequenceAuditMinimumDistanceCm: sequenceAuditMinimumDistance ?? 0,
                                                  onSequenceAudit: sequenceAuditOut == nil ? nil : { tMs, magneticSampleMs, audit in
                auditEntry = SequenceAuditEntry(session: t.lastPathComponent, observationMs: tMs,
                                                magneticSampleMs: magneticSampleMs, audit: audit)
            },
                                                  onCadence: cadenceOut == nil ? nil : { p in
                let name = "\"" + t.lastPathComponent.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                let posterior = [p.roomTopMass, p.roomSecondMass].map { m in
                    m.flatMap { $0.isFinite && (0...1).contains($0) ? String($0) : nil } ?? ""
                }
                let flags = [p.sharedDoorNear, p.sharedOpenSeam].map { $0.map { $0 ? "1" : "0" } ?? "" }
                let metadata = (posterior + flags).joined(separator: ",")
                cadenceLines.append("\(name),\(k + 1),\(p.tMs),\(p.published ? 1 : 0),"
                                    + "\(p.referenceAvailable ? 1 : 0),\(p.estimatePresent ? 1 : 0),\(metadata)")
            },
                                                  onTrack: trackOut == nil && odoOut == nil && diagOut == nil ? nil : { p in
                func f1(_ v: Double?) -> String { v.flatMap { $0.isFinite ? String(format: "%.1f", $0) : nil } ?? "" }
                func f3(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "" }
                let reference: Point2? = p.hasReference ? p.reference : nil
                if diagOut != nil {
                    diagLines.append("\(t.lastPathComponent),\(k + 1),\(p.tMs),\(f1(p.estimate?.x)),\(f1(p.estimate?.y)),\(p.converged ? 1 : 0),"
                                     + "\(f1(p.uncertaintyCm.flatMap { $0.isFinite ? $0 : nil })),\(f1(reference?.x)),\(f1(reference?.y)),"
                                     + "\(f3(p.confidence)),\(f1(p.spreadCm.flatMap { $0.isFinite ? $0 : nil })),\(f1(p.headingSpreadDeg)),"
                                     + "\(f3(p.scaleMedian)),\(f3(p.scaleSigma)),\(f1(p.odometry?.x)),\(f1(p.odometry?.y)),"
                                     + (p.headingHistogram ?? []).map { String(format: "%.2f", $0) }.joined(separator: ";")
                                     + ",\(f1(p.spreadAroundEstimateCm)),\(f1(p.particleMean?.x)),\(f1(p.particleMean?.y))")
                }
                if odoOut != nil, let o = p.odometry {
                    let scaleFields = [p.scaleMedian, p.scaleSigma, p.stepK]
                        .map { $0.map { String(format: "%.4f", $0) } ?? "" }.joined(separator: ",")
                    let jumpReason = p.positionChange?.rawValue ?? ""
                    let motionFields = [p.wallTrials == nil ? "" : f1(p.headingSpreadDeg),
                                        p.wallHits.map { String($0) } ?? "", p.wallTrials.map { String($0) } ?? ""]
                        .joined(separator: ",")
                    odoLines.append("\(t.lastPathComponent),\(k + 1),\(p.tMs),\(f1(o.x)),\(f1(o.y)),\(f1(reference?.x)),\(f1(reference?.y)),"
                                    + "\(f1(p.estimate?.x)),\(f1(p.estimate?.y)),\(p.converged ? 1 : 0),\(f1(p.uncertaintyCm.flatMap { $0.isFinite ? $0 : nil })),"
                                    + "\(scaleFields),\(jumpReason),\(motionFields),\(p.inertialCoasting ? 1 : 0),\(p.wallMotionClass ?? ""),\(p.displayRecoveryStatus ?? "")")
                }
                func coordinate(_ v: Double?) -> String {
                    if blindTrack { return v.flatMap { $0.isFinite ? String($0) : nil } ?? "" }
                    return f1(v)
                }
                let retrieval: String
                if sequenceRetrievalDiagnostics {
                    let index = p.sequenceSearchIndex.map { "\($0)" } ?? ""
                    let elapsed = p.sequenceSearchElapsedMs.map { String(format: "%.3f", $0) } ?? ""
                    retrieval = ",\(p.sequenceEndpointCount),\(p.sequenceRetrievalStatus),\(p.sequenceRetrievalMethod),"
                        + "\(index),\(p.sequenceSearchPoses),\(elapsed)"
                } else {
                    retrieval = ""
                }
                trackLines.append("\(t.lastPathComponent),\(k + 1),\(p.tMs),\(coordinate(p.estimate?.x)),\(coordinate(p.estimate?.y)),"
                                  + "\(p.converged ? 1 : 0),\(f1(p.uncertaintyCm.flatMap { $0.isFinite ? $0 : nil })),\(f1(reference?.x)),\(f1(reference?.y)),"
                                  + "\(p.roomId ?? ""),\(p.roomId == nil ? "" : String(format: "%.3f", p.roomMass)),\(p.carryMode.rawValue),\(p.frozen ? 1 : 0),"
                                  + "\(p.published ? 1 : 0),\(p.forcedReset ? 1 : 0),"
                                  + p.sequenceCandidates.map { "\($0.x):\($0.y)" }.joined(separator: "|")
                                  + ",\(p.sequenceHandoff ? 1 : 0)" + retrieval)
            })
            if sequenceAuditOut != nil { sequenceAuditEntries.append(auditEntry) }
            if carryK {
                r.sequenceIndex = kState.sessions + ti
                var kOut = r.learnedStepScales ?? [:]
                if vioK {
                    let start = Dictionary(uniqueKeysWithValues: kOut.compactMap { kv in CarryMode(rawValue: kv.key).map { ($0, kv.value) } })
                    let v = try SessionEvaluator.learnStepScalesFromVIO(dir: t, initial: start)
                    kOut = Dictionary(uniqueKeysWithValues: v.scales.map { ($0.key.rawValue, $0.value) })
                    print("  [K] \(t.lastPathComponent) 视觉里程计标定 \(v.updates) 次，比值 "
                          + v.ratios.map { String(format: "%.3f", $0) }.joined(separator: " "))
                }
                kState.runs[String(k + 1)] = kOut
                func fmt(_ d: [String: Double]) -> String {
                    d.keys.sorted().map { key in key + " " + String(format: "%.3f", d[key]!) }.joined(separator: " ")
                }
                let kInS = Dictionary(uniqueKeysWithValues: kIn.map { ($0.key.rawValue, $0.value) })
                print("  [K] \(t.lastPathComponent) 第 \(k + 1) 次：开始 \(fmt(kInS)) → 结束 \(fmt(kOut))（吸收 \(r.stepScaleAbsorbed ?? 0) 次）")
            }
            if runs == 1 { print(r.line) }
            if let d = r.walkingDirectionDiagnostics { print("\(r.session) run=\(k + 1) \(d.line)") }
            rs.append(r)
        }
        if runs > 1 {
            func summary(_ xs: [Double?], unit: String = " cm") -> String {
                let v = xs.compactMap { $0 }.sorted()
                guard !v.isEmpty else { return "—" }
                return String(format: "%.0f%@（%.0f～%.0f）", v[v.count / 2], unit, v.first!, v.last!)
            }
            print("\(t.lastPathComponent)  \(runs) 次：中位 \(summary(rs.map(\.medianCm)))  P90 \(summary(rs.map(\.p90Cm)))"
                  + "  首次定位 \(summary(rs.map(\.firstFixM), unit: " m"))  跳 \(summary(rs.map { Double($0.jumps) }, unit: ""))")
            print("    └ 只看建图覆盖到的地方：中位 \(summary(rs.map(\.inMapMedianCm)))  P90 \(summary(rs.map(\.inMapP90Cm)))"
                  + "  ≤1m \(summary(rs.map { $0.inMapWithin1m.map { $0 * 100 } }, unit: "%"))")
        }
        out.append(contentsOf: rs)
    }
    // 汇总（所有会话、所有次数的点混在一起）：基准用
    do {
        let errs = out.flatMap(\.errorsCm).sorted()
        let ff = out.compactMap(\.firstFixM).sorted()
        let refN = out.reduce(0) { $0 + $1.refPoints }
        if !errs.isEmpty {
            func q(_ a: [Double], _ p: Double) -> Double { a[min(Int(Double(a.count - 1) * p + 0.5), a.count - 1)] }
            print(String(format: "【汇总】%d 次回放：中位 %.0f cm  P90 %.0f cm  >5m %.0f%%  ≤2m %.0f%%  定位覆盖 %.0f%%  首次定位中位 %@（%d/%d 次定到）",
                         out.count, q(errs, 0.5), q(errs, 0.9),
                         100 * Double(errs.filter { $0 > 500 }.count) / Double(errs.count),
                         100 * Double(errs.filter { $0 <= 200 }.count) / Double(errs.count),
                         refN > 0 ? 100 * Double(errs.count) / Double(refN) : 0,
                         ff.isEmpty ? "—" : String(format: "%.1f m", q(ff, 0.5)), ff.count, out.count))
            // 不确定度标定（报的 1σ 是均方根半径：二维高斯时 误差 / 1σ 的中位 0.83、63% 落在 1σ 内、98% 在 2σ 内）和跳点
            let ratios = zip(out.flatMap(\.errorsCm), out.flatMap(\.uncertaintiesCm)).compactMap { $1 > 0 ? $0 / $1 : nil }.sorted()
            let estP = out.reduce(0) { $0 + $1.estPathCm }, refP = out.reduce(0) { $0 + $1.refPathFixCm }
            if !ratios.isEmpty {
                print(String(format: "【稳健】误差/不确定度 中位 %.2f  1σ 内 %.0f%%  2σ 内 %.0f%%  轨迹长度比 %.2f  跳 >3 m %.2f 次/100 m",
                             q(ratios, 0.5), 100 * Double(ratios.filter { $0 <= 1 }.count) / Double(ratios.count),
                             100 * Double(ratios.filter { $0 <= 2 }.count) / Double(ratios.count),
                             refP > 0 ? estP / refP : 0, refP > 0 ? Double(out.reduce(0) { $0 + $1.bigJumps }) / (refP / 10_000) : 0))
            }
        } else { print("【汇总】没有任何定位结果") }
    }
    let all = out.compactMap(\.medianCm)
    if all.count > 1 { print(String(format: "测试会话中位误差的中位：%.0f cm", all.sorted()[all.count / 2])) }
    if carryK, let p = kStatePath {
        kState.sessions += orderedTest.count
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(kState).write(to: URL(fileURLWithPath: p))
    }
    if let p = odoOut {
        try (odoLines.joined(separator: "\n") + "\n").write(toFile: p, atomically: true, encoding: .utf8)
        print("纯推算轨迹已写到 \(p)（\(odoLines.count - 1) 行）")
    }
    if let p = diagOut {
        try (diagLines.joined(separator: "\n") + "\n").write(toFile: p, atomically: true, encoding: .utf8)
        print("诊断轨迹已写到 \(p)（\(diagLines.count - 1) 行）")
    }
    if let p = trackOut {
        try (trackLines.joined(separator: "\n") + "\n").write(toFile: p, atomically: true, encoding: .utf8)
        print("逐点轨迹已写到 \(p)（\(trackLines.count - 1) 行）")
    }
    if let p = cadenceOut {
        // Analysis-only: refuse overwrites (including symlinks) and give the
        // timestamped diagnostics owner-only permissions at file creation.
        let fd = open(p, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data((cadenceLines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
    }
    if let p = sequenceAuditOut {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(sequenceAuditEntries).write(to: URL(fileURLWithPath: p), options: .atomic)
    }
    if let j = arg("--json") {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(out).write(to: URL(fileURLWithPath: j))
    }
} catch {
    print("出错：\(error)")
    exit(1)
}
