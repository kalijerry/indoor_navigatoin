import Foundation

/// 云端出图的整条磁场建图流水线（hpass-build 和评估 SessionEvaluator.buildMaps 共用同一份代码）：
///
/// 1. 第 1 遍融合：各会话原样对齐（起点 + 贴通道），解整体偏移；
/// 2. 有标签位置表或货架标签时，TagTrajectoryCorrector 把每条轨迹拉向标签锚点；
/// 3. 第 2 遍融合（带修正），SessionQualityGate 按 10 秒一段用标签 / 磁场（和别的会话比）检查，
///    不合格的段丢掉，整体不可信或太短的会话整个不用；
/// 4. 第 3 遍融合：只用合格的会话和合格的段；
/// 5. 分成多个连通分量时（有的会话和主体重叠不够，整体偏移对不齐），磁场图只用主体（分量 0）重新融合，
///    其余会话不进磁场图（它们的蓝牙读数照用）。
///
/// 云端出图（ProductionOptions.cloud）每一步都做。评估默认关掉第 3 步的质量筛选和第 5 步的排除（见 ProductionOptions），
/// 只留全局解偏移 + 标签修正；offMain 仍然列出云端会排除的会话。
extension MultiSessionFusion {
    public struct ProductionOptions {
        /// SessionQualityGate 质量筛选（关掉 = 所有会话、所有段都用）
        public var qualityGate: Bool
        /// 磁场图只用主体连通分量（关掉 = 各分量各自对齐后都留在图里，分量之间不对齐）
        public var mainComponentOnly: Bool
        /// 多遍互相对齐（SessionRegistration）：nil = 自动（没有通道中心线的地图才做；有通道的地图靠贴通道）
        public var registration: Bool?
        /// 每段自动对齐（SegmentRefinement，在多遍整体对齐之后）：nil = 环境变量 HPASS_SEGMENT_REFINE=1 时做（试验中）
        public var segmentRefine: Bool?
        /// Experimental raw magnetometer bias fit from geometrically matched revisits.
        /// nil enables the fit only when HPASS_SAME_PLACE_BIAS=1.
        public var samePlaceBias: Bool?
        public init(qualityGate: Bool = true, mainComponentOnly: Bool = true, registration: Bool? = nil,
                    segmentRefine: Bool? = nil, samePlaceBias: Bool? = nil) {
            self.qualityGate = qualityGate; self.mainComponentOnly = mainComponentOnly; self.registration = registration
            self.segmentRefine = segmentRefine
            self.samePlaceBias = samePlaceBias
        }
        /// hpass-build 出云端地图包用的
        public static let cloud = ProductionOptions()
    }

    public struct ProductionBuild {
        /// 磁场图用的融合结果（只有主体分量的会话；只有一个分量时就是 all）
        public var magnetic: Result
        /// 第 3 遍融合结果：所有合格会话（含和主体连不上的），轨迹给蓝牙指纹、地图朝向用
        public var all: Result
        /// 合格会话在输入里的下标（和 all.tracks / keptBLE 一一对应）
        public var keptIndices: [Int]
        /// 合格会话的蓝牙读数（已按质量筛选去掉不合格的段）
        public var keptBLE: [[BLESample]]
        /// 质量合格但和主体连不上、磁场图没用的会话（不排除时为空）
        public var magExcluded: [String]
        /// 质量合格但不在主体分量里的会话（不管排不排除都列出来；云端出图会把它们排除在磁场图外）
        public var offMain: [String]
        /// 每个会话的质量筛选结果（qualityGate 关掉时为空）
        public var quality: [SessionQualityGate.Report]
        public var corrections: [String: TagTrajectoryCorrector.Stats]
        /// 第 3 遍融合的连通分量数
        public var components: Int { all.components }
        /// 质量筛选用的门（地图自愈并入实时记录时用同一套标准）
        public var gate: SessionQualityGate
        /// 用上的货架标签观测次数
        public var signObservations: Int
        /// 多遍互相对齐的修正（会话名 → 修正；没做对齐时为空）
        public var registration: [String: SessionRegistration.Rigid] = [:]
        /// 每遍实际用的自动对齐修正（和输入一一对应，没做为 nil；有手动摆过的段时只作用在没摆过的部分），看板导出分段用
        public var rigid: [SessionRegistration.Rigid?] = []
        /// 不管手动摆放、整遍自动对齐的结果（看板「复位到自动对齐」用；没有手动摆放时和 rigid 一样）
        public var autoRigid: [SessionRegistration.Rigid?] = []
        /// 每段自动对齐的结果（会话名 → 段修改，作用在原始位置上；没做为空）
        public var segmentAuto: [String: [SurveySegments.Edit]] = [:]
        public var samePlaceBias: SamePlaceBiasCalibration.Report?
        /// Accepted device-frame biases by original input index. Reuse for segment export.
        public var samePlaceBiases: [Int: (Double, Double, Double)] = [:]
    }

