import Foundation

/// Session-local hard-iron estimator. Only the sensor queue drives it. No clocks, UI or store side effects.
public final class MagBiasEstimator {
    public typealias Field = (Double, Double, Double)
    public enum Source: String {
        case none, learned, sphereFit = "sphere_fit", ios, estimating, autoLearned = "auto_learned", rejected
    }
    public enum Kind: String, Encodable { case start, estimate, accepted, rejected, timeout }
    public enum StoreAction: String, Encodable { case keep, replace, refresh }
    public struct Event: Encodable {
        public let kind: Kind
        public let tMs: Int64
        public fileprivate(set) var reason: String
        public let samples: Int
        public fileprivate(set) var biasUT: [Double]?
        public fileprivate(set) var medianUT: Double?
        public fileprivate(set) var turnScoreUT: Double?
        public fileprivate(set) var rmsUT: Double?
        public fileprivate(set) var allowedUT: [Double]?
        public fileprivate(set) var previousMedianUT: Double?
        public fileprivate(set) var previousRmsUT: Double?
        public fileprivate(set) var storeAction: StoreAction = .keep

        /// A rejected or merely estimated center can never reach the store.
        @discardableResult
        public func persist(using write: (Field, StoreAction) -> Bool) -> Bool {
            guard kind == .accepted, storeAction != .keep, let b = biasUT, b.count == 3 else { return false }
            return write((b[0], b[1], b[2]), storeAction)
        }
    }

    public static let timeoutMs: Int64 = 30_000
    static let validationWindowMs: Int64 = 15_000
    static let minSamples = 40
    static let slackUT = 15.0
    static let maxRmsUT = 6.0
    private static let requiredTurns = 4
    private static let cosHalfMinTurn = cos(15 * Double.pi / 360)
    private static let maxTurnScoreUT = 25.0
    private let mapBand: ClosedRange<Double>?
    private let stored: Field?
    private let storedAuto: Bool
    private var expired = false
    public private(set) var bias: Field?
    public private(set) var source: Source
    public private(set) var fitRmsUT: Double?
    public var polluted: Bool { source == .estimating || source == .rejected }
    /// Once recovery starts, iOS may train the estimate but must never feed positioning directly.
    public var ownsField: Bool { startMs != nil }
    public var fieldAccuracy: Int {
        guard bias != nil else { return -1 }
        return source == .learned || (source == .autoLearned && !ownsField) ? 2 : 1
    }
    private var startMs: Int64?
    private var validated = false
    private var validationStartMs: Int64?
    private var totals: [Double] = []
    public private(set) var savedMedianUT: Double?
    public var savedTurnCount: Int { turnScores.count }
    public var savedTurnScoreUT: Double? {
        turnScores.count == Self.requiredTurns ? turnScores.sorted()[1] : nil
    }
    private var turnScores: [Double] = []
    private var anchor: (t: Int64, w: Double, axis: FusionVec3, world: FusionVec3)?
    private var lastTurnRawMs: Int64?
    private var lastTurnMs: Int64?

    // No stored bias: keep the existing binned sphere fit.
    private var bins: [Int: [Field]] = [:]
    private var lastAddMs: Int64 = 0
    private var addedSinceFit = 0

    private let tracker = RawBiasTracker(windowSeconds: 10, minSeconds: 5)
    private var trainingCount = 0
    private var pairCount = 0
    private var lastPairMs: Int64?
    private var candidate: Field?
    private var checkStartMs: Int64?
    private var checkPairs: [(raw: Field, ios: Field)] = []

    public init(storedBias: Field? = nil, storedAuto: Bool = false, expectedTotalUT: ClosedRange<Double>? = nil) {
        stored = storedBias
        self.storedAuto = storedAuto
        bias = storedBias
        source = storedBias == nil ? .none : (storedAuto ? .autoLearned : .learned)
        mapBand = expectedTotalUT.map { ($0.lowerBound - Self.slackUT)...($0.upperBound + Self.slackUT) }
    }

    private static func subtract(_ a: Field, _ b: Field) -> Field { (a.0 - b.0, a.1 - b.1, a.2 - b.2) }
    private static func norm(_ v: Field) -> Double { hypot(hypot(v.0, v.1), v.2) }
    private static func array(_ v: Field) -> [Double] { [v.0, v.1, v.2] }

    public func corrected(_ raw: Field) -> Field? { bias.map { Self.subtract(raw, $0) } }

    // Same opening-window count, upper median and slack as the original saved-bias check.
    private static func ready(_ count: Int, elapsed: Int64) -> Bool {
        count >= minSamples && (elapsed >= validationWindowMs || count >= 4 * minSamples)
    }

