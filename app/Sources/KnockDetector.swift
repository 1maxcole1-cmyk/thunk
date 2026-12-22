import Foundation

/// What a knock looked like in its first 30 ms. A knock on the palm rest mostly shakes the
/// laptop up and down; a knock on its left or right edge pushes it sideways (and tips it a
/// little). Every Mac does this a bit differently, so Thunk learns the difference from a few
/// examples of each.
struct KnockFeature {
    /// How the shake was spread across the axes: xx, yy, zz, xy, xz, yz, as shares of the
    /// total. These don't depend on how hard you knocked or which way the first swing went.
    var moments: [Double] = [0, 0, 0, 0, 0, 0]
}

enum KnockSide: String {
    case left
    case right
}

/// Turns raw accelerometer samples (~805 Hz, in g) into knocks.
///
/// How it works:
///  1. Strip gravity with a slow moving average per axis and take the magnitude of what's left.
///  2. A knock is a short spike that rises above a threshold. The threshold comes from the
///     sensitivity setting, but never sits closer than a few times the running noise floor.
///  3. Each spike is followed until it rings out. Spikes that last too long are motion
///     (lifting or moving the laptop) and are thrown away.
///  4. Each spike's first 30 ms is summarized as a `KnockFeature`. If an `edgeModel` is set
///     and says the knock landed on an edge, it fires right away as an edge knock.
///  5. Other knocks within `gap` seconds of each other count as one sequence (1, 2 or 3).
///
/// Not thread-safe. Call everything from the sensor queue.
final class KnockDetector {

    // MARK: Tuning (seconds and g)

    private let gravityAlpha = 0.004      // ~0.3 s time constant
    private let noiseAlpha = 0.002        // ~0.6 s time constant
    private let noiseMultiplier = 5.0     // knocks must clear the noise floor by this much
    private let noiseMin = 0.002
    private let noiseMax = 0.02
    private let envelopeTau = 0.006       // peak-hold so a ringing knock counts as one spike
    private let quietFraction = 0.3       // spike is over when it falls below 30% of its peak
    private let quietSamplesNeeded = 4
    private let maxPulse = 0.15           // anything longer is motion, not a knock
    private let refractory = 0.06
    private let motionHoldoff = 0.25
    private let gap = 0.40                // max time between knocks in one sequence
    private let cooldown = 0.35           // after a sequence fires early, ignore stray knocks
    private let edgeCooldown = 0.3        // after an edge knock, ignore its echoes
    private let burstWindow = 1.5
    private let burstCount = 5
    private let burstLockout = 1.5
    private let levelTau = 0.25           // decay of the display meter
    private let attackWindow = 0.03       // how much of each spike describes its shape
    private let attackTau = 0.011         // earlier samples count more; later ones are mostly ringing

    // MARK: Settings

    /// 0 = needs hard knocks, 1 = light taps.
    var sensitivity = 0.6
    /// Highest knock count that has an action. Reaching it fires immediately, no waiting.
    var maxCount = 3
    /// Return true to ignore spikes right now (for example the user just typed or clicked).
    var isSuppressed: () -> Bool = { false }
    /// When set, knocks it recognizes as edge knocks fire `onEdge` instead of being counted.
    var edgeModel: EdgeModel?

    /// A finished sequence of normal knocks: (number of knocks, strongest spike in g).
    var onKnocks: ((Int, Double) -> Void)?
    /// A knock on the left or right edge: (side, strength in g).
    var onEdge: ((KnockSide, Double) -> Void)?
    /// Every spike, accepted or not: (peak in g, accepted, reason it was ignored, shape).
    var onPulse: ((Double, Bool, String, KnockFeature) -> Void)?

    // MARK: Readouts

    private(set) var threshold = 0.0256
    private(set) var level = 0.0

    // MARK: State

    private var initialized = false
    private var gx = 0.0, gy = 0.0, gz = 0.0
    private var noise = 0.005
    private var envelope = 0.0
    private var lastTime = 0.0
    private var inPulse = false
    private var pulseStart = 0.0
    private var pulsePeak = 0.0
    private var quietCount = 0
    private var ignoreUntil = 0.0
    private var count = 0
    private var groupPeak = 0.0
    private var deadline = 0.0
    private var impulses: [Double] = []
    private var suppressUntil = 0.0
    private var sxx = 0.0, syy = 0.0, szz = 0.0, sxy = 0.0, sxz = 0.0, syz = 0.0

