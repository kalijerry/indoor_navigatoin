import Foundation

/// 看板「路线」页用的分段数据（云端建图时导出，传到后台 /api/segments/<地图>）。
///
/// 每段给出「原始位置」（只做了起点 / 朝向对齐，没做多遍自动对齐、没套手动修改）的样本，
/// 和现在实际用的变换（手动摆过的用手动的，否则用自动对齐的）。看板按 变换(原始位置) 画，
/// 拖动 / 旋转时在现在的变换上再叠一层，存成新的手动修改（同样作用在原始位置上，见 SurveySegments.Edit）。
/// 着色在看板里按同一套规则实时重算（SurveySegments.consistency），这里也算一份写进去。
public struct SurveySegmentExport: Codable {
    public struct Transform: Codable, Equatable {
        public var dx: Double
        public var dy: Double
        public var rotDeg: Double
        public var pivotX: Double
        public var pivotY: Double
    }

    public struct Segment: Codable {
        /// 会话名 @ 开始时间（ms）
        public var id: String
        public var session: String
        public var t0Ms: Int64
        public var t1Ms: Int64
        public var lengthM: Double
        /// 原始位置的样本：[x cm, y cm, |B| µT, Bz µT]（已减掉会话整体偏移），约 25 cm 一个
        public var raw: [[Double]]
        /// 现在实际套的变换（手动摆过的 = 手动的，否则 = 这次建图的自动对齐；nil = 原样）
        public var current: Transform?
        /// 手动摆过的话是那份修改
        public var edit: Transform?
        /// 不管手动摆放时自动对齐会放在哪（看板「复位」用）
        public var auto: Transform?
        public var deleted: Bool
        public var verdict: SurveySegments.Verdict
        /// 中点离这遍最近真值点（起点 / 长按修正）的路程（m）
        public var driftM: Double?
        public var vectorReferenceEligible: Bool? = nil
    }

    public struct Session: Codable {
        public var name: String
        /// 质量筛选的结果（整遍不用时 false + 原因）
        public var kept: Bool
        public var reason: String?
    }

    public struct Thresholds: Codable {
        public var cellCm: Double
        public var minRefWeight: Double
        public var minOverlapM: Double
        public var greenUT: Double
        public var yellowUT: Double
        /// 「能不能验证」的试挪距离（cm）和残差至少要涨多少（µT），见 SurveySegments.ConsistencyConfig
        public var probeCm: Double? = nil
        public var minContrastUT: Double? = nil
        public var vector: SurveySegments.VectorConfig? = nil
    }

    public var version = 1
    public var mapId: String
    public var builtMs: Int64
    public var thresholds: Thresholds
    public var sessions: [Session]
    public var segments: [Segment]
    /// 各色段数
    public var counts: [String: Int]
    /// When present, rows with three extra columns append map +x, map +y and up in µT.
    public var vectorFrame: String? = nil