    /// 云端出图流水线（见类型说明）。没有合格会话时返回 nil（云端不出图）。
    /// - ble / signs: 和 sessions 一一对应（缺的当空）
    /// - tagPositions: 标签位置表（标签 id → 地图位置）；空 = 没有表
    /// - options: 哪些步骤做（云端 = .cloud，全做）
    public func buildProduction(_ inputSessions: [SurveySession], ble: [[BLESample]], signs: [[SignSample]] = [],
                                tagPositions: [String: Point2] = [:], options: ProductionOptions = .cloud,
                                edits: [String: SurveySegments.SessionEdits] = [:],
                                onAllRejected: (([SessionQualityGate.Report]) -> Void)? = nil) -> ProductionBuild? {
        guard options.samePlaceBias ?? (ProcessInfo.processInfo.environment["HPASS_SAME_PLACE_BIAS"] == "1") else {
            return productionPass(inputSessions, ble: ble, signs: signs, tagPositions: tagPositions,
                                  options: options, edits: edits, onAllRejected: onAllRejected)
        }

        var admission: ProductionAdmission?
        guard var baseline = productionPass(inputSessions, ble: ble, signs: signs, tagPositions: tagPositions,
                                            options: options, edits: edits, onAdmission: { admission = $0 },
                                            onAllRejected: onAllRejected), let admission else { return nil }
        // Keep quality eligibility independent of the candidate bias. Use the same admitted sessions and
        // interval filters for calibration and the resulting map, including in the second production pass.
        let survey = SurveyMapBuilder(widthCm: map.width, heightCm: map.height, crosses: [], cellCm: cellCm)
        let walkable = SessionEvaluator.walkable(map)
        let inputs = admission.indices.enumerated().map { admittedIndex, inputIndex in
            let session = inputSessions[inputIndex]
            let points = survey.biasObservations(session, index: inputIndex, edits: edits[session.name],
                                                 keep: admission.filters[admittedIndex])
            let reference = points.isEmpty ? nil : survey.baselineRawBias(session).map { FusionVec3($0.0, $0.1, $0.2) }
            return SamePlaceBiasCalibration.Input(index: inputIndex, device: session.magneticCalibrationDevice,
                                                   observations: points, baseline: reference)
        }
        let (summary, biases) = SamePlaceBiasCalibration.fit(inputs) { a, b in walkable?.isSegmentClear(from: a, to: b) ?? true }
        baseline.samePlaceBias = summary
        guard !biases.isEmpty else { return baseline }

        var sessions = inputSessions
        let applied = biases.mapValues { ($0.x, $0.y, $0.z) }
        for (index, bias) in applied { sessions[index].samePlaceBias = bias }
        guard var candidate = productionPass(sessions, ble: ble, signs: signs, tagPositions: tagPositions,
                                             options: options, edits: edits, fixedAdmission: admission) else { return nil }
        candidate.samePlaceBias = summary
        candidate.samePlaceBiases = applied
        return candidate
    }

