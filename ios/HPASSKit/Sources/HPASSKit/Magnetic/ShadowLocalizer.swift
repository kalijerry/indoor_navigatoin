import Foundation

/// 跟着建图采集一起跑的地磁定位（冷启动、不知道起点和朝向），和实时定位页「自动定位」是同一套：
/// 原始磁力计减偏置 → 特征；ARKit 的位移（自身坐标系）当运动；粒子滤波找位置。
///
/// 两个用途：
/// 1. 自动起点：在已经有磁场图的区域，开始采集后直接走，定到了就自动当起点，不用长按、设朝向；
/// 2. 精度测试：采集的轨迹（ARKit + 贴通道）当参考，看地磁定位差多少。
///
/// 非线程安全，所有调用放在同一个串行队列里。
public final class ShadowLocalizer {
    public let localizer: MagneticLocalizer
    public let rotFit = ARMapRotationFit()
    public let useRawMag: Bool

    private let extractor = MagneticFeatureExtractor()
    private let bias = RawBiasTracker()
    /// App 标定的本机偏置（µT）：有就一直用它扣原始磁力计，不再按「原始 − iOS 校准」现估
    /// （App 实时定位有偏置存档时就是这样，见 meta `mag_calibration` = app_hard_iron）。评估器按会话的 `appBias` 设
    public var fixedBias: (Double, Double, Double)?
    private var inputs = MagneticInputGate()
    private var latest: MagneticFeature?
    private(set) var lastSequenceSampleMs: Int64?
    var captureSequenceObservationTimes = false
    /// 最近一次的磁场特征（诊断用：量读数和地图的残差）
    public var latestFeature: MagneticFeature? { latest }
    var latestFeatureSampleMs: Int64? { extractor.lastMagneticSampleMs }
    private var lastA: Point2?
    private var accum = Point2.zero
    private var accumulatedWalkingDirection: WalkingDirectionMotion?

    public private(set) var estimate: MagneticEstimate?
    /// 收敛之后、位置一路连续（没跳）走了多远（cm）
    public private(set) var stableCm = 0.0
    /// 最近一次 step 时的 ARKit 位置（和 estimate 同一时刻）
    public private(set) var estimateA: Point2?

    /// 每走这么远（cm）送一次滤波器
    public var stepCm = 20.0
    /// 蓝牙指纹（有就每秒用最近 2.5 秒的标签读数当粗定位，和实时定位页一样）
    public var bleMap: BLEFingerprintMap?
    private var bleWindow: [(t: Int64, id: String, rssi: Double)] = []
    private var lastBle: Int64 = 0
    /// 蓝牙交叉检验 / 不在采集区域判断（见 BLEAssist）
    public var crossCheckEnabled = true
    private var assist: BLEAssist?
    public var crossCheckResets: Int { assist?.resets ?? 0 }
    public var outsideSurveyed: Bool { assist?.outsideSurveyed ?? false }

    /// Wi-Fi 冷启动（见 WiFiColdStartProfile；只有 Android 能扫 Wi-Fi）。用 `enableWiFi` 打开，nil = 不用
    public private(set) var wifiMap: WiFiFingerprintMap?
    /// 已经用第一次 Wi-Fi 定位撒过粒子
    public private(set) var wifiSeeded = false
    /// 用上的 Wi-Fi 定位次数
    public private(set) var wifiFixes = 0
    /// 重新撒粒子的次数（连续几次 Wi-Fi 定位都离粒子很远，见 WiFiColdStartProfile.reseedDistanceCm）
    public private(set) var wifiReseeds = 0
    private var wifiFarFixes: [Point2] = []

    /// - Parameter coldStartGate: 打开冷启动收敛门（`MagneticConfig.applyColdStartGate`）：只在还没用过外部位置先验
    ///   （蓝牙粗定位 / 标签范围）时起作用，走够路、峰够突出才宣布定到，宁可不报也不报错的。默认关（原有行为）。
    /// - Parameter visualOdometry: 冷启动配置档按哪种运动来源取（`MagneticConfig.liveColdStart`）。默认 true（ARKit 位姿，原有行为）；
    ///   评估器的 `.pdrIMU`（真实计步推算）传 false，和 App 不开视觉里程计时的冷启动一致。
    /// - Parameter mapAreaM2: 地图外框面积（m²），和 App 实时定位页一样传给 `liveColdStart`：小场地的冷启动搜索更强
    ///   （`SmallMapColdStart`）。nil = 不知道（原有行为；采集时的影子定位不传）。评估器传地图的外框面积。
    public init(field: MagneticFieldMap, walkable: WalkableMap?, useRawMag: Bool,
                configure: ((inout MagneticConfig) -> Void)? = nil, seed: UInt64 = 1, coldStartGate: Bool = false,
                visualOdometry: Bool = true, mapAreaM2: Double? = nil) {
        // 和实时定位页的冷启动同一份配置档（hybridOffset 实测同会话 P90 258→131 cm、首次定位 7→4 m，见 docs/roadmap.md），
        // 只有一处不同：采集时的影子定位 / 自动起点、评估默认照旧在只靠地磁时也报位置；
        // App 的行为（只靠地磁不报）用 hpass-eval --no-mag-only-cold-fix（Lab 的冷启动场景都这样跑）
        var cfg = MagneticConfig.liveColdStart(visualOdometry: visualOdometry, mapAreaM2: mapAreaM2)
        cfg.magOnlyColdStartReports = true
        if coldStartGate {
            cfg.applyColdStartGate()
            cfg.uniformHeadingForInjection = true   // 冷启动不知道朝向：注入的新粒子朝向也全方向
        }
        configure?(&cfg)
        localizer = MagneticLocalizer(field: field, walkable: walkable, config: cfg, seed: seed)
        localizer.reset(start: nil, headingUnknown: true)
        self.useRawMag = useRawMag
    }

