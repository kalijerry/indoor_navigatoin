import Foundation

/// Camera-free scalar magnetic residual = drifting session bias + spatially correlated
/// map error + observation noise. Each particle carries one state for Bz and one for Bh.
public enum CorrelatedResidualModel {
    private static let logTwoPi = log(2 * Double.pi)

    public struct Parameters: Equatable {
        public let observationSigmaUT: Double
        public let mapErrorSigmaUT: Double
        public let correlationLengthCm: Double
        public let biasVariancePerMeter: Double  // µT² per metre travelled
        public let initialBiasSigmaUT: Double

        /// Starting values for explicit replay experiments. These are not fitted to an office.
        public static let exploratory = Parameters(observationSigmaUT: 3, mapErrorSigmaUT: 3,
                                                   correlationLengthCm: 600, biasVariancePerMeter: 0.25,
                                                   initialBiasSigmaUT: 12)!

        public init?(observationSigmaUT: Double, mapErrorSigmaUT: Double, correlationLengthCm: Double,
                     biasVariancePerMeter: Double, initialBiasSigmaUT: Double) {
            let variance = observationSigmaUT * observationSigmaUT
            let totalVariance = variance + mapErrorSigmaUT * mapErrorSigmaUT + initialBiasSigmaUT * initialBiasSigmaUT
            guard observationSigmaUT > 0, variance > 0, mapErrorSigmaUT >= 0, initialBiasSigmaUT >= 0,
                  totalVariance.isFinite, correlationLengthCm > 0, correlationLengthCm.isFinite,
                  biasVariancePerMeter >= 0, biasVariancePerMeter.isFinite else { return nil }
            self.observationSigmaUT = observationSigmaUT
            self.mapErrorSigmaUT = mapErrorSigmaUT
            self.correlationLengthCm = correlationLengthCm
            self.biasVariancePerMeter = biasVariancePerMeter
            self.initialBiasSigmaUT = initialBiasSigmaUT
        }

        /// Shared by all candidate paths advanced by this distance. Use separate transitions
        /// when their actual travelled distances differ. Zero distance preserves the state.
        public func transition(distanceCm: Double) -> Transition? {
            guard distanceCm >= 0, distanceCm.isFinite else { return nil }
            let rate = distanceCm / correlationLengthCm
            let biasNoise = biasVariancePerMeter * (distanceCm / 100)
            guard biasNoise.isFinite else { return nil }
            // expm1 preserves precision when the distance is small relative to the length scale.
            let mapNoise = mapErrorSigmaUT * mapErrorSigmaUT * -expm1(-2 * rate)
            return Transition(retention: exp(-rate), biasNoise: biasNoise, mapNoise: mapNoise)
        }

        /// E[log p(r)] of the initial zero-mean Gaussian, with no cell-specific information.
        public func expectedInitialLogDensity(trust: Double = 1) -> Double? {
            guard trust > 0, trust <= 1 else { return nil }
            let variance = initialBiasSigmaUT * initialBiasSigmaUT + mapErrorSigmaUT * mapErrorSigmaUT
                + observationSigmaUT * observationSigmaUT / trust
            guard variance.isFinite else { return nil }
            return -0.5 * (CorrelatedResidualModel.logTwoPi + log(variance) + 1)
        }
    }

    public struct Transition {
        fileprivate let retention: Double
        fileprivate let biasNoise: Double
        fileprivate let mapNoise: Double
    }

    /// Five Doubles per feature. Value semantics retain the parent's posterior at resampling.
    public struct State {
        public private(set) var biasMean = 0.0
        private var mapMean = 0.0
        private var biasVariance: Double
        private var crossCovariance = 0.0
        private var mapVariance: Double

        public init(parameters: Parameters) {
            biasVariance = parameters.initialBiasSigmaUT * parameters.initialBiasSigmaUT
            mapVariance = parameters.mapErrorSigmaUT * parameters.mapErrorSigmaUT
        }

        /// Advance even if the particle crosses a cell with no magnetic observation.
        public mutating func predict(_ transition: Transition) {
            let phi = transition.retention
            mapMean *= phi
            biasVariance += transition.biasNoise
            crossCovariance *= phi
            mapVariance = phi * phi * mapVariance + transition.mapNoise
        }

        /// Returns log p(residual | earlier observations), including the variance-dependent
        /// normalizer. Trust scales the measurement precision, so uncertainty affects both
        /// evidence and gain. Invalid measurements leave the posterior untouched.
        public mutating func observe(residual: Double, cellSigmaUT: Double, parameters: Parameters,
                                     trust: Double = 1) -> Double? {
            guard residual.isFinite, cellSigmaUT >= 0, trust > 0, trust <= 1 else { return nil }
            let sensor = parameters.observationSigmaUT
            let noise = (sensor * sensor + cellSigmaUT * cellSigmaUT) / trust
            let biasObs = biasVariance + crossCovariance, mapObs = mapVariance + crossCovariance
            let variance = biasObs + mapObs + noise
            guard variance.isFinite, variance > 0 else { return nil }
            let innovation = residual - (biasMean + mapMean)
            let standardized = innovation / variance.squareRoot()
            let logDensity = -0.5 * (CorrelatedResidualModel.logTwoPi + log(variance) + standardized * standardized)
            guard logDensity.isFinite else { return nil }

            let kb = biasObs / variance, ke = mapObs / variance
            biasMean += kb * innovation
            mapMean += ke * innovation

            // Joseph form P = (I − KH) P (I − KH)ᵀ + K R Kᵀ avoids subtracting two
            // nearly equal variances when a diffuse bias receives its first observation.
            let ab = 1 - kb, ae = 1 - ke
            let bb = ab * biasVariance - kb * crossCovariance
            let be = ab * crossCovariance - kb * mapVariance
            let eb = ae * crossCovariance - ke * biasVariance
            let ee = ae * mapVariance - ke * crossCovariance
            biasVariance = ab * bb - kb * be + kb * kb * noise
            crossCovariance = ae * be - ke * bb + kb * ke * noise
            mapVariance = ae * ee - ke * eb + ke * ke * noise
            return logDensity
        }
    }
}