    private struct ProductionAdmission {
        var quality: [SessionQualityGate.Report]
        var filters: [((Int64) -> Bool)?]
        var indices: [Int]
    }

    private func productionPass(_ sessions: [SurveySession], ble: [[BLESample]], signs: [[SignSample]],
                                tagPositions: [String: Point2], options: ProductionOptions,
                                edits: [String: SurveySegments.SessionEdits], fixedAdmission: ProductionAdmission? = nil,
                                onAdmission: ((ProductionAdmission) -> Void)? = nil,
                                onAllRejected: (([SessionQualityGate.Report]) -> Void)? = nil) -> ProductionBuild? {
        let n = sessions.count
        // 采集时质量打分判为差的时段，蓝牙读数也不用（磁场样本在 SurveyMapBuilder.prepare 里丢）
        let bleIn: [[BLESample]] = (0..<n).map { k in
            let b = k < ble.count ? ble[k] : []
            return sessions[k].qualityDrops.isEmpty ? b : b.filter { !sessions[k].qualityDropped($0.tMs) }
        }
        func bleOf(_ k: Int) -> [BLESample] { bleIn[k] }
        // 手动分段修改（看板上拖过 / 删过的段，见 SurveySegments）：每遍融合都套上
        var ed: [SurveySegments.SessionEdits?] = sessions.map { edits[$0.name] }
        // 第 1 遍：各会话原样对齐
        var r1 = fuse(sessions, edits: ed)
        // 多遍互相对齐：按磁场 + 可走区域微调每遍的位置和朝向（见 SessionRegistration），之后每遍融合都套上
        var rigid: [SessionRegistration.Rigid?] = Array(repeating: nil, count: n)
        var autoRigid = rigid
        var segmentAuto: [String: [SurveySegments.Edit]] = [:]
        var registration: [String: SessionRegistration.Rigid] = [:]
        if options.registration ?? map.crosses.isEmpty, n > 0 {
            let reg = SessionRegistration(widthCm: map.width, heightCm: map.height, walkable: SessionEvaluator.walkable(map))
            // pins：手动摆过的段固定不动（当参考），其余部分照常自动对齐
            func solve(_ r: Result, pins: Bool) -> [SessionRegistration.Rigid?] {
                var input: [SessionRegistration.Session] = []
                var owner: [Int] = []
                for (k, ss) in r.samples.enumerated() {
                    let isPinned: (Int64) -> Bool = { t in pins && ed[k]?.pinned(t) != nil }
                    let pinned = ss.filter { isPinned($0.tMs) }
                    let free = ss.filter { !isPinned($0.tMs) }
                    // 路上定过位置的遍（起点之外还有 reanchor）不整体挪，只当参考
                    input.append(.init(name: sessions[k].name, samples: free.map { ($0.p, $0.f, $0.tMs) },
                                       fixed: SessionRegistration.Session.isMultiplyAnchored(sessions[k].anchors))); owner.append(k)
                    if !pinned.isEmpty { input.append(.init(name: sessions[k].name + "#pinned", samples: pinned.map { ($0.p, $0.f, $0.tMs) }, fixed: true)); owner.append(-1) }
                }
                var out: [SessionRegistration.Rigid?] = Array(repeating: nil, count: n)
                for (i, x) in reg.solve(input).enumerated() where owner[i] >= 0 && !x.isIdentity { out[owner[i]] = x }
                return out
            }
            rigid = solve(r1, pins: true)
            // 看板「复位到自动对齐」要知道没手动摆的话自动对齐会放在哪：有摆过的段时另外不带手动位置解一遍（只给看板用）
            if ed.contains(where: { $0?.hasPinned == true }) {
                let delOnly = ed.map { $0.map { SurveySegments.SessionEdits(edits: $0.edits.filter(\.isDeleted)) } }
                autoRigid = solve(fuse(sessions, edits: delOnly), pins: false)
            } else {
                autoRigid = rigid
            }
            for (k, r) in rigid.enumerated() { if let r { registration[sessions[k].name] = r } }
            if !registration.isEmpty { r1 = fuse(sessions, rigid: rigid, edits: ed) }
            // 每段自动对齐：在整遍对齐之后，每段再细调一点（相邻段首尾相接），结果当成「自动摆放」的段修改套上
            if options.segmentRefine ?? (ProcessInfo.processInfo.environment["HPASS_SEGMENT_REFINE"] == "1") {
                var pieces: [SegmentRefinement.Piece] = []
                for (k, ss) in r1.samples.enumerated() {
                    for sp in SurveySegments.split(r1.tracks[k]) {
                        let mine = ss.filter { $0.tMs >= sp.t0Ms && $0.tMs <= sp.t1Ms }
                        let th = SurveySegments.thin(mine, position: { $0.p })
                        guard th.count >= 2 else { continue }
                        let mid = sp.t0Ms + (sp.t1Ms - sp.t0Ms) / 2
                        pieces.append(.init(session: k, t0Ms: sp.t0Ms, t1Ms: sp.t1Ms, samples: th.map { ($0.p, $0.f.total, $0.f.vertical) },
                                            fixed: ed[k]?.pinned(mid) != nil))
                    }
                }
                let moves = SegmentRefinement(walkable: SessionEvaluator.walkable(map)).solve(pieces)
                var added: [Int: [SurveySegments.Edit]] = [:]
                for (i, pc) in pieces.enumerated() where !pc.fixed && !moves[i].isIdentity {
                    // 原始位置 → 整遍对齐 → 这段的细调，合成一个（转角 + 平移，pivot 0）
                    let r = rigid[pc.session], mv = moves[i]
                    func f(_ p: Point2) -> Point2 { mv.apply(r?.apply(p) ?? p) }
                    let o = f(.zero)
                    added[pc.session, default: []].append(.init(session: sessions[pc.session].name, t0Ms: pc.t0Ms, t1Ms: pc.t1Ms,
                                                                dx: o.x, dy: o.y, rotDeg: (r?.rotDeg ?? 0) + mv.rotDeg))
                    segmentAuto[sessions[pc.session].name, default: []].append(added[pc.session]!.last!)
                }
                if !added.isEmpty {
                    for (k, a) in added { ed[k] = SurveySegments.SessionEdits(edits: (ed[k]?.edits ?? []) + a) }
                    r1 = fuse(sessions, rigid: rigid, edits: ed)
                }
            }
        }
        // 货架标签：每条换成「人应该在那段货架前」的区域
        let shelfSigns = ShelfSigns(map: map, walkable: SessionEvaluator.walkable(map))
        let signObs: [[TagTrajectoryCorrector.SignObservation]] = (0..<n).map { k in
            (k < signs.count ? signs[k] : []).compactMap { x in
                shelfSigns.sign(for: x.text).map { sg in .init(tMs: x.tMs, region: { shelfSigns.nearestValid(sg, to: $0) }) }
            }
        }
        let signDist: [[(tMs: Int64, distanceTo: (Point2) -> Double)]] = (0..<n).map { k in
            (k < signs.count ? signs[k] : []).compactMap { x in
                shelfSigns.sign(for: x.text).map { sg in (x.tMs, { shelfSigns.distance(sg, from: $0) }) }
            }
        }
        let nSigns = signObs.reduce(0) { $0 + $1.count }
        // 标签锚定修正
        var corrections: [((Int64) -> Point2)?] = Array(repeating: nil, count: n)
        var corrStats: [String: TagTrajectoryCorrector.Stats] = [:]
        if (!tagPositions.isEmpty || nSigns > 0) && !map.crosses.isEmpty {
            let corr = TagTrajectoryCorrector(tagPositions: tagPositions)
            for (k, s) in sessions.enumerated() {
                guard let (fn, st) = corr.solve(track: r1.tracks[k], ble: bleOf(k), signs: signObs[k]) else { continue }
                corrections[k] = fn
                corrStats[s.name] = st
            }
        }
        let gate = SessionQualityGate(tagPositions: tagPositions)
        if map.crosses.isEmpty { gate.minPathCm = 500; gate.minGoodSamples = 150 }   // 房间小，走几米就够
        var quality: [SessionQualityGate.Report] = []
        var filters: [((Int64) -> Bool)?] = []
        var keepIdx: [Int] = []
        if let fixedAdmission {
            quality = fixedAdmission.quality
            filters = fixedAdmission.filters
            keepIdx = fixedAdmission.indices
        } else if !options.qualityGate {
            filters = Array(repeating: nil, count: n); keepIdx = Array(0..<n)
        } else {
        // 第 2 遍：带修正对齐，做质量检查
        let r2 = fuse(sessions, corrections: corrections, rigid: rigid, edits: ed)
        for (k, s) in sessions.enumerated() {
            let others = MagneticFieldBuilder(widthCm: map.width, heightCm: map.height, cellCm: cellCm)
            var any = false
            for (j, ss) in r2.samples.enumerated() where j != k { for x in ss { _ = others.add(position: x.p, feature: x.f); any = true } }
            let v = gate.evaluate(name: s.name, track: r2.tracks[k], ble: bleOf(k), mag: r2.samples[k],
                                  others: any ? others.snapshot() : nil, othersBuilder: any ? others : nil,
                                  signs: signDist[k])
            quality.append(v.report)
            if let keep = v.keep { filters.append(keep); keepIdx.append(k) }
        }
        }
        // 全部没过：把各会话的筛选结果交给调用方（云端建图要打印出来，不然只看到「没有合格的会话」）
        guard !keepIdx.isEmpty else { onAllRejected?(quality); return nil }
        onAdmission?(ProductionAdmission(quality: quality, filters: filters, indices: keepIdx))
        // 第 3 遍：只用合格的会话和合格的段
        let kept = keepIdx.map { sessions[$0] }
        let keptCorr = keepIdx.map { corrections[$0] }
        let keptRigid = keepIdx.map { rigid[$0] }
        let keptEd = keepIdx.map { ed[$0] }
        let keptBLE = keepIdx.enumerated().map { j, k in filters[j].map { f in bleOf(k).filter { f($0.tMs) } } ?? bleOf(k) }
        // 没筛、没修正时第 3 遍和第 1 遍一样，直接用
        let r = !options.qualityGate && corrStats.isEmpty ? r1 : fuse(kept, filters: filters, corrections: keptCorr, rigid: keptRigid, edits: keptEd)
        // 和主体连不上的会话：整体偏移对不齐（可能差 10～16 µT），磁场图只用主体（分量 0）
        var rm = r
        let offMain = r.sessions.filter { $0.component != 0 }.map(\.name)
        var excluded: [String] = []
        if r.components > 1 && options.mainComponentOnly {
            let main = r.sessions.indices.filter { r.sessions[$0].component == 0 }
            excluded = offMain
            rm = fuse(main.map { kept[$0] }, filters: main.map { filters[$0] }, corrections: main.map { keptCorr[$0] },
                      rigid: main.map { keptRigid[$0] }, edits: main.map { keptEd[$0] })
        }
        return ProductionBuild(magnetic: rm, all: r, keptIndices: keepIdx, keptBLE: keptBLE, magExcluded: excluded, offMain: offMain,
                               quality: quality, corrections: corrStats, gate: gate, signObservations: nSigns,
                               registration: registration, rigid: rigid, autoRigid: autoRigid, segmentAuto: segmentAuto)
    }
}