    /// - rigid: 每遍的自动对齐修正（云端出图结果 ProductionBuild.rigid；全部没过质量筛选时传空）
    /// - quality: 质量筛选结果
    /// - edits: 后台存的手动修改
    public static func build(mapId: String, fusion: MultiSessionFusion, sessions: [SurveySession],
                             rigid allRigid: [SessionRegistration.Rigid?], autoRigid: [SessionRegistration.Rigid?]? = nil,
                             segmentAuto: [String: [SurveySegments.Edit]] = [:],
                             quality qualityReports: [SessionQualityGate.Report],
                             edits: SurveySegments.EditSet?, walkable: WalkableMap? = nil,
                             split: SurveySegments.SplitConfig = .init(),
                             consistency: SurveySegments.ConsistencyConfig = .init(),
                             samePlaceBiases: [Int: (Double, Double, Double)] = [:]) -> SurveySegmentExport {
        // 原始位置（不套任何修正，删掉的段也要）
        var rawSessions = sessions
        for (k, bias) in samePlaceBiases where rawSessions.indices.contains(k) {
            rawSessions[k].samePlaceBias = bias
        }
        let raw = fusion.fuse(rawSessions, includeVectorFrames: true)
        let quality = Dictionary(qualityReports.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var segs: [Segment] = []
        var pieces: [SurveySegments.Piece] = []
        for (k, s) in sessions.enumerated() {
            let ed = edits?.session(s.name)
            let rigid = k < allRigid.count ? allRigid[k] : nil
            func tr(_ r: SessionRegistration.Rigid?) -> Transform? {
                r.flatMap { $0.isIdentity ? nil : Transform(dx: $0.dx, dy: $0.dy, rotDeg: $0.rotDeg, pivotX: $0.pivotX, pivotY: $0.pivotY) }
            }
            let cur = tr(rigid)
            let auto = autoRigid.map { k < $0.count ? tr($0[k]) : nil } ?? cur
            let samples = raw.samples[k]
            let spans = SurveySegments.split(raw.tracks[k], config: split)
            let sampledSpans = spans.enumerated().map { i, sp in
                let last = i == spans.count - 1
                let mine = samples.filter { $0.tMs >= sp.t0Ms && ($0.tMs < sp.t1Ms || (last && $0.tMs <= sp.t1Ms)) }
                return SurveySegments.thin(mine, position: { $0.p })
            }
            let vectors = SurveyMagneticVectors.build(s, report: raw.reports[k], times: sampledSpans.flatMap { $0.map(\.tMs) })
            let referenceEligible = quality[s.name].map { $0.kept && $0.droppedSpans.isEmpty } ?? true
            // 离最近真值点（起点 / 途中长按修正）的路程：沿原始轨迹累积
            let truth = s.anchors.filter { $0.kind == "start" || $0.kind == "reanchor" }.map(\.tMs).sorted()
            let track = raw.tracks[k]
            var cum: [Double] = [0]
            for i in track.indices.dropFirst() { let d = track[i].p.distance(to: track[i - 1].p); cum.append(cum.last! + (d < 300 ? d : 0)) }
            func pathAt(_ t: Int64) -> Double? {
                guard let i = track.lastIndex(where: { $0.tMs <= t }) ?? (track.isEmpty ? nil : 0) else { return nil }
                return cum[i]
            }
            func drift(_ t: Int64) -> Double? {
                guard let a = truth.last(where: { $0 <= t }) ?? truth.first, let pa = pathAt(a), let pt = pathAt(t) else { return nil }
                return max(0, pt - pa) / 100
            }
            for (i, sp) in spans.enumerated() {
                let th = sampledSpans[i]
                guard th.count >= 2 else { continue }
                let mid = sp.t0Ms + (sp.t1Ms - sp.t0Ms) / 2
                let pin = ed?.pinned(mid)
                let deleted = ed?.deleted(mid) ?? false
                let editT = pin.map { Transform(dx: $0.dx, dy: $0.dy, rotDeg: $0.rotDeg, pivotX: $0.pivotX, pivotY: $0.pivotY) }
                let segAuto = segmentAuto[s.name]?.first { $0.contains(mid) }
                let segAutoT = segAuto.map { Transform(dx: $0.dx, dy: $0.dy, rotDeg: $0.rotDeg, pivotX: $0.pivotX, pivotY: $0.pivotY) }
                let current = editT ?? segAutoT ?? cur
                func place(_ p: Point2) -> Point2 {
                    if let e = pin { return e.apply(p) }
                    if let e = segAuto { return e.apply(p) }
                    if let r = rigid, !r.isIdentity { return r.apply(p) }
                    return p
                }
                var rows: [[Double]] = []
                var placedVectors: [SurveySegments.VectorSample] = []
                func roundedUT(_ value: Double) -> Double { (value * 100).rounded() / 100 }
                for a in th {
                    let x = (a.p.x * 10).rounded() / 10, y = (a.p.y * 10).rounded() / 10
                    var row = [x, y, roundedUT(a.f.total), roundedUT(a.f.vertical)]
                    if let b = vectors[a.tMs] {
                        let vector = SurveySegments.MapMagneticVector(x: roundedUT(b.x), y: roundedUT(b.y), up: roundedUT(b.up))
                        row += [vector.x, vector.y, vector.up]
                        placedVectors.append(.init(p: place(Point2(x, y)), field: vector.rotated((current?.rotDeg ?? 0) * .pi / 180)))
                    }
                    rows.append(row)
                }
                let id = "\(s.name)@\(sp.t0Ms)"
                pieces.append(.init(id: id, session: s.name, samples: th.map { (place($0.p), $0.f.total, $0.f.vertical) }, deleted: deleted,
                                driftM: drift(mid), vectors: placedVectors, vectorReferenceEligible: referenceEligible))
                segs.append(Segment(id: id, session: s.name, t0Ms: sp.t0Ms, t1Ms: sp.t1Ms, lengthM: (sp.lengthCm / 10).rounded() / 10,
                                    raw: rows, current: current, edit: editT, auto: segAutoT ?? auto, deleted: deleted,
                                    verdict: .init(grade: .gray, overlapM: 0, residualUT: nil, conflicts: [:], suggestDx: nil, suggestDy: nil, suggestResidualUT: nil),
                                    driftM: drift(mid).map { ($0 * 10).rounded() / 10 },
                                    vectorReferenceEligible: placedVectors.isEmpty ? nil : referenceEligible))
            }
        }
        let verdicts = SurveySegments.consistency(pieces, config: consistency, walkable: walkable.map { w in { w.isWalkable($0) } })
        var counts: [String: Int] = [:]
        for i in segs.indices {
            segs[i].verdict = verdicts[i]
            if !segs[i].deleted {
                counts[verdicts[i].grade.rawValue, default: 0] += 1
                if verdicts[i].flat == true { counts["flat", default: 0] += 1 }   // 灰里「对得上但验证不了」的
            } else { counts["deleted", default: 0] += 1 }
        }
        let ss = sessions.map { s -> Session in
            let q = quality[s.name]
            return Session(name: s.name, kept: q?.kept ?? true, reason: q?.reason)
        }
        let hasVectors = pieces.contains { !$0.vectors.isEmpty }
        return SurveySegmentExport(mapId: mapId, builtMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
                                   thresholds: .init(cellCm: consistency.cellCm, minRefWeight: consistency.minRefWeight,
                                                     minOverlapM: consistency.minOverlapM, greenUT: consistency.greenUT, yellowUT: consistency.yellowUT,
                                                     probeCm: consistency.probeCm, minContrastUT: consistency.minContrastUT,
                                                     vector: hasVectors ? consistency.vector : nil),
                                   sessions: ss, segments: segs, counts: counts,
                                   vectorFrame: hasVectors ? SurveyMagneticVectors.frame : nil)
    }
}
