import Foundation

enum SurveyMagneticVectors {
    static let frame = "map-xy-up-v1"
    private typealias CameraRotation = SurveySession.Pose.CameraRotation

    private struct Quaternion {
        var w: Double
        var v: FusionVec3

        init?(_ q: CameraRotation) {
            let v = FusionVec3(q.x, q.y, q.z)
            let norm = (q.w * q.w + v.dot(v)).squareRoot()
            guard norm.isFinite, abs(norm - 1) <= 0.05 else { return nil }
            w = q.w / norm
            self.v = v * (1 / norm)
        }

        private init(w: Double, v: FusionVec3) {
            let norm = (w * w + v.dot(v)).squareRoot()
            self.w = w / norm
            self.v = v * (1 / norm)
        }

        func interpolated(to b: Self, fraction f: Double) -> Self {
            let sign = w * b.w + v.dot(b.v) >= 0 ? 1.0 : -1.0
            return Self(w: w * (1 - f) + b.w * f * sign, v: v * (1 - f) + b.v * (f * sign))
        }

        func apply(_ a: FusionVec3) -> FusionVec3 {
            let cross = v.cross(a) * 2
            return a + cross * w + v.cross(cross)
        }
    }

    // ARKitLogger writes frame.camera.transform. Its fixed landscape-left axes
    // map Core Motion's device coordinates to (-y, x, z).
    // https://developer.apple.com/documentation/arkit/arcamera/transform
    private static func cameraVector(_ device: FusionVec3) -> FusionVec3 {
        FusionVec3(-device.y, device.x, device.z)
    }

    static func build(_ session: SurveySession, report: SurveySessionReport,
                      times: [Int64]) -> [Int64: SurveySegments.MapMagneticVector] {
        guard let bias = report.bias, !report.sampleVectorFrames.isEmpty else { return [:] }
        let poses = session.poses.sorted { $0.tMs < $1.tMs }
        let rotations = poses.map { pose in pose.normal ? pose.cameraRotation.flatMap(Quaternion.init) : nil }
        guard rotations.contains(where: { $0 != nil }) else { return [:] }
        let imu = session.imu.sorted { $0.tMs < $1.tMs }
        let fieldByTime = Dictionary(session.raw.map { ($0.tMs, $0.v) }, uniquingKeysWith: { a, _ in a })
        var gravity: [FusionVec3?] = []
        var lowPass = FusionVec3.zero
        var last: Int64?
        for sample in imu {
            let acc = FusionVec3(sample.ax, sample.ay, sample.az)
            let dt = Double(sample.tMs - (last ?? sample.tMs)) / 1000
            if !acc.norm.isFinite || acc.norm < 6 || acc.norm > 14 {
                lowPass = .zero
            } else if last == nil || dt > 0.1 || lowPass.norm == 0 {
                lowPass = acc
            } else {
                let alpha = FusionMath.lpfAlpha(dt: dt, tau: 0.15)
                lowPass = lowPass * (1 - alpha) + acc * alpha
            }
            last = sample.tMs
            // Survey captures predating gvx/gvy/gvz retain measured accelerometer data.
            if let g = sample.gravity {
                let measured = FusionVec3(g.x, g.y, g.z)
                gravity.append(measured.norm.isFinite && measured.norm > 5 && measured.norm < 15 ? measured.normalized : nil)
            } else {
                gravity.append(lowPass.norm > 6 && lowPass.norm < 14 ? lowPass.normalized : nil)
            }
        }
        guard poses.count >= 2, !imu.isEmpty else { return [:] }
        var pi = 0, mi = 0
        var attempts = 0
        var firstVerified: Int64?, lastVerified: Int64?
        var result: [Int64: SurveySegments.MapMagneticVector] = [:]
        for t in Set(times).sorted() {
            guard let m = fieldByTime[t], let yaw = report.sampleVectorFrames[t], yaw.isFinite else { continue }
            while pi + 1 < poses.count - 1 && poses[pi + 1].tMs < t { pi += 1 }
            let a = poses[pi].tMs, b = poses[pi + 1].tMs
            guard a <= t, t <= b, b > a, b - a <= 80, let qa = rotations[pi], let qb = rotations[pi + 1] else { continue }
            while mi + 1 < imu.count && abs(imu[mi + 1].tMs - t) <= abs(imu[mi].tMs - t) { mi += 1 }
            guard abs(imu[mi].tMs - t) <= 25, let up = gravity[mi] else { continue }
            let corrected = FusionVec3(m.0 - bias.0, m.1 - bias.1, m.2 - bias.2)
            guard HardIronCheck.plausibleUT.contains(corrected.norm) else { continue }
            let q = qa.interpolated(to: qb, fraction: Double(t - a) / Double(b - a))
            attempts += 1
            // Verify the expected up axis within 15° using a separate device measurement.
            guard q.apply(cameraVector(up)).y >= cos(.pi / 12) else { continue }
            let world = q.apply(cameraVector(corrected))
            result[t] = SurveySegments.MapMagneticVector(x: world.x, y: world.z, up: world.y).rotated(yaw)
            firstVerified = firstVerified ?? t
            lastVerified = t
        }
        guard let start = firstVerified, let end = lastVerified, end - start >= 1000, result.count >= 10,
              Double(result.count) >= Double(attempts) * 0.8 else { return [:] }
        return result
    }
}