    /// 只在定位回放中按 App 的场强范围过滤，标定和地图诊断用原始范围。
    func enablePositioningNormCheck() { extractor.normCheck = .init() }

    public func imu(_ s: IMUSample, useCalibratedBeforeRaw: Bool = false) {
        guard inputs.acceptIMU(tMs: s.tMs) else { return }
        extractor.updateGravity(s)
        if useRawMag && fixedBias != nil {
            if useCalibratedBeforeRaw && inputs.raw == nil {
                latest = extractor.process(magnetic: (s.mx, s.my, s.mz), tMs: s.tMs) ?? latest
            }
            // 原始磁力计逐个出特征（rawMag），这里只更新重力
        } else if useRawMag {
            if let r = inputs.pairedRaw(at: s.tMs) { bias.add(tMs: s.tMs, raw: r, calibrated: (s.mx, s.my, s.mz)) }
            if !bias.isReady { latest = extractor.process(magnetic: (s.mx, s.my, s.mz), tMs: s.tMs) ?? latest }
        } else {
            latest = extractor.process(magnetic: (s.mx, s.my, s.mz), tMs: s.tMs) ?? latest
        }
    }

    public func rawMag(tMs: Int64, _ v: (Double, Double, Double)) {
        guard inputs.acceptRaw(v, tMs: tMs) else { return }
        if useRawMag, let b = fixedBias {
            latest = extractor.process(magnetic: (v.0 - b.0, v.1 - b.1, v.2 - b.2), tMs: tMs) ?? latest
        } else if useRawMag, let m = bias.corrected(v) { latest = extractor.process(magnetic: m, tMs: tMs) ?? latest }
    }

    /// Injected loss for sensor-only replay. The baseline uses the legacy loss
    /// transition; the experimental localizer restarts its global search.
    func forceReplayLoss() {
        localizer.declareLost()
        localizer.releaseStationaryFreeze()
        estimate = nil
        estimateA = nil
        stableCm = 0
        rotFit.reset()
        accum = .zero
        accumulatedWalkingDirection = nil
        lastA = nil
        latest = nil
        lastSequenceSampleMs = nil
        inputs = MagneticInputGate()
        bias.reset()
        extractor.reset()
    }

    public func bleReading(tMs: Int64, id: String, rssi: Double) {
        guard bleMap != nil else { return }
        bleWindow.append((tMs, id, rssi))
        if bleWindow.count > 3000 { bleWindow.removeFirst(bleWindow.count - 3000) }
    }

    private func bleTick(_ t: Int64) {
        // Wi-Fi 冷启动不用蓝牙：BLEAssist 的判丢会让滤波器回到没定到的状态（地磁满权重 + 全图注入），
        // 而报的位置还是 Wi-Fi 门控的加权平均，悄悄变成另一套算法
        guard wifiMap == nil else { return }
        guard let m = bleMap, t - lastBle >= 1000 else { return }
        lastBle = t
        bleWindow.removeAll { $0.t < t - 2500 || $0.t > t }
        var acc: [String: (Double, Int)] = [:]
        for r in bleWindow { let a = acc[r.id] ?? (0, 0); acc[r.id] = (a.0 + r.rssi, a.1 + 1) }
        if assist == nil || assist!.map.tags.count != m.tags.count { assist = BLEAssist(map: m) }
        assist!.crossCheckEnabled = crossCheckEnabled
        assist!.tick(obs: acc.mapValues { $0.0 / Double($0.1) }, localizer: localizer,
                     current: localizer.isConverged ? estimate?.position : nil, candidate: estimate?.position)
    }

