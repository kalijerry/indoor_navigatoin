import XCTest
@testable import HPASSKit

final class SurveyVectorConsistencyTests: XCTestCase {
    private typealias Vector = SurveySegments.MapMagneticVector

    private func piece(_ session: String, field: (Int) -> Vector) -> SurveySegments.Piece {
        let vectors = (0..<12).map { i in
            SurveySegments.VectorSample(p: Point2(25 + 50 * Double(i), 25), field: field(i))
        }
        return .init(id: session, session: session, samples: vectors.map { ($0.p, hypot(18, 42), 42) },
                     deleted: false, vectors: vectors)
    }

    func testOppositeHorizontalFieldsDisagreeWithEqualScalarSignals() {
        let a = piece("a") { _ in .init(x: 18, y: 0, up: 42) }
        let b = piece("b") { _ in .init(x: -18, y: 0, up: 42) }
        let verdicts = SurveySegments.consistency([a, b])
        XCTAssertTrue(verdicts.allSatisfy { $0.grade == .gray })
        let check = verdicts[0].vectorCheck
        XCTAssertEqual(check?.status, .disagreement)
        XCTAssertEqual(check?.residualUT, 36)
        XCTAssertEqual(check?.perAxisResidualUT, [36, 0, 0])
        XCTAssertEqual(check?.matchedCells, 12)
        XCTAssertEqual(check?.coverage, 1)
        XCTAssertEqual(check?.pairCount, 1)
    }

    func testDirectionTextureCanVerifyAnOtherwiseFlatField() {
        let a = piece("a") { i in .init(x: 18 * cos(Double(i) * 0.2), y: 18 * sin(Double(i) * 0.2), up: 42) }
        var b = a
        b.id = "b"
        b.session = "b"
        let check = SurveySegments.consistency([a, b])[0].vectorCheck
        XCTAssertEqual(check?.status, .agreement)
        XCTAssertEqual(check?.residualUT, 0)
        XCTAssertGreaterThanOrEqual(check?.contrastUT ?? 0, 0.5)
        let uniform = piece("uniform") { _ in .init(x: 18, y: 0, up: 42) }
        var copy = uniform
        copy.session = "other"
        XCTAssertEqual(SurveySegments.consistency([uniform, copy])[0].vectorCheck?.status, .inconclusive)
    }

    func testOverlapEvidenceExcludesSparseLegacyRejectedDeletedAndSameSessionReferences() {
        let a = piece("a") { _ in .init(x: 18, y: 0, up: 42) }
        var b = piece("b") { _ in .init(x: -18, y: 0, up: 42) }
        var sparse = b
        sparse.vectors = Array(repeating: b.vectors[0], count: 50)
        let sparseCheck = SurveySegments.consistency([a, sparse])[0].vectorCheck
        XCTAssertEqual(sparseCheck?.status, .inconclusive)
        XCTAssertEqual(sparseCheck?.matchedCells, 1)
        XCTAssertEqual(sparseCheck?.pairCount, 0)
        b.vectorReferenceEligible = false
        XCTAssertEqual(SurveySegments.consistency([a, b])[0].vectorCheck?.status, .unavailable)
        b.vectorReferenceEligible = true
        b.deleted = true
        XCTAssertEqual(SurveySegments.consistency([a, b])[0].vectorCheck?.status, .unavailable)
        b.deleted = false
        b.session = "a"
        XCTAssertEqual(SurveySegments.consistency([a, b])[0].vectorCheck?.status, .unavailable)
        b.vectors = []
        XCTAssertNil(SurveySegments.consistency([b])[0].vectorCheck)
    }

    func testInclinedCameraAndBothWorldToMapYawSigns() {
        let c = cos(Double.pi / 4), s = sin(Double.pi / 4)
        let gravity = (x: 9.81 * c, y: 0.0, z: -9.81 * s)
        let magnetic = (45 * c - 6 * s, -10.0, -45 * s - 6 * c)
        let bias = (3.0, -4.0, 5.0)
        let times: [Int64] = (0...60).map { Int64($0) * 20 }
        let poses: [SurveySession.Pose] = times.enumerated().map { i, t in
            let sign = i.isMultiple(of: 2) ? 1.0 : -1.0
            return .init(tMs: t, a: .zero, normal: true,
                         cameraRotation: .init(x: sign * sin(Double.pi / 8), y: 0, z: 0, w: sign * cos(Double.pi / 8)))
        }
        let inputs = times.map { $0 + 10 }.dropLast()
        let imu = inputs.map { t in
            IMUSample(tMs: t, ax: gravity.x, ay: gravity.y, az: gravity.z, gx: 0, gy: 0, gz: 0,
                      mx: 0, my: 0, mz: 0, gravity: gravity)
        }
        let raw = inputs.map { (tMs: $0, v: (magnetic.0 + bias.0, magnetic.1 + bias.1, magnetic.2 + bias.2)) }
        var session = SurveySession(name: "test", imu: imu, raw: raw, poses: poses, anchors: [])
        var report = SurveySessionReport(name: session.name)
        report.bias = bias
        for sign in [-1.0, 1.0] {
            report.sampleVectorFrames = Dictionary(uniqueKeysWithValues: inputs.map { ($0, sign * .pi / 2) })
            let result = SurveyMagneticVectors.build(session, report: report, times: Array(inputs))
            XCTAssertEqual(result.count, inputs.count)
            XCTAssertEqual(result[10]?.x ?? 0, sign * 6, accuracy: 1e-6)
            XCTAssertEqual(result[10]?.y ?? 0, sign * 10, accuracy: 1e-6)
            XCTAssertEqual(result[10]?.up ?? 0, 45, accuracy: 1e-6)
        }
        for i in session.imu.indices { session.imu[i].gravity = (0, 9.81, 0) }
        XCTAssertTrue(SurveyMagneticVectors.build(session, report: report, times: Array(inputs)).isEmpty)
        session.imu = imu
        for i in session.poses.indices { session.poses[i].cameraRotation = nil }
        XCTAssertTrue(SurveyMagneticVectors.build(session, report: report, times: Array(inputs)).isEmpty)
    }
}