    /// Threshold set by the sensitivity slider: 0.08 g at 0, 0.012 g at 1 (log scale).
    func baseThreshold() -> Double {
        let s = min(max(sensitivity, 0), 1)
        return 0.08 * pow(0.012 / 0.08, s)
    }

    private func currentNoiseMultiplier() -> Double {
        let s = min(max(sensitivity, 0), 1)
        return s <= 0.6 ? noiseMultiplier : noiseMultiplier - (s - 0.6) * 5.0
    }

    func reset() {
        initialized = false
        gx = 0; gy = 0; gz = 0
        noise = 0.005
        envelope = 0
        level = 0
        inPulse = false
        quietCount = 0
        ignoreUntil = 0
        count = 0
        groupPeak = 0
        deadline = 0
        impulses.removeAll()
        suppressUntil = 0
    }

    /// Ignore everything until `time` (seconds of system uptime).
    func suppress(until time: Double) {
        suppressUntil = max(suppressUntil, time)
    }

    func process(time t: Double, x: Double, y: Double, z: Double) {
        if !initialized {
            gx = x; gy = y; gz = z
            lastTime = t
            initialized = true
            return
        }
        var dt = t - lastTime
        if dt <= 0 || dt > 0.5 { dt = 1.0 / 805.0 }
        lastTime = t

        gx += gravityAlpha * (x - gx)
        gy += gravityAlpha * (y - gy)
        gz += gravityAlpha * (z - gz)
        let hx = x - gx, hy = y - gy, hz = z - gz
        let m = (hx * hx + hy * hy + hz * hz).squareRoot()

        envelope = max(m, envelope * exp(-dt / envelopeTau))
        level = max(m, level * exp(-dt / levelTau))
        let thr = max(baseThreshold(), currentNoiseMultiplier() * noise)
        threshold = thr

        if inPulse {
            pulsePeak = max(pulsePeak, m)
            accumulateAttack(t: t, hx: hx, hy: hy, hz: hz)
            if t - pulseStart > maxPulse {
                // Too long to be a knock: the laptop is being moved.
                inPulse = false
                ignoreUntil = t + motionHoldoff
                count = 0
                onPulse?(pulsePeak, false, "motion", currentFeature())
            } else if envelope < max(quietFraction * pulsePeak, 0.5 * thr) {
                quietCount += 1
                if quietCount >= quietSamplesNeeded {
                    inPulse = false
                    ignoreUntil = t + refractory
                    finishPulse(at: t)
                }
            } else {
                quietCount = 0
            }
        } else {
            if m < thr {
                noise += noiseAlpha * (m - noise)
                noise = min(max(noise, noiseMin), noiseMax)
            }
            if m > thr && t >= ignoreUntil {
                inPulse = true
                pulseStart = t
                pulsePeak = m
                quietCount = 0
                sxx = 0; syy = 0; szz = 0; sxy = 0; sxz = 0; syz = 0
                accumulateAttack(t: t, hx: hx, hy: hy, hz: hz)
            }
        }

        if count > 0 && !inPulse && t > deadline {
            emit(at: t, early: false)
        }
    }

    private func accumulateAttack(t: Double, hx: Double, hy: Double, hz: Double) {
        let age = t - pulseStart
        guard age <= attackWindow else { return }
        let w = exp(-age / attackTau)
        sxx += hx * hx * w
        syy += hy * hy * w
        szz += hz * hz * w
        sxy += hx * hy * w
        sxz += hx * hz * w
        syz += hy * hz * w
    }

    private func currentFeature() -> KnockFeature {
        let total = sxx + syy + szz
        guard total > 0 else { return KnockFeature() }
        return KnockFeature(moments: [sxx / total, syy / total, szz / total,
                                      sxy / total, sxz / total, syz / total])
    }

