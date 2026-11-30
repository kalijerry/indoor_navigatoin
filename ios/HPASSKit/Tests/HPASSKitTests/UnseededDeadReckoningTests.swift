import Foundation
import XCTest
@testable import HPASSKit

final class UnseededDeadReckoningTests: XCTestCase {
    func testStandaloneReplayNeedsOnlyIMUAndIgnoresMagneticHeading() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        func replay(_ name: String, magnetic: String) throws -> [DeadReckoningDump.Row] {
            let file = folder.appendingPathComponent(name)
            let header = "t_ms,ax,ay,az,gx,gy,gz,mx,my,mz"
            let records = (0..<500).map { i in
                let walking = 9.81 + 3 * sin(Double(i) * 2 * .pi * 2 / 50)
                return "\(1000 + 20 * i),0,0,\(walking),0,0,0,\(magnetic)"
            }
            try ([header] + records).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            return try DeadReckoningDump.runUnseeded(imuCSV: file)
        }

        let east = try replay("east.csv", magnetic: "50,0,0")
        let west = try replay("west.csv", magnetic: "-50,0,0")
        XCTAssertFalse(east.isEmpty)
        XCTAssertGreaterThan(east.last?.stepCount ?? 0, 0)
        XCTAssertEqual(east.map(\.tMs), west.map(\.tMs))
        XCTAssertEqual(east.map(\.headingRad), west.map(\.headingRad))
        XCTAssertEqual(east.map(\.position), west.map(\.position))
        XCTAssertTrue(east.allSatisfy { $0.reference == nil })
    }
}