    public func startStale(tMs: Int64) -> Event {
        expired = true
        return begin(tMs: tMs, reason: "expired", samples: 0)
    }

    private func begin(tMs: Int64, reason: String, samples: Int) -> Event {
        var e = Event(kind: .start, tMs: tMs, reason: reason, samples: samples)
        e.biasUT = bias.map(Self.array)
        let band = mapBand ?? HardIronCheck.plausibleUT
        e.allowedUT = [band.lowerBound, band.upperBound]
        bias = nil
        fitRmsUT = nil
        source = .estimating
        startMs = tMs
        return e
    }

    public func addRaw(tMs: Int64, _ v: Field) -> Event? {
        guard !ownsField, v.0.isFinite, v.1.isFinite, v.2.isFinite else { return nil }
        if !validated, let c = corrected(v), let band = mapBand {
            if validationStartMs == nil { validationStartMs = tMs }
            totals.append(Self.norm(c))
            if Self.ready(totals.count, elapsed: tMs - (validationStartMs ?? tMs)) {
                validated = true
                let median = totals.sorted()[totals.count / 2]
                savedMedianUT = median
                if !band.contains(median) {
                    var e = begin(tMs: tMs, reason: "saved_field_out_of_range", samples: totals.count)
                    e.medianUT = median
                    return e
                }
                if let e = rejectOnTurns(tMs: tMs) { return e }
            }
        }
        guard source == .none || source == .sphereFit, tMs - lastAddMs >= 200 else { return nil }
        lastAddMs = tMs
        let key = Int((v.0 / 10).rounded()) &* 73856093 ^ Int((v.1 / 10).rounded()) &* 19349663 ^ Int((v.2 / 10).rounded()) &* 83492791
        var bin = bins[key] ?? []
        bin.append(v)
        if bin.count > 3 { bin.removeFirst() }
        bins[key] = bin
        addedSinceFit += 1
        if addedSinceFit >= 25 { addedSinceFit = 0; fit() }
        return nil
    }

    /// In a short turn the local field is approximately fixed in world coordinates. A wrong
    /// device-fixed center sweeps a chord there, even when both centers pass the map median.
    /// Four disjoint turn intervals; score is the second smallest, so one bad segment cannot veto.
    public func addSavedAttitude(tMs: Int64, rawMs: Int64, raw: Field,
                                 attitude: (Double, Double, Double, Double)) -> Event? {
        guard stored != nil, !ownsField, turnScores.count < Self.requiredTurns, let start = validationStartMs,
              tMs >= start, tMs - start <= Self.validationWindowMs,
              rawMs >= start, rawMs <= tMs, tMs - rawMs <= 30,
              rawMs > (lastTurnRawMs ?? Int64.min), tMs > (lastTurnMs ?? Int64.min),
              let c = corrected(raw) else { return nil }
        let v = FusionVec3(c.0, c.1, c.2)
        let xyz = FusionVec3(attitude.1, attitude.2, attitude.3)
        let n = (attitude.0 * attitude.0 + xyz.dot(xyz)).squareRoot()
        guard v.norm.isFinite, n.isFinite, abs(n - 1) <= 0.05 else { return nil }
        let w = attitude.0 / n, axis = xyz * (1 / n)
        let cross = axis.cross(v) * 2
        let pose = (t: tMs, w: w, axis: axis, world: v + cross * w + axis.cross(cross))
        let previousMs = lastTurnMs
        lastTurnMs = tMs
        lastTurnRawMs = rawMs
        guard let a = anchor, let previousMs, tMs - previousMs <= 100, tMs - a.t <= 500 else {
            anchor = pose
            return nil
        }
        let dot = abs(w * a.w + axis.dot(a.axis))  // q and -q are the same attitude
        guard dot <= Self.cosHalfMinTurn else { return nil }
        let chord = 2 * (1 - dot * dot).squareRoot()
        turnScores.append((pose.world - a.world).norm / chord)
        anchor = pose
        return rejectOnTurns(tMs: tMs)
    }

    private func rejectOnTurns(tMs: Int64) -> Event? {
        guard let median = savedMedianUT, let score = savedTurnScoreUT, score > Self.maxTurnScoreUT else { return nil }
        var e = begin(tMs: tMs, reason: "saved_rotation_residual", samples: turnScores.count)
        e.medianUT = median
        e.turnScoreUT = score
        return e
    }

    /// Also called by a wall-clock watchdog; does not require *any* new sensor callbacks.
    public func tick(tMs: Int64) -> Event? {
        guard source == .estimating, let startMs, tMs - startMs >= Self.timeoutMs else { return nil }
        source = .rejected
        return Event(kind: .timeout, tMs: tMs, reason: "no_valid_estimate", samples: pairCount)
    }