    /// 打开 Wi-Fi 冷启动：滤波器换成 Wi-Fi 冷启动配置档（configure 照样最后套上），第一次 Wi-Fi 定位之前不报位置。
    public func enableWiFi(_ map: WiFiFingerprintMap, odometry: OdometrySource, configure: ((inout MagneticConfig) -> Void)? = nil) {
        var cfg = MagneticConfig.wifiColdStart(odometry: odometry)
        configure?(&cfg)
        localizer.config = cfg
        wifiMap = map
        wifiSeeded = false
        wifiFarFixes = []
    }

    /// 一次 Wi-Fi 扫描（打开了 Wi-Fi 冷启动才有用）。第一次定到就按它撒粒子，之后每次给一个重尾的位置观测。
    public func wifiScan(_ scan: WiFiScan) {
        guard let m = wifiMap, let fix = m.locate(scan, k: WiFiColdStartProfile.neighbours) else { return }
        wifiFixes += 1
        if !wifiSeeded {
            localizer.reset(start: fix.position, spreadCm: WiFiColdStartProfile.seedSpreadCm, headingUnknown: true, walkableTries: 30)
            wifiSeeded = true
            return
        }
        // 跟踪档不判丢、定到后不注入新粒子，粒子只会在第一次定位附近：第一次就是离群的定位时永远拉不回来。
        // 离粒子很远（3σ 外）的定位先不用（单次离群），连续几次都这样就按这几次的平均重新撒
        if fix.position.distance(to: localizer.weightedSpread().mean) > WiFiColdStartProfile.reseedDistanceCm {
            wifiFarFixes.append(fix.position)
            if wifiFarFixes.count >= WiFiColdStartProfile.reseedAfterFixes {
                let c = Point2(wifiFarFixes.map(\.x).reduce(0, +) / Double(wifiFarFixes.count),
                               wifiFarFixes.map(\.y).reduce(0, +) / Double(wifiFarFixes.count))
                localizer.reset(start: c, spreadCm: WiFiColdStartProfile.seedSpreadCm, headingUnknown: true, walkableTries: 30)
                wifiFarFixes = []
                wifiReseeds += 1
            }
            return
        } else {
            wifiFarFixes = []
        }
        localizer.applyRobustPositionPrior(fix.position, sigmaCm: WiFiColdStartProfile.priorSigmaCm, nu: WiFiColdStartProfile.priorNu)
    }

    /// ARKit 位姿。送进滤波器时返回新的估计。`tMs` 给了才会用蓝牙。
    @discardableResult
    public func pose(a: Point2, normal: Bool, tMs: Int64? = nil) -> MagneticEstimate? {
        guard normal else { lastA = nil; return nil }
        defer { lastA = a }
        guard let l = lastA else { return nil }
        let d = a - l
        guard d.length < 300 else { return nil }          // ARKit 坐标系重置
        return odometryStep(delta: d, tMs: tMs, a: a)
    }

    /// 一段位移（cm，和粒子运动同一约定）：累计够 `stepCm` 才送一次滤波器，送了就返回新的估计。
    /// ARKit 位姿（`pose`）和计步推算（评估器 `.pdrIMU`：FusionEngine 输出位置的增量）共用这一段。
    /// - Parameters:
    ///   - tMs: 给了才会用蓝牙
    ///   - a: 这一步结束时运动来源自己坐标系里的位置（ARKit），只给地图朝向拟合 `rotFit` 用；nil = 不拟合
    @discardableResult
    public func odometryStep(delta d: Point2, tMs: Int64?, a: Point2? = nil,
                             walkingDirection: WalkingDirectionMotion? = nil) -> MagneticEstimate? {
        accum = accum + d
        if d.length > 0 {
            accumulatedWalkingDirection = walkingDirection?.merging(accumulatedWalkingDirection)
        }
        guard accum.length >= stepCm else { return nil }
        let step = accum
        let direction = accumulatedWalkingDirection
        accum = .zero
        accumulatedWalkingDirection = nil
        let prev = estimate
        if let t = tMs { bleTick(t) }
        var e: MagneticEstimate
        if wifiMap != nil {
            // Wi-Fi 冷启动：第一次 Wi-Fi 定位之前不动滤波器、不报位置；之后报全部粒子的加权平均，散布够小才算定到
            // （门限见 WiFiColdStartProfile：开始报要位置、航向都够集中，已经在报时位置门限放宽一点）
            guard wifiSeeded else {
                estimate = MagneticEstimate(position: .zero, uncertaintyCm: .infinity, confidence: 0, effectiveRatio: 1,
                                            updates: 0, converged: false)
                stableCm = 0
                return estimate
            }
            e = localizer.step(delta: step, feature: latest, trust: 1, walkingDirection: direction)
            let (mean, spread, headingSpread) = localizer.weightedSpread()
            e.position = mean
            e.uncertaintyCm = spread
            e.displayDisagreementCm = nil // The published point is now the Wi-Fi mean, not the magnetic anchor.
            let gate = prev?.converged == true ? WiFiColdStartProfile.holdSpreadCm : WiFiColdStartProfile.reportSpreadCm
            e.converged = spread < gate && headingSpread < WiFiColdStartProfile.reportHeadingSpreadDeg
        } else {
            let fresh: Bool
            // 无位姿时间戳的旧调用仍可使用新的磁力计样本，只跳过年龄检查。
            if let sample = extractor.lastMagneticSampleMs,
               lastSequenceSampleMs.map({ sample > $0 }) ?? true,
               tMs.map({ sample <= $0 && $0 - sample <= 250 }) ?? true {
                fresh = true
                lastSequenceSampleMs = sample
            } else {
                fresh = false
            }
            e = localizer.step(delta: step, feature: latest, trust: 1, magneticReadingFresh: fresh,
                               walkingDirection: direction)
            if captureSequenceObservationTimes, fresh, let tMs, let sample = lastSequenceSampleMs {
                localizer.stampSequenceObservation(motionMs: tMs, magneticMs: sample)
            }
        }
        estimate = e
        estimateA = a
        if e.converged {
            // 连续：这一步估计挪动的距离和实际走的差不多
            let moved = prev.map { e.position.distance(to: $0.position) } ?? 0
            if prev?.converged == true && moved < step.length + 60 { stableCm += step.length } else { stableCm = 0 }
            if let a { rotFit.add(ar: a, map: e.position) }
        } else {
            stableCm = 0
            rotFit.reset()
        }
        return e
    }
}

