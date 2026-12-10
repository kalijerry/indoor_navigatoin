import Foundation
import XCTest
@testable import HPASSKit

final class SurveyPathSnapshotTests: XCTestCase {
    // Synthetic projection of the generator's v1 envelope. Audit/tally are not screening inputs.
    private let json = #"""
    {"schemaVersion":1,"nowMs":2000,"maxAgeMs":1000,
     "grid":{"mapID":"office","geometryVersion":7,"gridID":"mask-a"},
     "targetCells":[0,1],"summaries":[
       {"walkID":"walk-a","capturedAtMs":1000,"score":80,"normalShare":0.8,"kept":true,"excluded":false,
        "grid":{"mapID":"office","geometryVersion":7,"gridID":"mask-a"},"coveredCells":[0],"supersedes":[]},
       {"walkID":"walk-b","capturedAtMs":1000,"score":95,"normalShare":1,"kept":null,"excluded":null,
        "grid":null,"coveredCells":[],"supersedes":[]}],
     "audit":[],"coverage":{"uncovered":0,"thin":0,"coveredWell":2}}
    """#

    func testRecomputesCoverageFromDecodedEvidence() throws {
        let snap = try JSONDecoder().decode(SurveyPathSnapshot.self, from: Data(json.utf8))
        let report = try snap.evaluate(for: .init(mapID: "office", geometryVersion: 7, gridID: "mask-a"))
        XCTAssertEqual(report.cells[0]?.coverage, .thin)
        XCTAssertEqual(report.cells[1]?.coverage, .uncovered)
        XCTAssertEqual(report.pathsToShow.map(\.walkID), ["walk-a"])
        XCTAssertEqual(report.rejected["walk-b"], .notKept)
        XCTAssertThrowsError(try snap.evaluate(for: .init(mapID: "office", geometryVersion: 7, gridID: "mask-b")))
    }

    func testUnknownVersionAndMissingCellEvidenceCannotBeReadAsEmptyCoverage() {
        for invalid in [json.replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2"#),
                        json.replacingOccurrences(of: #""coveredCells""#, with: #""unknownCells""#)] {
            XCTAssertThrowsError(try JSONDecoder().decode(SurveyPathSnapshot.self, from: Data(invalid.utf8)))
        }
    }
}
