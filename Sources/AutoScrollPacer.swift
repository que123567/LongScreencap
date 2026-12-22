import Foundation

/// 自动滚动节奏与滚轮倍率自适应控制器，将节奏状态与主采集循环解耦。
struct AutoScrollPacer {
    var recovery: ScrollRecovery
    var lastSentFraction: Double?
    var calibratedGain = false
    var measuredGain = 1.0
    var stableSteps = 0
    var accelLocked = false
    var minInterval: TimeInterval = 0.18
    var postScrollWaitNs: UInt64 = 80_000_000
    var seqBeforeScroll: UInt64?
    var lastScrollTime: Date?

    init(scrollFraction: Double) {
        self.recovery = ScrollRecovery(fraction: scrollFraction)
    }

    mutating func slowDownForRecovery() {
        stableSteps = 0
        minInterval = 0.30
        postScrollWaitNs = 160_000_000
    }

    mutating func calibrateAfterForwardStep(
        shift: Int,
        viewportHeight: Int,
        topInset: Int,
        bottomInset: Int,
        topOverlay: Int,
        bottomOverlay: Int,
        userFraction: Double,
        wasRecovering: Bool
    ) {
        guard let sent = lastSentFraction, sent > 0.05 else { return }
        if wasRecovering {
            stableSteps = 0
            return
        }
        let actualRatio = Double(shift) / Double(viewportHeight)
        let effectiveTop = max(topInset, topOverlay)
        let effectiveBottom = max(bottomInset, max(bottomOverlay, min(viewportHeight / 4, 160)))
        let usableRatio = Double(max(120, viewportHeight - effectiveTop - effectiveBottom)) / Double(viewportHeight)
        let safeCeiling = min(0.75, max(0.35, usableRatio - 0.12))
        if !calibratedGain {
            calibratedGain = true
            measuredGain = max(0.5, actualRatio / sent)
            let desired = min(userFraction, safeCeiling * 0.88)
            let adjusted = min(userFraction, max(0.20, desired / measuredGain))
            recovery.fraction = adjusted
            Log.write(String(format: "calibrated scroll gain=%.2f actual=%.2f -> fraction=%.2f", measuredGain, actualRatio, adjusted))
        } else if actualRatio > safeCeiling {
            stableSteps = 0
            accelLocked = true
            minInterval = 0.30
            postScrollWaitNs = 140_000_000
            measuredGain = max(measuredGain, actualRatio / sent)
            let tighten = max(0.20, recovery.fraction * (safeCeiling * 0.88 / actualRatio))
            recovery.fraction = tighten
            Log.write(String(format: "tightened scroll actual=%.2f > safe=%.2f -> fraction=%.2f (locked 300ms)", actualRatio, safeCeiling, tighten))
        } else {
            stableSteps += 1
            let restoreThreshold = accelLocked ? 4 : 2
            if stableSteps >= restoreThreshold {
                if !accelLocked && minInterval > 0.18 {
                    minInterval = 0.18
                    postScrollWaitNs = 80_000_000
                    Log.write("auto pace restored: interval=0.18s wait=80ms")
                }
                let targetFrac = min(userFraction, max(0.20, (safeCeiling * 0.85) / measuredGain))
                let rampFactor = accelLocked ? 1.18 : 1.25
                if actualRatio < safeCeiling * 0.72 && recovery.fraction + 0.02 < targetFrac {
                    let nextFrac = min(targetFrac, recovery.fraction * rampFactor)
                    recovery.fraction = nextFrac
                    Log.write(String(format: "ramped scroll fraction -> %.2f (actual=%.2f safe=%.2f)", nextFrac, actualRatio, safeCeiling))
                }
                stableSteps = 0
            }
        }
    }

    func canResolvePeriodicForward(matched: Int, reverse: Int, viewportHeight: Int) -> Int? {
        guard calibratedGain, let sent = lastSentFraction, sent > 0.05 else { return nil }
        let expected = Int((Double(viewportHeight) * sent * measuredGain).rounded())
        let tol = max(24, expected / 8)
        if abs(matched - expected) <= tol && reverse > matched {
            return expected
        }
        return nil
    }

    func nextStepFraction() -> Double {
        (!calibratedGain && recovery.fraction > 0.45) ? 0.45 : recovery.fraction
    }

    func postScrollDelayNs(unchanged: Int) -> UInt64 {
        if unchanged > 0 {
            let ladder: [UInt64] = [180_000_000, 280_000_000, 400_000_000, 500_000_000]
            return ladder[min(unchanged - 1, ladder.count - 1)]
        }
        return postScrollWaitNs
    }
}