/// 地磁定位精度统计：参考轨迹（采集时 ARKit + 贴通道）和地磁定位的位置比。
public final class LocalizationEvaluator {
    public private(set) var errors: [Double] = []
    /// 和 `errors` 一一对应：报的 1σ 不确定度（cm，`MagneticEstimate.uncertaintyCm`；不是有限正数时记 −1 = 没报）。
    /// 量不确定度标定得诚不诚实（误差 / 不确定度的中位、落在 1σ / 2σ 以内的比例）
    public private(set) var uncertainties: [Double] = []
    public private(set) var firstFixPathCm: Double?
    public private(set) var jumps = 0
    public private(set) var pathCm = 0.0
    /// 跳点 / 来回抖：相邻两个有把握的打分点之间，估计走过的路（Σ|Δ估计|）和参考走过的路（Σ|Δ参考|）；
    /// 两者之比 = 报的轨迹比真实轨迹长多少倍（1 = 不抖）
    public private(set) var estPathCm = 0.0
    public private(set) var refPathFixCm = 0.0
    /// 相邻两个有把握的打分点之间估计挪动超过 `bigJumpCm` 的次数（每次打分只走约 20 cm，挪这么远就是跳）
    public private(set) var bigJumps = 0
    public static let bigJumpCm = 300.0
    private var lastRef: Point2?
    private var lastEst: Point2?
    private var lastFixRef: Point2?

    public init() {}

    /// 每次地磁定位出结果时调用。没收敛的不算误差（实时定位页也不显示）。
    public func add(estimate e: MagneticEstimate, reference r: Point2) {
        if let l = lastRef { pathCm += r.distance(to: l) }
        lastRef = r
        guard e.converged else { lastEst = nil; lastFixRef = nil; return }
        if firstFixPathCm == nil { firstFixPathCm = pathCm }
        if let le = lastEst {
            let d = e.position.distance(to: le)
            if d > 200 { jumps += 1 }
            if d > Self.bigJumpCm { bigJumps += 1 }
            estPathCm += d
            if let lr = lastFixRef { refPathFixCm += r.distance(to: lr) }
        }
        lastEst = e.position
        lastFixRef = r
        errors.append(e.position.distance(to: r))
        uncertainties.append(e.uncertaintyCm.isFinite && e.uncertaintyCm > 0 ? e.uncertaintyCm : -1)
    }

    public func percentile(_ q: Double) -> Double? {
        guard !errors.isEmpty else { return nil }
        let s = errors.sorted()
        return s[min(Int(Double(s.count - 1) * q + 0.5), s.count - 1)]
    }

    /// 误差 ≤ 1 m 的比例
    public var within1m: Double? { errors.isEmpty ? nil : Double(errors.filter { $0 <= 100 }.count) / Double(errors.count) }

    public var summary: String {
        guard let m = percentile(0.5), let p = percentile(0.9) else {
            return pathCm > 0 ? "走了 \(Int(pathCm / 100)) m，还没定位成功" : "还没有数据"
        }
        return "中位 \(Int(m)) cm · P90 \(Int(p)) cm · ≤1 m \(Int((within1m ?? 0) * 100))% · 跳 \(jumps) 次 · 首次定位走了 \(Int((firstFixPathCm ?? 0) / 100)) m"
    }
}
