import Foundation

/// 一次测试会话的定位精度。参考轨迹 = 这个会话自己的采集轨迹（ARKit + 贴通道），定位 = 冷启动地磁（+ 蓝牙），
/// 磁场图和蓝牙指纹只用「建图会话」生成，测试会话不参与（不是自己考自己）。
public struct EvalReport: Codable {
    public var session: String
    public var medianCm: Double?
    public var p90Cm: Double?
    public var within1m: Double?
    public var jumps: Int
    public var firstFixM: Double?
    public var pathM: Double
    public var points: Int
    public var usedBLE: Bool
    /// 有把握时误差超过 5 m 的比例（「定错了还很自信」，最伤人的情况）
    public var wrongFixShare: Double?
    /// 蓝牙交叉检验判错、重新找的次数
    public var crossCheckResets: Int = 0
    /// 只算参考位置在磁场图覆盖范围内（离有数据的格子 1.5 m 内）的点：去掉「走到建图没走过的地方」的影响
    public var inMapMedianCm: Double?
    public var inMapP90Cm: Double?
    public var inMapWithin1m: Double?
    /// 参考轨迹有多少比例在磁场图覆盖范围内
    public var inMapShare: Double?
    /// 每个已定位点的误差（cm），汇总多个会话时用
    public var errorsCm: [Double] = []
    /// `.pdrIMU` + 携带运动模型：回放结束时惯导引擎学到的分模式步长比例（App 存到本机、下次恢复的那份，见 StepScaleStore）
    /// 和这次在线标定吸收了几次。hpass-eval --carry-k 按时间顺序把前一次的传给下一次
    public var learnedStepScales: [String: Double]?
    public var stepScaleAbsorbed: Int?
    /// --carry-k：这次是同一个场地按时间顺序回放的第几个会话（0 = 第一次，还没有学到的 K）
    public var sequenceIndex: Int?
    /// 参考轨迹上的点数（含没定到位的），算「定位覆盖率」
    public var refPoints: Int = 0
    /// 和 errorsCm 一一对应：报的 1σ 不确定度（cm；−1 = 没报），量不确定度标定
    public var uncertaintiesCm: [Double] = []
    /// 相邻两个有把握的打分点之间估计 / 参考走过的路（cm）和估计跳 > 3 m 的次数（见 `LocalizationEvaluator`），量跳点 / 来回抖
    public var estPathCm: Double = 0
    public var refPathFixCm: Double = 0
    public var bigJumps: Int = 0
    /// IMU 回放的全程汇总；不含事件时间或原始样本。未使用 IMU 的报告不带此字段。
    public var walkingDirectionDiagnostics: WalkingDirectionDiagnostics?

    public var line: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "—" }
        return "\(session)\t中位 \(f(medianCm)) cm\tP90 \(f(p90Cm)) cm\t≤1m \(within1m.map { "\(Int($0 * 100))%" } ?? "—")"
            + "\t跳 \(jumps)\t首次定位 \(firstFixM.map { String(format: "%.1f m", $0) } ?? "没定到")\t走了 \(Int(pathM)) m"
            + "\t错定 \(wrongFixShare.map { "\(Int($0 * 100))%" } ?? "—")"
            + (usedBLE ? "\t+蓝牙（交叉检验重找 \(crossCheckResets) 次）" : "")
            + "\n    └ 只看建图覆盖到的地方（占 \(inMapShare.map { "\(Int($0 * 100))%" } ?? "—")）：中位 \(f(inMapMedianCm)) cm\tP90 \(f(inMapP90Cm)) cm\t≤1m \(inMapWithin1m.map { "\(Int($0 * 100))%" } ?? "—")"
    }
}

private func pct(_ a: [Double], _ q: Double) -> Double? {
    guard !a.isEmpty else { return nil }
    let s = a.sorted()
    return s[min(Int(Double(s.count - 1) * q + 0.5), s.count - 1)]
}

public enum SessionEvaluator {
    /// 会话录制时 App 标定的偏置，扣掉之后 |B| 在地磁正常范围才用（和建图 `SurveyMapBuilder.features` 同一条规则）；
    /// 回放时用它扣原始磁力计 = App 有偏置存档时的实时定位
    public static func usableAppBias(_ s: SurveySession) -> (Double, Double, Double)? {
        guard let b = s.appBias, !s.raw.isEmpty,
              HardIronCheck.medianField(raw: s.raw.map { $0.v }, bias: [b.0, b.1, b.2]).map(HardIronCheck.plausibleUT.contains) == true
        else { return nil }
        return b
    }

    /// 建图方式
    public enum MapBuild {
        /// 和云端出图（hpass-build）完全一样：MultiSessionFusion.buildProduction —— 三遍融合（全局解偏移，和会话顺序无关）、
        /// 有标签位置表 / 货架标签时的轨迹锚定修正、质量筛选（不合格的段 / 会话不用）、磁场图只用主体连通分量
        case production
        /// 同一条流水线（同一份代码）的融合核心：全局解偏移 + 有标签时的轨迹锚定修正，**不做**质量筛选、
        /// **不排除**和主体连不上的分量（各分量各自对齐，分量之间不对齐）。评估默认用这个。
        /// 原因（公开数据集实测，夜间 Lab）：建图轨迹不是按「分片之间要有重叠」采的，101 条分成 23～33 个连通分量，
        /// 只用主体会从图里去掉约 36% 的格子；质量筛选拿「别的会话」比磁场，而别的会话分在互相没对齐的分量里，
        /// 101 条里 36 条整条被判不合格。两者量到的都是采集方式，而不是定位。
        /// 云端会排除哪些会话见 BuiltMaps.offMain（hpass-eval 打印）；要量云端地图包本身用 .production
        case fusion
        /// 手机上「生成磁场图」那套：会话按顺序一个个加，每个只和已经加进去的数据对齐偏移（结果和顺序有关）
        case sequential
    }

    public struct BuiltMaps {
        public var field: MagneticFieldMap
        public var ble: BLEFingerprintMap?
        /// Wi-Fi 指纹（只有 buildMaps 传 withWiFi 才建；会话里没有 wifi.csv 时为 nil）
        public var wifi: WiFiFingerprintMap?
        /// 进了磁场图的会话的建图说明（production：只有主体分量里合格的会话）
        public var reports: [SurveySessionReport]
        /// 合格会话分成几个连通分量（sequential 恒为 1）
        public var components: Int = 1
        /// 质量筛选没通过、不用的会话（名字 + 原因；只有 production 做质量筛选）
        public var rejected: [(name: String, reason: String)] = []
        /// 质量合格但和主体连不上、磁场图没用的会话（只有 .production 会排除）
        public var magExcluded: [String] = []
        /// 质量合格但不在主体分量里的会话（云端出图会排除的）
        public var offMain: [String] = []
    }