    /// Only original CoreMotion fields, never our own corrected values. Fit and validation use
    /// disjoint, ordered raw readings. A stable raw-minus-iOS offset doesn't require 3-D rotation.
    public func addPair(tMs: Int64, rawMs: Int64, raw: Field, calibrated: Field, accuracy: Int) -> Event? {
        if let timeout = tick(tMs: tMs) { return timeout }
        guard source == .estimating, accuracy >= 1, abs(rawMs - tMs) <= 30,
              rawMs > (lastPairMs ?? Int64.min), IMUSample.calibratedFieldValid(calibrated),
              IMUSample.calibratedFieldValid(raw) else { return nil }
        lastPairMs = rawMs
        pairCount += 1
        guard let b = candidate else {
            tracker.add(tMs: rawMs, raw: raw, calibrated: calibrated)
            trainingCount += 1
            guard trainingCount >= Self.minSamples, let fit = tracker.bias else { return nil }
            candidate = fit
            var e = Event(kind: .estimate, tMs: tMs, reason: "raw_minus_ios", samples: trainingCount)
            e.biasUT = Self.array(fit)
            return e
        }
        if checkStartMs == nil { checkStartMs = rawMs }
        checkPairs.append((raw, calibrated))
        guard Self.ready(checkPairs.count, elapsed: rawMs - (checkStartMs ?? rawMs)) else { return nil }
        func score(_ bias: Field) -> (median: Double, rms: Double) {
            var norms: [Double] = [], se = 0.0
            for p in checkPairs {
                let c = Self.subtract(p.raw, bias)
                norms.append(Self.norm(c))
                let residual = Self.norm(Self.subtract(c, p.ios))
                se += residual * residual
            }
            return (norms.sorted()[norms.count / 2], (se / Double(norms.count)).squareRoot())
        }
        let band = mapBand ?? HardIronCheck.plausibleUT
        let result = score(b)
        let trust = MagneticTrustMonitor.Config()
        func usableField(_ median: Double) -> Bool {
            band.contains(median) && median >= trust.minNormUT && median <= trust.maxNormUT
        }
        let plausible = usableField(result.median)
        let ok = plausible && result.rms <= Self.maxRmsUT
        var e = Event(kind: ok ? .accepted : .rejected, tMs: tMs,
                      reason: !plausible ? "field_out_of_range" : (ok ? "validated" : "pair_residual"),
                      samples: checkPairs.count)
        e.biasUT = Self.array(b)
        e.medianUT = result.median
        e.rmsUT = result.rms
        if ok {
            bias = b
            fitRmsUT = result.rms
            source = .autoLearned
            if let old = stored {
                let prev = score(old)
                e.previousMedianUT = prev.median
                e.previousRmsUT = prev.rms
                if !usableField(prev.median) || prev.rms > Self.maxRmsUT || result.rms + 3 < prev.rms {
                    e.storeAction = .replace
                } else {
                    // Old center independently passed both gates too. Do not introduce a
                    // lateral offset just because iOS differed slightly; renew only its age if expired.
                    bias = old
                    source = storedAuto ? .autoLearned : .learned
                    fitRmsUT = prev.rms
                    e.biasUT = Self.array(old)
                    e.medianUT = prev.median
                    e.rmsUT = prev.rms
                    e.reason = "stored_revalidated"
                    e.storeAction = expired ? .refresh : .keep
                }
            } else { e.storeAction = .replace }
        } else {
            // iOS may still be converging. Start an independent attempt, not a new deadline.
            tracker.reset()
            trainingCount = 0
            candidate = nil
            checkStartMs = nil
        }
        checkPairs.removeAll(keepingCapacity: true)
        return e
    }

    private func fit() {
        let pts = bins.values.flatMap { $0 }
        guard pts.count >= 60 else { return }
        guard let r = HardIronFit.sphere(pts) else { return }
        // 朝向覆盖不够时球心不可信：每个轴向上的跨度都要明显大于噪声
        let span = { (k: KeyPath<(Double, Double, Double), Double>) -> Double in
            let v = pts.map { $0[keyPath: k] }
            return (v.max() ?? 0) - (v.min() ?? 0)
        }
        guard span(\.0) >= 40, span(\.1) >= 40, span(\.2) >= 40 else { return }
        guard r.radius >= 15, r.radius <= 150, r.rms <= 10 else { return }
        bias = r.center
        source = .sphereFit
        fitRmsUT = r.rms
    }
}
