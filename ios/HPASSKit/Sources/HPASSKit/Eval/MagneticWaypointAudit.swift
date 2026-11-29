import Foundation

/// Sensor-only replay for a set of sampled timestamps. Waypoint coordinates
/// are neither accepted here nor used by the live feature extractor.
public enum MagneticWaypointAudit {
    public struct Query: Decodable {
        let id: String
        let directory: String
        let timestampsMs: [Int64]
    }

    public struct Observation: Encodable {
        public let timestampMs: Int64
        public let sampleMs: Int64?
        public let status: String
        public let vertical: Double?
        public let horizontal: Double?
    }

    public struct Result: Encodable {
        public let id: String
        public let observations: [Observation]
    }

    public static func evaluate(_ queries: [Query]) throws -> [Result] {
        try queries.map { query in
            let session = try SurveySessionLoader.load(URL(fileURLWithPath: query.directory), requireAnchors: false,
                                                       sensorOnly: true)
            return .init(id: query.id, observations: observations(session, at: query.timestampsMs))
        }
    }

    static func observations(_ session: SurveySession, at timestamps: [Int64]) -> [Observation] {
        let empty = MagneticFieldMap(widthCm: 100, heightCm: 100, cellCm: 100, cells: [nil], sigmas: [nil])
        let shadow = ShadowLocalizer(field: empty, walkable: nil, useRawMag: true,
                                     configure: { $0.coldStartParticleCount = 10 }, visualOdometry: false)
        shadow.fixedBias = session.appBias.flatMap { bias in
            bias.0.isFinite && bias.1.isFinite && bias.2.isFinite ? bias : nil
        }
        let imu = session.imu.sorted { $0.tMs < $1.tMs }
        let raw = session.raw.sorted { $0.tMs < $1.tMs }
        var i = 0
        var j = 0
        return timestamps.sorted().map { timestamp in
            while i < imu.count || j < raw.count {
                // The blind replay feeds IMU first when timestamps are equal.
                if i < imu.count && (j == raw.count || imu[i].tMs <= raw[j].tMs) {
                    guard imu[i].tMs <= timestamp else { break }
                    shadow.imu(imu[i], useCalibratedBeforeRaw: true)
                    i += 1
                } else {
                    guard raw[j].tMs <= timestamp else { break }
                    shadow.rawMag(tMs: raw[j].tMs, raw[j].v)
                    j += 1
                }
            }
            guard let sample = shadow.latestFeatureSampleMs, let f = shadow.latestFeature else {
                return .init(timestampMs: timestamp, sampleMs: nil, status: "no_feature", vertical: nil, horizontal: nil)
            }
            let (age, overflow) = timestamp.subtractingReportingOverflow(sample)
            guard !overflow, (0...250).contains(age) else {
                return .init(timestampMs: timestamp, sampleMs: sample, status: "stale", vertical: nil, horizontal: nil)
            }
            guard f.vertical.isFinite, f.horizontal.isFinite else {
                return .init(timestampMs: timestamp, sampleMs: sample, status: "invalid", vertical: nil, horizontal: nil)
            }
            return .init(timestampMs: timestamp, sampleMs: sample, status: "available", vertical: f.vertical, horizontal: f.horizontal)
        }
    }
}