    public enum BuildError: Error { case noUsableSession }

    /// 用建图会话生成磁场图 + 蓝牙指纹。默认和云端出图同一份流水线（见 MapBuild.production / .fusion 的区别），蓝牙指纹用合格会话
    /// （含和主体连不上的）对齐后的轨迹和筛过的读数，和 hpass-build 一样。
    /// - tagPositions: 标签位置表（hpass-build --tag-locations 同一份）；空 = 没有表
    /// - withWiFi: 同时用各会话的 wifi.csv 建 Wi-Fi 指纹（位置取和蓝牙指纹同一条对齐好的轨迹）
    public static func buildMaps(sessions: [URL], map: StoreMap, mode: MapBuild = .fusion,
                                 tagPositions: [String: Point2] = [:], withWiFi: Bool = false) throws -> BuiltMaps {
        let bb = BLEFingerprintBuilder(widthCm: map.width, heightCm: map.height)
        let wb = WiFiFingerprintBuilder()
        func wifiMap() -> WiFiFingerprintMap? { withWiFi && wb.count > 0 ? wb.build() : nil }
        switch mode {
        case .sequential:
            let b = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: map.crosses)
            var reps: [SurveySessionReport] = []
            for u in sessions {
                let s = try SurveySessionLoader.load(u, mapOriginOffsetCm: map.originOffsetCm)
                let r = b.add(s)
                _ = bb.add(samples: SurveySessionLoader.loadBLE(u), track: r.track)
                if withWiFi { wb.add(scans: WiFiScan.group(SurveySessionLoader.loadWiFi(u)), track: r.track) }
                reps.append(r)
            }
            let ble = bb.build()
            return BuiltMaps(field: b.build(), ble: ble.tags.count >= 20 ? ble : nil, wifi: wifiMap(), reports: reps)
        case .production, .fusion:
            var loaded: [SurveySession] = [], bles: [[BLESample]] = [], signs: [[SignSample]] = []
            for u in sessions {
                loaded.append(try SurveySessionLoader.load(u, mapOriginOffsetCm: map.originOffsetCm))
                bles.append(SurveySessionLoader.loadBLE(u))
                signs.append(SignSample.load(u))
            }
            guard let pb = MultiSessionFusion(map: map).buildProduction(loaded, ble: bles, signs: signs, tagPositions: tagPositions,
                                                                     options: mode == .production ? MultiSessionFusion.ProductionOptions.cloud
                                                                         : MultiSessionFusion.ProductionOptions(qualityGate: false, mainComponentOnly: false)) else {
                throw BuildError.noUsableSession
            }
            for (k, track) in pb.all.tracks.enumerated() where k < pb.keptBLE.count { _ = bb.add(samples: pb.keptBLE[k], track: track) }
            if withWiFi {
                for (k, track) in pb.all.tracks.enumerated() where k < pb.keptIndices.count {
                    wb.add(scans: WiFiScan.group(SurveySessionLoader.loadWiFi(sessions[pb.keptIndices[k]])), track: track)
                }
            }
            let ble = bb.build()
            return BuiltMaps(field: pb.magnetic.field, ble: ble.tags.count >= 20 ? ble : nil, wifi: wifiMap(), reports: pb.magnetic.reports,
                             components: pb.components,
                             rejected: pb.quality.filter { !$0.kept }.map { ($0.name, $0.reason ?? "") },
                             magExcluded: pb.magExcluded, offMain: pb.offMain)
        }
    }

    /// 跟踪似然的地图标定（`TrackingCalibration`）：建图会话按下标奇偶分两折，一折建图、另一折沿自己的参考轨迹
    /// （有 truth.csv 用它，没有用自己的锚点对齐）每 50 cm 取一次读数和图比，两折合起来标定。hpass-build 出图时同一份。
    /// 会话不到 2 个、标不出来（窗口太少 / 图上没有米级信息）时 nil。
    /// 计算量：多建两次图 + 每个建图会话回放一遍特征流水线（不跑定位），离线做，手机上不算。
    public static func trackingCalibration(sessions: [URL], map: StoreMap, mode: MapBuild = .fusion,
                                           tagPositions: [String: Point2] = [:]) -> TrackingCalibration.Result? {
        guard sessions.count >= 2 else { return nil }
        let every = MagneticConfig().updateDistanceCm
        var folds: [TrackingCalibration.Fold] = []
        for k in 0..<2 {
            let held = sessions.indices.filter { $0 % 2 == k }.map { sessions[$0] }
            let rest = sessions.indices.filter { $0 % 2 != k }.map { sessions[$0] }
            guard let f = try? buildMaps(sessions: rest, map: map, mode: mode, tagPositions: tagPositions).field else { continue }
            let seqs = held.compactMap { u in
                (try? residualSamples(dir: u, field: f, map: map, everyCm: every))?
                    .map { TrackingCalibration.Sample(feature: $0.feature, reference: $0.reference) }
            }
            folds.append(.init(field: f, sequences: seqs))
        }
        return TrackingCalibration.calibrate(folds: folds)
    }

    /// - Parameter rooms: 地图有单元（房间 / 走廊）时用房间约束版（墙挡住、门打通、带房间编号，见 `RoomGraph`）
    public static func walkable(_ map: StoreMap, rooms: Bool = false) -> WalkableMap? {
        if rooms, map.crosses.isEmpty, let w = WalkableMap(roomsOf: map) { return w }
        if !map.crosses.isEmpty { return WalkableMap(crosses: map.crosses, widthCm: map.width, heightCm: map.height) }
        if !map.floor.isEmpty {
            return WalkableMap(floor: map.floor, obstacles: map.physicalShelves, widthCm: map.width, heightCm: map.height)
        }
        return nil
    }

    /// 读 truth.csv（t_ms,x_cm,y_cm）。没有返回 nil
    static func loadTruth(_ dir: URL) -> [(tMs: Int64, p: Point2)]? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("truth.csv"), encoding: .utf8) else { return nil }
        let out = text.split(separator: "\n").dropFirst().compactMap { l -> (tMs: Int64, p: Point2)? in
            let r = l.split(separator: ",")
            guard r.count >= 3, let t = Int64(r[0]), let x = Double(r[1]), let y = Double(r[2]) else { return nil }
            return (t, Point2(x, y))
        }
        return out.count > 1 ? out.sorted { $0.tMs < $1.tMs } : nil
    }

    /// 回放一个测试会话：按时间顺序送 IMU、原始磁力计、蓝牙、ARKit 位姿，和参考轨迹比
    /// 已知起点（`oracleStart`）跟踪用的配置：产品的跟踪配置档 + 命令行覆盖。冷启动收敛门只属于冷启动，
    /// 这里总是关掉（就算命令行的覆盖打开了它）。
    /// - headingKnown: 起点朝向已知（跟踪档的航向偏差按 10° 级先验撒）；false = 整圆（口袋 / 包里起步，手机-行走夹角未知）
    public static func oracleTrackingConfig(odometry: OdometrySource, headingKnown: Bool = true, mapAreaM2: Double? = nil,
                                            configure: ((inout MagneticConfig) -> Void)? = nil) -> MagneticConfig {
        var cfg = MagneticConfig.tracking(odometry: odometry, headingKnown: headingKnown, mapAreaM2: mapAreaM2)
        configure?(&cfg)
        cfg.clearColdStartGate()
        return cfg
    }

    /// 粒子滤波的运动从哪来
    public enum MotionSource: String {
        /// 会话里的 arkit_pose.csv（ARKit 位姿，或公开数据集的合成漂移位姿）。默认，老行为
        case poses
        /// 真实 IMU（imu.csv）走 FusionEngine 计步推算，配置和 App 实时定位页一致（`FusionEngine.live`，罗盘关）；
        /// 推算位置的增量送粒子滤波（`ShadowLocalizer.odometryStep`），arkit_pose.csv 不用（可以只有表头）
        case pdrIMU = "pdr-imu"
    }

    /// 已知起点（`oracleStart`）时起步朝向怎么给
    public enum StartHeading: String {
        /// 真值轨迹前 1.5 m 的方向（hpass-replay 的做法）。等于假定手机-行走夹角 δ≈0：只对手持看屏的数据成立（公开 ILC）
        case truth
        /// 不给朝向：粒子航向整圆撒开（口袋 / 包 / 摆臂等 δ 未知的携带方式；评估不能把真值航向漏给滤波器）
        case unknown
    }

    /// 回放时每个打分时刻的一行（hpass-eval --track-out → tools/lab/office_metrics.py）
    public struct TrackPoint {
        public var tMs: Int64
        /// 滤波器最新估计；nil = 还没有任何估计
        public var estimate: Point2?
        /// 有把握（App 会显示位置）
        public var converged: Bool
        public var uncertaintyCm: Double?
        public var reference: Point2
        public var hasReference = true
        public var published = false
        public var forcedReset = false
        /// Motion tick's actual correction branch, not a reason carried over from a cached estimate.
        public var positionChange: MagneticPositionChange? = nil
        public var inertialCoasting = false
        public var sequenceCandidates: [Point2] = []
        public var sequenceHandoff = false
        public var sequenceEndpointCount = 0
        public var sequenceRetrievalStatus = "inactive"
        public var sequenceRetrievalMethod = "none"
        public var sequenceSearchIndex: Int?
        public var sequenceSearchPoses = 0
        public var sequenceSearchElapsedMs: Double?
        /// 估计的房间（打开 reportRoom 时）和房间置信度
        public var roomId: String? = nil
        public var roomMass: Double = 0
        /// 惯导引擎判的携带模式（`--carry-motion` 时；否则 unknown）
        public var carryMode: CarryMode = .unknown
        /// 这一刻是静止冻结状态
        public var frozen = false
        /// 纯推算位置（`.pdrIMU`：惯导引擎的输出，已知起点时从真值起点、起步朝向出发；诊断用）
        public var odometry: Point2? = nil
        /// 滤波器报的置信度（诊断用）
        public var confidence: Double? = nil
        /// 诊断（`SessionEvaluator.trackDiagnostics` 打开时才算，每拍多扫一遍粒子）：全部粒子的位置散布（cm）、
        /// 航向偏差的圆周标准差（度）、步长比例的加权中位数 / 标准差
        public var spreadCm: Double? = nil
        public var headingSpreadDeg: Double? = nil
        /// Motion diagnostics for this particle prediction; nil on ticks without one.
        public var wallHits: Int? = nil
        public var wallTrials: Int? = nil
        /// Categorical motion sample for the aggregate-only office replay.
        public var wallMotionClass: String? = nil
        public var displayRecoveryStatus: String? = nil
        public var scaleMedian: Double? = nil
        public var scaleSigma: Double? = nil
        /// 航向偏差的加权直方图（12 格，−180°…180°）
        public var headingHistogram: [Double]? = nil
        /// 全部粒子相对报的位置的加权 RMS 距离（cm）
        public var spreadAroundEstimateCm: Double? = nil
        /// 全部粒子的加权平均位置
        public var particleMean: Point2? = nil
        /// 惯导引擎当前生效的步长 K（`.pdrIMU`；诊断用）
        public var stepK: Double? = nil
    }

    /// 逐点轨迹里带上粒子散布等诊断量（hpass-eval --diag-out）。默认关：每拍要多扫一遍粒子
    nonisolated(unsafe) public static var trackDiagnostics = false
    /// 冷启动（真实计步）用罗盘：地图 +y 轴的罗盘方位（°，见 `MapBearingEstimator.estimateDeclination`）。
    /// 仅旧档才用：惯导开罗盘、一半粒子信罗盘方向、一半整圆（MagneticEngine.makeColdStart）。nil = 不用
    nonisolated(unsafe) public static var coldCompassDeclinationDeg: Double?
    /// 已知起点跟踪时也开罗盘（实验，hpass-eval --track-compass）：惯导按这个地图 +y 罗盘方位慢慢往罗盘拉。nil = 不用
    nonisolated(unsafe) public static var trackCompassDeclinationDeg: Double?
    /// 已知起点时起点先验的散布（cm，实验，hpass-eval --start-spread）：模拟「从门口进店」（≈ 3 m）、「进店前 GPS 粗定位」（≈ 10 m）。
    /// nil = 跟踪档的 `TrackingProfile.startSpreadCm`
    nonisolated(unsafe) public static var oracleStartSpreadCm: Double?

    /// `.pdrIMU` 回放用的惯导引擎：App 实时定位页同一份配置（`FusionEngine.live`，罗盘关），**不带通道约束**
    /// （输出只当增量送粒子滤波，见 `FusionConfig.live`）。
    static func replayFusion(start: Point2, headingRad: Double, carryMotion: Bool, stepLengthScale: Double = 1,
                             mapAreaM2: Double? = nil) -> FusionEngine {
        FusionEngine.live(corridors: [], start: start, headingRad: headingRad, compass: false, stepLengthScale: stepLengthScale,
                          carryMotion: carryMotion, mapAreaM2: mapAreaM2)
    }

    /// 视觉里程计标定步长 K 的回放（hpass-eval --carry-k --vio-k）：一个有 ARKit 位姿的会话（测绘，或开着摄像头增强的定位）
    /// 按 App 的接法跑一遍——惯导引擎（携带运动模型）从 `initial` 学到的 K 开始，每个 ARKit 位姿配上最新的惯导输出位置喂
    /// `StepScaleCalibrator.observeVisualOdometry`——返回结束时的分姿态 K 和更新次数。不跑粒子滤波，不用地图。
    public static func learnStepScalesFromVIO(dir: URL, initial: [CarryMode: Double]) throws
        -> (scales: [CarryMode: Double], updates: Int, ratios: [Double]) {
        let s = try SurveySessionLoader.load(dir, requireAnchors: false)
        guard !s.poses.isEmpty else { return (initial, 0, []) }
        let f = replayFusion(start: .zero, headingRad: 0, carryMotion: true)
        if !initial.isEmpty { f.setLearnedStepScales(initial) }
        let cal = StepScaleCalibrator()
        var ratios: [Double] = []
        var last: Point2?
        var pi = 0
        for x in s.imu {
            // 这个 IMU 样本之前的 ARKit 位姿：配上当时最新的惯导位置
            while pi < s.poses.count, s.poses[pi].tMs <= x.tMs {
                let p = s.poses[pi]
                if let q = last, cal.observeVisualOdometry(tMs: p.tMs, ar: p.a, trackingNormal: p.normal, pdr: q, engine: f) != nil,
                   let r = cal.lastVIORatio { ratios.append(r) }
                pi += 1
            }
            if let out = f.process(x) { last = out.position }
        }
        return (f.learnedStepScales, cal.vioUpdates, ratios)
    }

    /// 真值轨迹从起点走出 `minCm` 后的方向（弧度，0 = 地图 +y，dx = sin）；走不出这么远返回 nil
    static func truthHeading(_ ref: [(tMs: Int64, p: Point2)], minCm: Double = 150) -> Double? {
        guard let r0 = ref.first, let far = ref.first(where: { $0.p.distance(to: r0.p) >= minCm }) else { return nil }
        return atan2(far.p.x - r0.p.x, far.p.y - r0.p.y)
    }

    public static func acceptanceReference(dir: URL, map: StoreMap) throws -> [(tMs: Int64, p: Point2)] {
        if let truth = Self.loadTruth(dir) { return truth }
        let session = try SurveySessionLoader.load(dir, mapOriginOffsetCm: map.originOffsetCm)
        // Corridor clipping in the external scorer must see actual anchor-aligned poses.
        let builder = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: [])
        return builder.prepare(session).0.track
    }

    public enum BlindReplayError: LocalizedError {
        case requiresUnseededIMU
        case warmStartRequiresForcedLoss
        case invalidWarmStart

        public var errorDescription: String? {
            switch self {
            case .requiresUnseededIMU:
                return "Blind replay requires IMU motion with no oracle, radio, or reused step-scale inputs."
            case .warmStartRequiresForcedLoss:
                return "A controlled warm start requires blind replay with a forced loss timestamp."
            case .invalidWarmStart:
                return "warm_start.csv must have an x_cm,y_cm header and exactly one finite position within the map."
            }
        }
    }

    private static func loadRecoveryWarmStart(_ dir: URL, map: StoreMap) throws -> Point2 {
        let url = dir.appendingPathComponent("warm_start.csv")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw BlindReplayError.invalidWarmStart }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 2, lines[0] == "x_cm,y_cm" else { throw BlindReplayError.invalidWarmStart }
        let columns = lines[1].split(separator: ",", omittingEmptySubsequences: false)
        guard columns.count == 2, let x = Double(columns[0]), let y = Double(columns[1]),
              x.isFinite, y.isFinite, x >= 0, x <= map.width, y >= 0, y <= map.height else {
            throw BlindReplayError.invalidWarmStart
        }
        return Point2(x, y)
    }

    /// Offline metadata only. These ordered fusion ticks include missing-reference rows.
    public struct ReplayCadencePoint {
        public let tMs: Int64
        public let published: Bool
        public let referenceAvailable: Bool
        public let estimatePresent: Bool
        public let roomTopMass: Double?
        public let roomSecondMass: Double?
        public let sharedDoorNear: Bool?
        public let sharedOpenSeam: Bool?
    }

    /// Report-only. No estimator call, widened door geometry, IDs, or coordinates leave this helper.
    static func replayCadencePoint(tMs: Int64, estimate: MagneticEstimate?, referenceAvailable: Bool, walkable: WalkableMap?) -> ReplayCadencePoint {
        let top = estimate.flatMap { $0.roomId == nil ? nil : $0.roomMass }
        let second = estimate.flatMap { $0.roomRunnerUpId == nil ? nil : $0.roomRunnerUpMass }
        var near: Bool?, seam: Bool?
        if let e = estimate, let topId = e.roomId, let secondId = e.roomRunnerUpId,
           topId != secondId, let w = walkable, let graph = w.rooms, graph.hasExplicitUnits {
            let a = graph.rooms.indices.filter { graph.rooms[$0].id == topId }
            let b = graph.rooms.indices.filter { graph.rooms[$0].id == secondId }
            if a.count == 1, b.count == 1 {
                let pair = Set([a[0], b[0]])
                seam = graph.doorRooms.dropFirst(graph.doors.count).contains { Set($0) == pair }
                let listed = graph.doors.indices.filter { Set(graph.doorRooms[$0]) == pair }
                // The graph associates labels using its raster's expanded depth. Check
                // real side membership with the original room polygons before trusting it.
                let physical = listed.filter { i in
                    let d = graph.doors[i]
                    guard d.center.x.isFinite, d.center.y.isFinite, d.width.isFinite,
                          d.thickness.isFinite, d.rotationDeg.isFinite, d.width > 0, d.thickness >= 0
                    else { return false }
                    let angle = d.rotationDeg * .pi / 180
                    let tangent = Point2(cos(angle), sin(angle)), normal = Point2(-sin(angle), cos(angle))
                    for fraction in [0.0, -0.25, 0.25] {
                        let axis = d.center + tangent * (fraction * d.width)
                        for offset in [5.0, 15.0, 25.0] {
                            let step = normal * (d.thickness / 2 + offset)
                            let left = axis - step, right = axis + step
                            let leftRooms = pair.filter { pointInPolygon(left, graph.rooms[$0].polygon) }
                            let rightRooms = pair.filter { pointInPolygon(right, graph.rooms[$0].polygon) }
                            if leftRooms.count == 1, rightRooms.count == 1, leftRooms != rightRooms,
                               w.wallMotionIsClear(from: left, to: right) { return true }
                        }
                    }
                    return false
                }
                // Near = <= 100 cm to a clamped point on the original opening's
                // centerline segment (not the wider raster connectivity region).
                if e.position.x.isFinite, e.position.y.isFinite {
                    if physical.contains(where: { i in
                        let d = graph.doors[i]
                        let angle = d.rotationDeg * .pi / 180
                        let tangent = Point2(cos(angle), sin(angle))
                        let along = (e.position - d.center).dot(tangent)
                        let nearest = d.center + tangent * min(max(along, -d.width / 2), d.width / 2)
                        return e.position.distance(to: nearest) <= 100
                    }) {
                        near = true
                    } else if physical.count == listed.count {
                        near = false
                    }
                }
            }
        }
        return ReplayCadencePoint(tMs: tMs, published: estimate.map { $0.converged && !$0.roomOnly } ?? false,
                                   referenceAvailable: referenceAvailable, estimatePresent: estimate != nil,
                                   roomTopMass: top, roomSecondMass: second, sharedDoorNear: near, sharedOpenSeam: seam)
    }

    public static func evaluate(dir: URL, map: StoreMap, field: MagneticFieldMap, ble: BLEFingerprintMap?,
                                walkable: WalkableMap?, crossCheck: Bool = true,
                                configure: ((inout MagneticConfig) -> Void)? = nil, seed: UInt64 = 1,
                                refTagPositions: [String: Point2]? = nil, oracleStart: Bool = false,
                                odometry: OdometrySource = .pdr, coldStartGate: Bool = false,
                                wifi: WiFiFingerprintMap? = nil, motion: MotionSource = .poses,
                                startHeading: StartHeading = .truth,
                                carryMotion: Bool = false, stationaryFreeze: Bool = false,
                                walkingDirectionEnabled: Bool = false,
                                stepLengthScale: Double = 1, learnedStepScales: [CarryMode: Double] = [:],
                                scaleDiagnostics: Bool = false, motionDiagnostics: Bool = false, posteriorStepScale: Bool = false,
                                noReference: Bool = false, blindTrack: Bool = false, resetAtMs: Int64? = nil, recoveryWarmStart: Bool = false,
                                sequenceRetrievalDiagnostics: Bool = false,
                                sequenceAuditMinimumDistanceCm: Double = 0,
                                onSequenceAudit: ((Int64, Int64?, SequenceRetrievalAudit) -> Void)? = nil,
                                onCadence: ((ReplayCadencePoint) -> Void)? = nil,
                                onTrack: ((TrackPoint) -> Void)? = nil) throws -> EvalReport {
        // 公开数据集基准 / 盲测会话：会话里有 truth.csv（t_ms,x_cm,y_cm）就直接当参考轨迹（位姿是合成的或根本没有，不能再对齐）；
        // 这时不需要 anchors.csv（盲测机不建图、没有锚点）
        if blindTrack && (motion != .pdrIMU || oracleStart || ble != nil || wifi != nil || !learnedStepScales.isEmpty) {
            throw BlindReplayError.requiresUnseededIMU
        }
        if recoveryWarmStart && (!blindTrack || resetAtMs == nil) { throw BlindReplayError.warmStartRequiresForcedLoss }
        if resetAtMs != nil && !blindTrack { throw BlindReplayError.requiresUnseededIMU }
        let warmStart: Point2? = recoveryWarmStart ? try Self.loadRecoveryWarmStart(dir, map: map) : nil
        // No-reference replay skips scoring; blind replay additionally loads only sensors.
        let skipReference = noReference || blindTrack
        let truth = skipReference ? nil : Self.loadTruth(dir)
        let s = try SurveySessionLoader.load(dir, requireAnchors: truth == nil && !skipReference,
                                             mapOriginOffsetCm: map.originOffsetCm, sensorOnly: blindTrack)
        // 参考轨迹：这个会话自己的对齐结果（只用它的锚点和贴通道，不用磁场）；给了标签位置时再用标签锚定修正一遍
        // （采集轨迹中途偏航时，不修正的参考本身就是错的）
        let refB = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: map.crosses)
        var ref = skipReference ? [] : (truth ?? refB.add(s).track)
        if !skipReference, truth == nil, let tp = refTagPositions, !map.crosses.isEmpty,
           let (fn, _) = TagTrajectoryCorrector(tagPositions: tp).solve(track: ref, ble: SurveySessionLoader.loadBLE(dir)) {
            let b2 = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: map.crosses)
            b2.correction = fn
            ref = b2.prepare(s).0.track
        }
        func refAt(_ t: Int64) -> Point2? {
            var lo = 0, hi = ref.count - 1
            guard hi > 0, t >= ref[0].tMs, t <= ref[hi].tMs else { return nil }
            while hi - lo > 1 { let m = (lo + hi) / 2; if ref[m].tMs <= t { lo = m } else { hi = m } }
            return t - ref[lo].tMs > 300 ? nil : ref[lo].p  // 参考点比查询时刻旧 300 ms 以上就不算
        }
        let pdr = motion == .pdrIMU
        let mapAreaM2 = map.width * map.height / 10_000
        // 冷启动配置档按地图外框面积取（和 App 实时定位页一样：小场地的搜索更强，见 SmallMapColdStart）；
        // 已知起点下面马上换成跟踪档，不传（不多撒一遍冷启动粒子，随机数序列和原来一样）
        let sh = ShadowLocalizer(field: field, walkable: walkable, useRawMag: blindTrack || !s.raw.isEmpty, configure: configure, seed: seed,
                                coldStartGate: coldStartGate, visualOdometry: !pdr,
                                mapAreaM2: oracleStart || recoveryWarmStart ? nil : mapAreaM2)
        sh.localizer.captureWallHits = motionDiagnostics
        // Dictionary iteration order cannot decide among equal-mass modes in paired blind replays.
        sh.localizer.stableClusterTies = blindTrack
        if blindTrack {
            // Start-of-recording calibration is available causally. Avoid a plausibility
            // check over the full held-out trace; without metadata the shadow learns online.
            sh.fixedBias = s.appBias.flatMap { b in b.0.isFinite && b.1.isFinite && b.2.isFinite ? b : nil }
        } else {
            sh.fixedBias = Self.usableAppBias(s)
        }
        sh.localizer.coldSequenceDiagnostics = blindTrack && (resetAtMs == nil || sequenceRetrievalDiagnostics)
            && (onTrack != nil || onSequenceAudit != nil)
        sh.captureSequenceObservationTimes = onSequenceAudit != nil
        sh.bleMap = ble
        sh.crossCheckEnabled = crossCheck
        // 真实计步：从 imu.csv 的陀螺和重力重新跑 FusionEngine.live，不读取 track.csv 的融合航向，
        // 也不用 imu.csv 的 heading_deg 或四元数偏航。无罗盘冷启动从地图中心、相对航向 0 起步；
        // 只有旧档可以启用磁罗盘和粒子航向先验。已知起点的真值起步朝向只用于 oracle 基准。
        // - 通道约束关（corridors 空）：只用增量时，按随便给的绝对位置 / 航向投影到通道会把增量剪掉或冻住（评审）；
        // - 起步朝向在参考轨迹的第一个点重新设：盲测会话里 IMU 比参考轨迹早开始（敲击、把手机放进口袋、转身起步），
        //   这段预滚的偏航不能变成之后每一步的恒定航向误差（评审）。
        // - carryMotion：携带无关的运动模型 + 粒子按携带模式重撒（App 同一套接法，见 docs/carry-motion.md）+ 步长 K 在线标定；
        // - stationaryFreeze：惯导说没在动就算静止，在房间里静止够久冻结，连续走几步解冻（StationaryFreezeDetector）
        var fusion: FusionEngine?
        var seedAt: (p: Point2, h: Double?)?
        let calibrator = StepScaleCalibrator()
        calibrator.learnFromPosterior = posteriorStepScale
        var freezeDet = StationaryFreezeDetector()
        var reachedRef = false
        if pdr {
            if let start = warmStart {
                fusion = Self.replayFusion(start: start, headingRad: 0, carryMotion: carryMotion,
                                           stepLengthScale: stepLengthScale, mapAreaM2: mapAreaM2)
                var config = oracleTrackingConfig(odometry: .pdr, headingKnown: false, mapAreaM2: mapAreaM2, configure: configure)
                config.uniformHeadingWhenUnknown = true
                sh.localizer.config = config
                sh.localizer.reset(start: start, spreadCm: TrackingProfile.startSpreadCm, headingUnknown: true)
            } else if oracleStart, let r0 = ref.first {
                let h = startHeading == .truth ? Self.truthHeading(ref) : nil
                let config = oracleTrackingConfig(odometry: odometry, headingKnown: h != nil,
                                                  mapAreaM2: mapAreaM2, configure: configure)
                if !config.compassFreeHeading, let decl = Self.trackCompassDeclinationDeg {
                    fusion = FusionEngine.live(corridors: [], start: r0.p, headingRad: h ?? 0, compass: true,
                                               stepLengthScale: stepLengthScale, declinationDeg: decl, carryMotion: carryMotion)
                } else {
                    fusion = Self.replayFusion(start: r0.p, headingRad: h ?? 0, carryMotion: carryMotion,
                                               stepLengthScale: stepLengthScale,
                                               mapAreaM2: config.compassFreeHeading ? mapAreaM2 : nil)
                }
                seedAt = (r0.p, h)
                sh.localizer.config = config
                sh.localizer.reset(start: r0.p, spreadCm: Self.oracleStartSpreadCm ?? TrackingProfile.startSpreadCm, headingUnknown: h == nil)
            } else if !blindTrack, (!sh.localizer.config.compassFreeHeading || wifi != nil), let decl = Self.coldCompassDeclinationDeg {
                fusion = FusionEngine.live(corridors: [], start: Point2(map.width / 2, map.height / 2), headingRad: nil, compass: true,
                                           stepLengthScale: stepLengthScale, declinationDeg: decl, carryMotion: carryMotion)
                sh.localizer.reset(start: nil, headingUnknown: true, priorFraction: 0.5)
            } else {
                fusion = Self.replayFusion(start: Point2(map.width / 2, map.height / 2), headingRad: 0, carryMotion: carryMotion,
                                           stepLengthScale: stepLengthScale,
                                           mapAreaM2: sh.localizer.config.compassFreeHeading ? mapAreaM2 : nil)
            }
            if let f = fusion { f.config.walkingDirectionPDR = walkingDirectionEnabled && f.config.turnAwarePDR }
            if carryMotion, let f = fusion {
                // App 每次开始定位时恢复本机存的分模式 K（StepScaleStore → setLearnedStepScales）；评估默认空 = 第一次用
                if !learnedStepScales.isEmpty { f.setLearnedStepScales(learnedStepScales) }
                // 参考轨迹开始之前的事件不重撒（已知起点的先验是在第一个参考点给的），到第一个参考点时补告知当前模式
                let preserveHeading = f.config.walkingDirectionPDR
                f.onCarryEvent = { ev in
                    if reachedRef { _ = sh.localizer.apply(ev, preserveHeading: preserveHeading) }
                }
            }
        }
        // 已知起点 + 已知朝向的「跟踪」模式（基准用，不含冷启动）：
        // 用参考轨迹前 8 m 把位姿坐标系转到地图坐标系，粒子从真实起点出发。
        // 配置用和实时定位页同一份跟踪配置档（MagneticConfig.tracking，按运动来源），起点撒开也一样
        // （TrackingProfile.startSpreadCm），量到的就是产品的跟踪行为；命令行的 configure 照样最后套上
        var poseRot = (c: 1.0, s: 0.0)
        if !pdr, oracleStart, let r0 = ref.first, let pi0 = s.poses.firstIndex(where: { $0.tMs >= r0.tMs }) {
            let a0 = s.poses[pi0].a
            if let pj = s.poses[pi0...].firstIndex(where: { $0.a.distance(to: a0) >= 800 }),
               let rj = ref.first(where: { $0.tMs >= s.poses[pj].tMs }) {
                let da = s.poses[pj].a - a0, dm = rj.p - r0.p
                let phi = atan2(dm.y, dm.x) - atan2(da.y, da.x)
                poseRot = (cos(phi), sin(phi))
                sh.localizer.config = oracleTrackingConfig(odometry: odometry, mapAreaM2: mapAreaM2, configure: configure)
                sh.localizer.reset(start: r0.p, spreadCm: TrackingProfile.startSpreadCm, headingUnknown: false)
            }
        }
        // Wi-Fi 冷启动（--wifi，只有 Android 能扫）：和已知起点不同时用
        var wifiScans: [WiFiScan] = []
        if let w = wifi, !oracleStart {
            sh.enableWiFi(w, odometry: odometry, configure: configure)
            wifiScans = WiFiScan.group(SurveySessionLoader.loadWiFi(dir))
        }
        if pdr && carryMotion { sh.localizer.config.carryModeAdaptive = true }
        if pdr && stationaryFreeze { sh.localizer.config.stationaryFreeze = true }
        let bleSamples = ble == nil ? [] : SurveySessionLoader.loadBLE(dir)
        enum Ev { case imu(IMUSample), raw(Int64, (Double, Double, Double)), ble(BLESample), wifi(WiFiScan), pose(SurveySession.Pose) }
        var evs: [(Int64, Int, Ev)] = []
        evs.reserveCapacity(s.imu.count + s.raw.count + s.poses.count + bleSamples.count + wifiScans.count)
        for x in s.imu { evs.append((x.tMs, 0, .imu(x))) }
        for x in s.raw { evs.append((x.tMs, 1, .raw(x.tMs, x.v))) }
        for x in bleSamples { evs.append((x.tMs, 2, .ble(x))) }
        for x in wifiScans { evs.append((x.tMs, 2, .wifi(x))) }
        // 真实计步时位姿不推粒子（会话里可以只有表头）
        if !pdr { for x in s.poses { evs.append((x.tMs, 3, .pose(x))) } }
        evs.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        let ev = LocalizationEvaluator()
        var inMapErr: [Double] = []
        var refTotal = 0, refInMap = 0
        func score(_ est: MagneticEstimate, _ r: Point2) {
            ev.add(estimate: est, reference: r)
            let covered = field.sample(at: r) != nil
            refTotal += 1
            if covered { refInMap += 1 }
            if covered && est.converged { inMapErr.append(est.position.distance(to: r)) }
        }
        // 每个运动节拍（位姿 / 惯导输出）都写一行轨迹，滤波器这一拍没更新时用它最新的估计
        var auditedSequence = false
        func track(_ t: Int64, odometry: Point2? = nil, forcedReset: Bool = false,
                   positionChange: MagneticPositionChange? = nil, didUpdateLocalizer: Bool = false) {
            if !auditedSequence, let onSequenceAudit,
               let audit = sh.localizer.sequenceAudit(minimumDistanceCm: sequenceAuditMinimumDistanceCm) {
                auditedSequence = true
                onSequenceAudit(t, sh.lastSequenceSampleMs, audit)
            }
            let cadence = pdr ? onCadence : nil
            guard onTrack != nil || cadence != nil else { return }
            let r = refAt(t)
            let e = sh.estimate
            let published = e.map { $0.converged && !$0.roomOnly } ?? false
            if let cadence {
                cadence(replayCadencePoint(tMs: t, estimate: e, referenceAvailable: r != nil, walkable: walkable))
            }
            guard let cb = onTrack, skipReference || r != nil else { return }
            var tp = TrackPoint(tMs: t, estimate: e?.position, converged: e?.converged ?? false,
                                uncertaintyCm: e?.uncertaintyCm,
                                reference: r ?? (blindTrack ? .zero : Point2(.nan, .nan)), hasReference: r != nil,
                                published: published, forcedReset: forcedReset,
                                roomId: e?.roomId, roomMass: e?.roomMass ?? 0,
                                carryMode: fusion?.carryMode ?? .unknown, frozen: sh.localizer.stationaryFrozen, odometry: odometry)
            tp.positionChange = positionChange
            tp.inertialCoasting = e?.inertialCoasting ?? false
            if motionDiagnostics && didUpdateLocalizer { tp.displayRecoveryStatus = e?.displayRecoveryStatus }
            tp.confidence = e?.confidence
            tp.sequenceCandidates = sh.localizer.sequenceDiagnostics()
            tp.sequenceHandoff = sh.localizer.sequenceHandoffOccurred
            if sequenceRetrievalDiagnostics {
                tp.sequenceEndpointCount = sh.localizer.sequenceEndpointCount
                tp.sequenceRetrievalStatus = sh.localizer.sequenceRetrievalStatus
                tp.sequenceRetrievalMethod = sh.localizer.sequenceRetrievalMethod
                tp.sequenceSearchIndex = sh.localizer.sequenceSearchIndex
                tp.sequenceSearchPoses = sh.localizer.sequenceSearchPoses
                tp.sequenceSearchElapsedMs = sh.localizer.sequenceSearchElapsedMs
            }
            if Self.trackDiagnostics {
                let ws = sh.localizer.weightedSpread(), ss = sh.localizer.scaleStatistics()
                tp.spreadCm = ws.spreadCm
                tp.particleMean = ws.mean
                tp.headingSpreadDeg = ws.headingSpreadDeg
                tp.scaleMedian = ss.median
                tp.scaleSigma = ss.sigma
                tp.headingHistogram = sh.localizer.headingBiasHistogram(bins: 12)
                if let p = e?.position { tp.spreadAroundEstimateCm = sh.localizer.weightedSpread(around: p) }
            }
            if motionDiagnostics, didUpdateLocalizer, let wall = sh.localizer.lastWallHits {
                tp.wallHits = wall.hits
                tp.wallTrials = wall.trials
                if tp.headingSpreadDeg == nil { tp.headingSpreadDeg = sh.localizer.weightedSpread().headingSpreadDeg }
                if let motion = sh.localizer.lastWallMotion {
                    tp.wallMotionClass = [
                        motion.contact?.obstacle.rawValue ?? "none",
                        motion.contact?.approach.rawValue ?? "none",
                        motion.slideAttempted ? "1" : "0",
                        motion.lateralAttempted ? "1" : "0",
                        motion.belowGlobalRetryGate ? "1" : "0",
                    ].joined(separator: ":")
                }
            }
            if scaleDiagnostics, odometry != nil {
                let st = sh.localizer.scaleStatistics()
                tp.scaleMedian = st.median
                tp.scaleSigma = st.sigma
                tp.stepK = fusion?.effectiveStepLengthK
            }
            cb(tp)
        }
        var lastFused: Point2?
        var lastRawV: (t: Int64, v: (Double, Double, Double))?
        var resetPending = resetAtMs
        for (_, _, e) in evs {
            switch e {
            case .imu(var x):
                sh.imu(x, useCalibratedBeforeRaw: blindTrack)
                // App 有偏置存档时喂惯导的磁场 = 原始 − 偏置（不是 iOS 校准值）
                if let b = sh.fixedBias, let r = lastRawV, abs(r.t - x.tMs) <= 30 {
                    x.mx = r.v.0 - b.0; x.my = r.v.1 - b.1; x.mz = r.v.2 - b.2
                }
                guard let f = fusion, let out = f.process(x) else { continue }
                if let pending = resetPending, out.tMs >= pending {
                    resetPending = nil
                    sh.forceReplayLoss()
                    lastRawV = nil
                    freezeDet = StationaryFreezeDetector()
                    lastFused = out.position
                    reachedRef = true
                    track(out.tMs, odometry: out.position, forcedReset: true)
                    continue
                }
                // 参考轨迹开始之前（盲测会话：开始敲击、把手机放进口袋那几秒）的位移不推粒子：已知起点是参考轨迹的第一个点
                if let r0 = ref.first, out.tMs < r0.tMs { lastFused = out.position; continue }
                if !reachedRef {
                    reachedRef = true
                    if let s0 = seedAt {
                        // 已知起点：在第一个参考点重新设起点和起步朝向（预滚的偏航不带进来）
                        f.setInitialPosition(s0.p, headingRad: s0.h)
                        seedAt = nil
                        lastFused = s0.p
                    } else {
                        lastFused = out.position
                    }
                    if carryMotion { sh.localizer.setCarryMode(f.activeCarryMode, respread: false) }
                    track(out.tMs, odometry: lastFused)
                    continue
                }
                let d = lastFused.map { out.position - $0 } ?? .zero
                lastFused = out.position
                if stationaryFreeze {
                    sh.localizer.feedStationary(&freezeDet, tMs: out.tMs, still: !out.isMoving, stepCount: out.stepCount)
                }
                let est = sh.odometryStep(delta: d, tMs: out.tMs, walkingDirection: out.walkingDirection)
                if let est, let r = refAt(out.tMs) { score(est, r) }
                if carryMotion { calibrator.step(deltaCm: d.length, engine: f, localizer: sh.localizer) }
                track(out.tMs, odometry: out.position, positionChange: est?.positionChange, didUpdateLocalizer: est != nil)
            case .raw(let t, let v):
                sh.rawMag(tMs: t, v)
                lastRawV = (t, v)
            case .ble(let b): sh.bleReading(tMs: b.tMs, id: b.id, rssi: b.rssi)
            case .wifi(let w): sh.wifiScan(w)
            case .pose(let p):
                let pa = Point2(p.a.x * poseRot.c - p.a.y * poseRot.s, p.a.x * poseRot.s + p.a.y * poseRot.c)
                let est = sh.pose(a: pa, normal: p.normal, tMs: p.tMs)
                if let est, let r = refAt(p.tMs) { score(est, r) }
                // 位姿（只转了方向、没平移到地图）当「纯推算」给 --odo-out：诊断只用它的路程 / 位移比例
                track(p.tMs, odometry: scaleDiagnostics ? pa : nil, positionChange: est?.positionChange,
                      didUpdateLocalizer: est != nil)
            }
        }
        var rep = EvalReport(session: dir.lastPathComponent, medianCm: ev.percentile(0.5), p90Cm: ev.percentile(0.9),
                          within1m: ev.within1m, jumps: ev.jumps, firstFixM: ev.firstFixPathCm.map { $0 / 100 },
                          pathM: ev.pathCm / 100, points: ev.errors.count, usedBLE: ble != nil,
                          wrongFixShare: ev.errors.isEmpty ? nil : Double(ev.errors.filter { $0 > 500 }.count) / Double(ev.errors.count),
                          crossCheckResets: sh.crossCheckResets,
                          inMapMedianCm: pct(inMapErr, 0.5), inMapP90Cm: pct(inMapErr, 0.9),
                          inMapWithin1m: inMapErr.isEmpty ? nil : Double(inMapErr.filter { $0 <= 100 }.count) / Double(inMapErr.count),
                          inMapShare: refTotal > 0 ? Double(refInMap) / Double(refTotal) : nil)
        rep.errorsCm = ev.errors
        rep.refPoints = refTotal
        rep.uncertaintiesCm = ev.uncertainties
        rep.estPathCm = ev.estPathCm
        rep.refPathFixCm = ev.refPathFixCm
        rep.bigJumps = ev.bigJumps
        rep.walkingDirectionDiagnostics = fusion?.walkingDirectionDiagnostics
        if carryMotion, let f = fusion {
            rep.learnedStepScales = Dictionary(uniqueKeysWithValues: f.learnedStepScales.map { ($0.key.rawValue, $0.value) })
            rep.stepScaleAbsorbed = calibrator.absorbed
        }
        return rep
    }

    /// 诊断：测试会话里每走 `everyCm` 取一次实测特征（和定位用的同一条流水线），和地图在参考位置的值比。
    /// 用来按「实际残差」标定跟踪档的观测噪声（见 MagneticConfig.trackingLikelihood）。只用有 truth.csv 的会话。
    public struct ResidualSample {
        public var tMs: Int64
        public var pathCm: Double
        public var feature: MagneticFeature
        /// 地图在参考位置的均值 / 标准差；nil = 那里没数据
        public var mean: MagneticFeature?
        public var sigma: MagneticFeature?
        /// 参考位置（地图坐标，cm）
        public var reference: Point2 = .zero
    }

    /// - map: 给了时，没有 truth.csv 的会话（自采建图会话，留一法）用它自己的对齐结果（锚点 + 贴通道）当参考，和 evaluate 一样
    public static func residualSamples(dir: URL, field: MagneticFieldMap, map: StoreMap? = nil, everyCm: Double = 50) throws -> [ResidualSample] {
        let truth = Self.loadTruth(dir)
        let s = try SurveySessionLoader.load(dir, requireAnchors: truth == nil, mapOriginOffsetCm: map?.originOffsetCm ?? .zero)
        var ref: [(tMs: Int64, p: Point2)]
        if let truth { ref = truth } else if let map {
            ref = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: map.crosses).add(s).track
        } else { return [] }
        guard ref.count > 1 else { return [] }
        func refAt(_ t: Int64) -> Point2? {
            var lo = 0, hi = ref.count - 1
            guard hi > 0, t >= ref[0].tMs, t <= ref[hi].tMs else { return nil }
            while hi - lo > 1 { let m = (lo + hi) / 2; if ref[m].tMs <= t { lo = m } else { hi = m } }
            return t - ref[lo].tMs > 300 ? nil : ref[lo].p
        }
        let sh = ShadowLocalizer(field: field, walkable: nil, useRawMag: !s.raw.isEmpty)
        sh.fixedBias = Self.usableAppBias(s)
        enum Ev { case imu(IMUSample), raw(Int64, (Double, Double, Double)), pose(SurveySession.Pose) }
        var evs: [(Int64, Int, Ev)] = []
        for x in s.imu { evs.append((x.tMs, 0, .imu(x))) }
        for x in s.raw { evs.append((x.tMs, 1, .raw(x.tMs, x.v))) }
        for x in s.poses { evs.append((x.tMs, 3, .pose(x))) }
        evs.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var out: [ResidualSample] = []
        var lastA: Point2?, path = 0.0, nextAt = everyCm
        for (_, _, e) in evs {
            switch e {
            case .imu(let x): sh.imu(x)
            case .raw(let t, let v): sh.rawMag(tMs: t, v)
            case .pose(let p):
                guard p.normal else { lastA = nil; continue }
                if let l = lastA, p.a.distance(to: l) < 300 { path += p.a.distance(to: l) }
                lastA = p.a
                guard path >= nextAt else { continue }
                nextAt = path + everyCm
                guard let f = sh.latestFeature, let r = refAt(p.tMs) else { continue }
                let m = field.sample(at: r)
                out.append(ResidualSample(tMs: p.tMs, pathCm: path, feature: f, mean: m?.mean, sigma: m?.sigma, reference: r))
            }
        }
        return out
    }
}
