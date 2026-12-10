import Foundation

/// 调查员的复采规划，不更新磁场图，也不评判顾客定位。只读无序的会话摘要，不读轨迹或传感器。
public enum SurveyPathScreening {
    /// 格号只在同一张图、同一几何版本和同一栅格下有意义。
    /// gridID 由调用方绑定楼层、坐标系、原点、格宽和行列布局；不能只用格数。
    public struct Grid: Equatable, Decodable {
        public let mapID: String
        public let geometryVersion: Int64
        public let gridID: String

        public init(mapID: String, geometryVersion: Int64, gridID: String) {
            self.mapID = mapID
            self.geometryVersion = geometryVersion
            self.gridID = gridID
        }
    }

    /// 一次真实完成的调查一条，重传沿用 walkID。调用方只提供获准使用的 survey；
    /// 不从定位、盲测、封存或云端累计涂色推断格证据。旧记录的未知值保留 nil。
    public struct Summary: Equatable, Decodable {
        public let walkID: String
        public var grid: Grid?
        public var capturedAtMs: Int64?
        public var score: Int?
        public var normalShare: Double?    // 正常 AR 帧 / 全部 AR 帧；分母为 0 时为 nil
        /// 端上及对应构建均明确接纳才为 true；任一拒收为 false，证据不全为 nil。
        public var kept: Bool?
        public var excluded: Bool?
        /// 剔除坏段、前后扩展段、未对齐段后实际覆盖的格；非插值、非规划线。一趟每格至多一票。
        public var coveredCells: Set<Int>
        /// 有明确替代关系才填写；单纯复走不填。替代只在双方覆盖的格生效。
        public var supersedes: Set<String>

        public init(walkID: String, grid: Grid?, capturedAtMs: Int64?, score: Int?, normalShare: Double?,
                    kept: Bool?, excluded: Bool?, coveredCells: Set<Int>, supersedes: Set<String> = []) {
            self.walkID = walkID
            self.grid = grid
            self.capturedAtMs = capturedAtMs
            self.score = score
            self.normalShare = normalShare
            self.kept = kept
            self.excluded = excluded
            self.coveredCells = coveredCells
            self.supersedes = supersedes
        }
    }

    /// 80 分来自 CollectionQualityMonitor 的“好”等级；0.80 参考其 10 秒窗跟踪告警线。
    /// 用它们筛整趟、以及三趟算充足，都只是待验证的规划门槛。刷新票保留期不是调查有效期。
    public struct Policy {
        public var minimumScore: Int
        public var minimumNormalShare: Double
        public var wellWalks: Int
        public var maxAgeMs: Int64

        public init(minimumScore: Int = 80, minimumNormalShare: Double = 0.80,
                    wellWalks: Int = 3, maxAgeMs: Int64) {
            self.minimumScore = minimumScore
            self.minimumNormalShare = minimumNormalShare
            self.wellWalks = wellWalks
            self.maxAgeMs = maxAgeMs
        }
    }

    public enum Coverage: Equatable { case uncovered, thin, coveredWell }
    public struct Cell: Equatable {
        public let coverage: Coverage
        /// 代表走线在首位；其余合格独立走线仍保留为佐证。顺序不依赖输入顺序。
        public let supportingWalkIDs: [String]
        public var bestWalkID: String? { supportingWalkIDs.first }
    }

    public enum Rejection: Equatable {
        case invalidID, conflictingSummary, notKept, excludedOrUnknown, incompatibleGrid
        case invalidQuality, lowScore, lowNormalShare, invalidTime, expired
    }
    /// 只显示该会话在这些格内的合格片段，而非整条原始轨迹。
    public struct DisplayPath: Equatable {
        public let walkID: String
        public let cellIDs: Set<Int>
    }
    public struct Report: Equatable {
        public let cells: [Int: Cell]          // 当前目标中的全部可走格，包括从未覆盖的
        public let rejected: [String: Rejection]

