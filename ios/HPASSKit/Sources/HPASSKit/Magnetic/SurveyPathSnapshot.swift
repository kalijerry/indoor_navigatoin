import Foundation

/// Read-only projection of the offline v1 JSON. Audit geometry is not a drawing instruction.
public struct SurveyPathSnapshot: Decodable {
    public let grid: SurveyPathScreening.Grid
    public let targetCells: Set<Int>
    public let summaries: [SurveyPathScreening.Summary]
    public let nowMs: Int64
    public let maxAgeMs: Int64

    public enum SnapshotError: Error { case unsupportedVersion, wrongGrid }
    private enum CodingKeys: String, CodingKey { case schemaVersion, grid, targetCells, summaries, nowMs, maxAgeMs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .schemaVersion) == 1 else {
            throw SnapshotError.unsupportedVersion
        }
        grid = try values.decode(SurveyPathScreening.Grid.self, forKey: .grid)
        targetCells = try values.decode(Set<Int>.self, forKey: .targetCells)
        summaries = try values.decode([SurveyPathScreening.Summary].self, forKey: .summaries)
        nowMs = try values.decode(Int64.self, forKey: .nowMs)
        maxAgeMs = try values.decode(Int64.self, forKey: .maxAgeMs)
    }

    /// Recompute from the evidence, not the JSON's diagnostic tally. Reject stale snapshots as a whole.
    public func evaluate(for expectedGrid: SurveyPathScreening.Grid) throws -> SurveyPathScreening.Report {
        guard expectedGrid == grid else { throw SnapshotError.wrongGrid }
        return try SurveyPathScreening.evaluate(summaries: summaries, targetCells: targetCells, grid: grid,
                                                nowMs: nowMs, policy: .init(maxAgeMs: maxAgeMs))
    }
}