    private func finishPulse(at t: Double) {
        let peak = pulsePeak
        let feature = currentFeature()
        if t < suppressUntil {
            onPulse?(peak, false, "paused", feature)
            return
        }
        if isSuppressed() {
            onPulse?(peak, false, "typing", feature)
            return
        }
        // Lots of spikes in a short window is drumming, music or typing, not a knock.
        impulses.removeAll { t - $0 >= burstWindow }
        impulses.append(t)
        if impulses.count >= burstCount {
            impulses.removeAll()
            count = 0
            suppressUntil = t + burstLockout
            onPulse?(peak, false, "too many", feature)
            return
        }
        onPulse?(peak, true, "", feature)

        if let model = edgeModel, let side = model.edgeSide(of: feature) {
            // Finish any palm-rest sequence first, then fire the edge knock on its own.
            if count > 0 { emit(at: t, early: false) }
            ignoreUntil = max(ignoreUntil, t + edgeCooldown)
            onEdge?(side, peak)
            return
        }

        count += 1
        groupPeak = count == 1 ? peak : max(groupPeak, peak)
        deadline = pulseStart + gap
        if count >= maxCount {
            emit(at: t, early: true)
        }
    }

    private func emit(at t: Double, early: Bool) {
        let knocks = count
        let peak = groupPeak
        count = 0
        groupPeak = 0
        if early {
            ignoreUntil = max(ignoreUntil, t + cooldown)
        }
        onKnocks?(knocks, peak)
    }
}

/// Learns what your palm-rest, left-edge and right-edge knocks look like from a few examples
/// of each, then sorts new knocks by which examples they're closest to. Each axis counts in
/// proportion to how consistent your examples were on it.
struct EdgeModel {
    var palm: [Double]
    var left: [Double]
    var right: [Double]
    var spread: [Double]

    static let examplesPerKind = 4
    /// An edge has to beat the palm rest by this much, so ordinary knocks don't take screenshots.
    static let margin = 1.0

    static func train(palm: [[Double]], left: [[Double]], right: [[Double]]) -> EdgeModel {
        let (palmMean, palmVar) = meanAndVariance(palm)
        let (leftMean, leftVar) = meanAndVariance(left)
        let (rightMean, rightVar) = meanAndVariance(right)
        var pooled = [Double](repeating: 0, count: palmMean.count)
        for i in 0..<pooled.count {
            pooled[i] = (palmVar[i] + leftVar[i] + rightVar[i]) / 3
        }
        let floor = 0.01 + 0.1 * pooled.reduce(0, +) / Double(max(pooled.count, 1))
        return EdgeModel(palm: palmMean, left: leftMean, right: rightMean,
                         spread: pooled.map { $0 + floor })
    }

    func distance(_ moments: [Double], to mean: [Double]) -> Double {
        var total = 0.0
        for i in 0..<min(moments.count, mean.count, spread.count) {
            let d = moments[i] - mean[i]
            total += d * d / spread[i]
        }
        return total
    }

    /// .left or .right for an edge knock, nil for a normal palm-rest knock.
    func edgeSide(of feature: KnockFeature) -> KnockSide? {
        let toPalm = distance(feature.moments, to: palm)
        let toLeft = distance(feature.moments, to: left)
        let toRight = distance(feature.moments, to: right)
        let side: KnockSide = toLeft < toRight ? .left : .right
        let toEdge = min(toLeft, toRight)
        return toEdge + EdgeModel.margin < toPalm ? side : nil
    }

    var stored: [Double] { palm + left + right + spread }

    init(palm: [Double], left: [Double], right: [Double], spread: [Double]) {
        self.palm = palm
        self.left = left
        self.right = right
        self.spread = spread
    }

    init?(stored: [Double]) {
        guard stored.count == 24 else { return nil }
        palm = Array(stored[0..<6])
        left = Array(stored[6..<12])
        right = Array(stored[12..<18])
        spread = Array(stored[18..<24])
    }

    private static func meanAndVariance(_ samples: [[Double]]) -> ([Double], [Double]) {
        let width = samples.first?.count ?? 6
        var mean = [Double](repeating: 0, count: width)
        var variance = [Double](repeating: 0, count: width)
        guard !samples.isEmpty else { return (mean, variance) }
        for sample in samples {
            for i in 0..<width { mean[i] += sample[i] }
        }
        for i in 0..<width { mean[i] /= Double(samples.count) }
        if samples.count > 1 {
            for sample in samples {
                for i in 0..<width { variance[i] += (sample[i] - mean[i]) * (sample[i] - mean[i]) }
            }
            for i in 0..<width { variance[i] /= Double(samples.count - 1) }
        }
        return (mean, variance)
    }
}