        /// 按稳定 ID 排序；一条代表线即使赢了多格也只返回一次。
        public var pathsToShow: [DisplayPath] {
            var masks = [String: Set<Int>]()
            for (k, cell) in cells {
                if let id = cell.bestWalkID { masks[id, default: []].insert(k) }
            }
            return masks.map { DisplayPath(walkID: $0.key, cellIDs: $0.value) }
                .sorted { $0.walkID < $1.walkID }
        }
    }
    public enum InputError: Error { case invalidGrid, invalidPolicy, invalidTime, invalidTargetCell }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Candidate {
        let summary: Summary
        let score: Int
        let normalShare: Double
        let time: Int64
    }

    /// 两个时间均为 Unix 毫秒；nowMs 由调用方固定以便复算。年龄等于上限仍有效。
    public static func evaluate(summaries: [Summary], targetCells: Set<Int>, grid: Grid,
                                nowMs: Int64, policy: Policy) throws -> Report {
        guard validID(grid.mapID), validID(grid.gridID), grid.geometryVersion > 0 else { throw InputError.invalidGrid }
        guard nowMs >= 0 else { throw InputError.invalidTime }
        guard targetCells.allSatisfy({ $0 >= 0 }) else { throw InputError.invalidTargetCell }
        guard (0...100).contains(policy.minimumScore), policy.minimumNormalShare.isFinite,
              (0.0...1.0).contains(policy.minimumNormalShare),
              policy.wellWalks >= 2, policy.maxAgeMs >= 0 else { throw InputError.invalidPolicy }

        var rejected = [String: Rejection]()
        var candidates = [Candidate]()
        for (id, copies) in Dictionary(grouping: summaries, by: \.walkID) {
            guard validID(id) else { rejected[id] = .invalidID; continue }
            // 同 ID 只能是同一份摘要的重传；字段矛盾（例如一份标记为排除）时不猜哪份对。
            guard let s = copies.first, copies.dropFirst().allSatisfy({ $0 == s }) else {
                rejected[id] = .conflictingSummary; continue
            }
            guard s.kept == true else { rejected[id] = .notKept; continue }
            guard s.excluded == false else { rejected[id] = .excludedOrUnknown; continue }
            guard s.grid == grid else { rejected[id] = .incompatibleGrid; continue }
            guard let score = s.score, (0...100).contains(score), let share = s.normalShare, share.isFinite,
                  (0.0...1.0).contains(share) else { rejected[id] = .invalidQuality; continue }
            guard score >= policy.minimumScore else { rejected[id] = .lowScore; continue }
            guard share >= policy.minimumNormalShare else { rejected[id] = .lowNormalShare; continue }
            guard let time = s.capturedAtMs, time >= 0, time <= nowMs else { rejected[id] = .invalidTime; continue }
            guard nowMs - time <= policy.maxAgeMs else { rejected[id] = .expired; continue }
            candidates.append(Candidate(summary: s, score: score, normalShare: share, time: time))
        }

        // 质量优先于新鲜度；同分、同 AR 比例、同时间才按稳定 ID 打破平局。
        candidates.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.normalShare != b.normalShare { return a.normalShare > b.normalShare }
            if a.time != b.time { return a.time > b.time }
            return a.summary.walkID < b.summary.walkID
        }
        var byCell = [Int: [Candidate]]()
        for candidate in candidates {
            for k in candidate.summary.coveredCells where targetCells.contains(k) {
                byCell[k, default: []].append(candidate)
            }
        }
        var cells = [Int: Cell]()
        for k in targetCells {
            let visits = byCell[k] ?? []
            // A→B→C 的替代可连续生效；必须是严格更新的合格走线。同刻互指不能互相抹掉。
            var replacedAt = [String: Int64]()
            for visit in visits {
                for old in visit.summary.supersedes {
                    replacedAt[old] = max(replacedAt[old] ?? .min, visit.time)
                }
            }
            let ids = visits.compactMap { visit -> String? in
                let id = visit.summary.walkID
                if let t = replacedAt[id], t > visit.time { return nil }
                return id
            }
            cells[k] = Cell(coverage: ids.isEmpty ? .uncovered : ids.count < policy.wellWalks ? .thin : .coveredWell,
                            supportingWalkIDs: ids)
        }
        return Report(cells: cells, rejected: rejected)
    }
}
