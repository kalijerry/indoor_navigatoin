import Foundation

/// 用已检出的步伐评估起步步态，给偏短的惯导步长一次有限补偿。
/// 步频模型是待回放验证的先验。陀螺和重力只用于判断持机姿态是否稳定。
struct StartupStrideAdaptation {
    private static let minIntervalMs = 340.0
    private static let maxIntervalMs = 1150.0
    private static let distanceLimitM = 5.0
    private static let durationLimitMs = 8000.0

    private var firstStepTMs: Int64?
    private var baseDistanceM = 0.0
    private var confirmedGait = false
    private var finished = false
    /// 在确认步边界退出实验插值，避免把起步阶段预推进的距离继续带入基础步长。
    private(set) var usesStartupInterpolation = true

    private var candidate: FusionStepEvent?
    private var previousIntervalMs: Double?
    private var lastSampleTMs: Int64?
    private var lastActivityTMs: Int64?
    private var lastInterruptionTMs: Int64?
    private var poseUp: FusionVec3?

    mutating func observe(tMs: Int64, gyro: FusionVec3, up: FusionVec3, dynamicAccel: Double) {
        defer { lastSampleTMs = tMs }
        // 倾斜门限约 25°；弥补缓慢换持机姿态时瞬时角速度较小的情况。
        let changedPose = poseUp.map { $0.dot(up) < 0.90 } ?? false
        let gap = lastSampleTMs.map { Double(tMs) - Double($0) } ?? 0
        if poseUp == nil || changedPose { poseUp = up }
        let rate = gyro.norm
        if !rate.isFinite || !dynamicAccel.isFinite || rate > 1.8 || changedPose || gap < 0 || gap > 300 {
            interrupt(tMs: tMs)
            return
        }
        if abs(dynamicAccel) >= 0.35 { lastActivityTMs = tMs }
        if let lastStep = candidate, Double(tMs) - Double(lastStep.tMs) > Self.maxIntervalMs {
            clearCadence()
        }
    }

    mutating func interrupt(tMs: Int64) {
        lastInterruptionTMs = tMs
        lastActivityTMs = nil
        clearCadence()
    }

    private mutating func clearCadence() {
        if confirmedGait {
            finished = true
        } else {
            firstStepTMs = nil
        }
        candidate = nil
        previousIntervalMs = nil
    }

    /// 插值前需要两次相容的确认步，且当前样本附近仍有运动证据。
    func allowsInterpolation(tMs: Int64) -> Bool {
        guard let lastStep = candidate, let interval = previousIntervalMs, let activity = lastActivityTMs else {
            return false
        }
        let sinceStepMs = Double(tMs) - Double(lastStep.tMs)
        return sinceStepMs >= 0 && sinceStepMs <= min(Self.maxIntervalMs, interval * 1.2)
            && tMs >= activity && Double(tMs) - Double(activity) <= 160
    }

    mutating func stepLength(for event: FusionStepEvent, moving: Bool, maximumM: Double) -> Double {
        let baseM = event.lengthM
        defer { if finished { usesStartupInterpolation = false } }
        guard !finished else { return baseM }
        // 任何确认步都占用距离预算，持续无法建立步频时也会退出实验内插。
        baseDistanceM += baseM
        if baseDistanceM >= Self.distanceLimitM {
            finished = true
            return baseM
        }

        // 检测器的峰谷差是完整步伐的证据。额外门限只控制补偿和内插，保留原有计步结果。
        let sinceInterruption = lastInterruptionTMs.map { Double(event.tMs) - Double($0) } ?? .infinity
        guard moving, sinceInterruption >= 450, (1.4...18).contains(event.accelRange) else {
            clearCadence()
            return baseM
        }
        guard let lastStep = candidate else {
            startCadence(at: event)
            return baseM
        }
        let interval = Double(event.tMs) - Double(lastStep.tMs)
        let rangeRatio = min(event.accelRange, lastStep.accelRange) / max(event.accelRange, lastStep.accelRange)
        let previousInterval = previousIntervalMs
        let intervalMatches = previousInterval.map { abs(interval - $0) <= 0.25 * max(interval, $0) } ?? true
        guard (Self.minIntervalMs...Self.maxIntervalMs).contains(interval), rangeRatio >= 0.55, intervalMatches else {
            clearCadence()
            if !finished { startCadence(at: event) }
            return baseM
        }
        candidate = event
        previousIntervalMs = interval
        let elapsedMs = Double(event.tMs) - Double(firstStepTMs ?? event.tMs)
        guard let previousInterval else { return baseM }
        confirmedGait = true
        if elapsedMs >= Self.durationLimitMs {
            finished = true
            return baseM
        }

        // 步频先验只补 Weinberg 步长的缺口。单步增量最多 12 cm 或基础步长的 18%。
        let cadenceHz = 2000 / (interval + previousInterval)
        let cadenceLengthM = FusionMath.clamp(0.66 + 0.22 * (cadenceHz - 1.8), 0.48, 0.80)
        let deficitM = max(0, min(cadenceLengthM - baseM, 0.12, 0.18 * baseM, maximumM - baseM))

        // 以步的中点衡量离起步段结束还有多远，最后一段平滑退回基础步长。
        let distanceWeight = (Self.distanceLimitM - baseDistanceM + 0.5 * baseM) / 3.0
        let timeWeight = (Self.durationLimitMs - elapsedMs) / 3000
        let weight = FusionMath.clamp(min(distanceWeight, timeWeight), 0, 1)
        return baseM + deficitM * weight * weight * (3 - 2 * weight)
    }

    private mutating func startCadence(at event: FusionStepEvent) {
        candidate = event
        firstStepTMs = event.tMs
    }
}
