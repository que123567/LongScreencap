import Foundation

/// 自动滚动频率档位（仅调整发轮间隔与滚后等待，不改变用户步长上限与固定栏避让）。
enum PaceTier: Int, Equatable, Comparable {
    case initial = 0  // 180 ms / 80 ms
    case fast1 = 1    // 140 ms / 40 ms
    case fast2 = 2    // 120 ms / 30 ms

    static func < (lhs: PaceTier, rhs: PaceTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var minInterval: TimeInterval {
        switch self {
        case .initial: return 0.18
        case .fast1:   return 0.14
        case .fast2:   return 0.12
        }
    }

    var postScrollWaitNs: UInt64 {
        switch self {
        case .initial: return 80_000_000
        case .fast1:   return 40_000_000
        case .fast2:   return 30_000_000
        }
    }

    /// 升入下一档要求单步有效耗时（含 macOS Task.sleep 定时合并余量）不超过该阈值（ms），且配合 pollAttempts <= 3 判定零额外等待。
    var promoteBudgetMs: Double? {
        switch self {
        case .initial: return 185.0
        case .fast1:   return 145.0
        case .fast2:   return nil
        }
    }

    /// 当前档位允许的单步有效耗时上限（ms）；连续 2 步超出（或 pollAttempts >= 5）则逐级退档并封顶防震荡。
    var overBudgetMs: Double {
        switch self {
        case .initial: return 220.0
        case .fast1:   return 165.0
        case .fast2:   return 140.0
        }
    }

    var label: String {
        switch self {
        case .initial: return "initial(180/80)"
        case .fast1:   return "tier1(140/40)"
        case .fast2:   return "tier2(120/30)"
        }
    }
}

/// 自动滚动节奏与滚轮倍率自适应控制器，将节奏状态与主采集循环解耦。
struct AutoScrollPacer {
    /// 隐藏 A/B 开关：`defaults write local.captain.long-screenshot legacyAutoScrollPace -bool true` 可切回旧 180/80 节奏对照。
    static let legacyPaceDefaultsKey = "legacyAutoScrollPace"
    /// 稳妥档（≤ 37.5%）不升档，始终保留原 180/80 节奏。
    static let safePresetCeilingFraction = 0.375
    /// 同一最高水位下允许“失配 → 回退归位/回滚（零净推进）”的最多轮次；
    /// 达到上限立即熔断，彻底杜绝“下滚失配 → 退回原点命中 unchanged → 重置 attempts → 再下滚”的无限循环。
    static let maxStalledRecoveryCycles = 2

    var recovery: ScrollRecovery
    var lastSentFraction: Double?
    var calibratedGain = false
    var measuredGain = 1.0
    var stableSteps = 0
    var accelLocked = false
    var overshootCount = 0
    var overshootRecoverySteps = 0
    var tier: PaceTier = .initial
    var maxTier: PaceTier = .fast2
    var tierQualifiedSteps = 0
    var slowSteps = 0
    var legacyPace: Bool
    var minInterval: TimeInterval = PaceTier.initial.minInterval
    var postScrollWaitNs: UInt64 = PaceTier.initial.postScrollWaitNs
    var seqBeforeScroll: UInt64?
    var scrollSentNs: UInt64?
    var highWaterMarkHeight = 0
    var stalledRecoveryCycles = 0

    init(scrollFraction: Double, legacyPace: Bool = false) {
        self.recovery = ScrollRecovery(fraction: scrollFraction)
        self.legacyPace = legacyPace
        if legacyPace || scrollFraction <= Self.safePresetCeilingFraction {
            self.maxTier = .initial
        }
    }

    /// 推进突破历史最高水位时刷新水位线并清零停滞回退计数。
    mutating func recordHeightProgress(_ totalHeight: Int) {
        if totalHeight > highWaterMarkHeight {
            highWaterMarkHeight = totalHeight
            stalledRecoveryCycles = 0
        }
    }

    /// 自动回退期间落回原点（`.refreshedTail`）或旧位置（`.rolledBack`）且未突破高水位时调用：
    /// 按实际发送步长缩减下一轮步长并累计停滞轮次；返回 `true` 表示已达熔断上限，应停止自动滚屏并转手动。
    mutating func recordRecoveryStall(currentHeight: Int) -> Bool {
        if let sent = lastSentFraction, sent > 0.05 {
            recovery.fraction = min(recovery.fraction, sent)
        }
        recovery.recovered()
        if currentHeight > highWaterMarkHeight {
            highWaterMarkHeight = currentHeight
            stalledRecoveryCycles = 0
            return false
        }
        stalledRecoveryCycles += 1
        return stalledRecoveryCycles >= Self.maxStalledRecoveryCycles
    }

    /// 回退、周期冲突、无位移或尾帧刷新均中断连续合格计数。
    mutating func recordNonForwardStep() {
        tierQualifiedSteps = 0
        overshootRecoverySteps = 0
        slowSteps = 0
    }

    /// 计算本次自动回退的滚轮比例：三次累计略超 1 个步长（0.35 + 0.40 + 0.45 = 1.20×），
    /// 前两次先在正向重叠区试探接续，第 3 次能跨回失配起点略上方完成重对齐或锚点恢复。
    mutating func nextBacktrackStep() -> Double? {
        let baseStep = max(lastSentFraction ?? recovery.fraction, recovery.fraction)
        guard recovery.backtrackFraction() != nil else { return nil }
        let mult: Double
        switch recovery.attempts {
        case 1:  mult = 0.35
        case 2:  mult = 0.40
        default: mult = 0.45
        }
        return min(0.45, max(0.08, baseStep * mult))
    }

    mutating func slowDownForRecovery(capMaxTier: Bool = true) {
        stableSteps = 0
        tierQualifiedSteps = 0
        overshootRecoverySteps = 0
        slowSteps = 0
        if capMaxTier {
            if tier > .initial {
                let lowered = PaceTier(rawValue: tier.rawValue - 1) ?? .initial
                maxTier = min(maxTier, lowered)
            } else if maxTier > .initial {
                maxTier = .initial
            }
        }
        tier = .initial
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
        wasRecovering: Bool,
        receivedNewFrame: Bool = true,
        unambiguousForward: Bool = true,
        activeStepMs: Double? = nil,
        pollAttempts: Int? = nil
    ) {
        guard let sent = lastSentFraction, sent > 0.05 else { return }
        if wasRecovering {
            stableSteps = 0
            recordNonForwardStep()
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
            if !legacyPace, actualRatio <= safeCeiling, receivedNewFrame, unambiguousForward,
               userFraction > Self.safePresetCeilingFraction, tier < maxTier {
                let noExtraPolls = pollAttempts.map { $0 <= 3 } ?? true
                let withinPromoteBudget = activeStepMs.map { stepMs in
                    tier.promoteBudgetMs.map { stepMs <= $0 } ?? true
                } ?? true
                tierQualifiedSteps = (noExtraPolls && withinPromoteBudget) ? 1 : 0
            }
            return
        }
        if actualRatio > safeCeiling {
            overshootCount += 1
            stableSteps = 0
            tierQualifiedSteps = 0
            overshootRecoverySteps = 0
            slowSteps = 0
            tier = .initial
            maxTier = .initial
            accelLocked = true
            minInterval = 0.30
            postScrollWaitNs = 140_000_000
            measuredGain = max(measuredGain, actualRatio / sent)
            let tighten = max(0.20, recovery.fraction * (safeCeiling * 0.88 / actualRatio))
            recovery.fraction = tighten
            Log.write(String(format: "tightened scroll #%d actual=%.2f > safe=%.2f -> fraction=%.2f (locked 300ms)",
                             overshootCount, actualRatio, safeCeiling, tighten))
            return
        }

        let expectedRatio = sent * measuredGain
        let predictionTolerance = max(0.08, expectedRatio * 0.25)
        let matchesPrediction = abs(actualRatio - expectedRatio) <= predictionTolerance
        let isQualified = receivedNewFrame && unambiguousForward && matchesPrediction

        stableSteps += 1
        let restoreThreshold = accelLocked ? 4 : 2
        if stableSteps >= restoreThreshold {
            if !accelLocked && minInterval > tier.minInterval {
                minInterval = tier.minInterval
                postScrollWaitNs = tier.postScrollWaitNs
                Log.write("auto pace restored: tier=\(tier.label)")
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

        if legacyPace { return }

        if accelLocked {
            // 首次过冲连续 4 步合格后试回 180/80（封顶在初始档，不再向上升档）；若二次过冲则本轮保持保守节奏。
            if overshootCount == 1 && isQualified {
                overshootRecoverySteps += 1
                if overshootRecoverySteps >= 4 {
                    accelLocked = false
                    overshootRecoverySteps = 0
                    tier = .initial
                    maxTier = .initial
                    minInterval = PaceTier.initial.minInterval
                    postScrollWaitNs = PaceTier.initial.postScrollWaitNs
                    Log.write("overshoot recovery probe: restored interval=0.18s wait=80ms (capped at initial)")
                }
            } else if !isQualified {
                overshootRecoverySteps = 0
            }
            return
        }

        // 回退减速尚未恢复到当前档位时，不累计升档次数。
        guard minInterval <= tier.minInterval else {
            tierQualifiedSteps = 0
            slowSteps = 0
            return
        }

        let isOverBudgetByTime = activeStepMs.map { $0 > tier.overBudgetMs } ?? false
        let isOverBudgetByPolls = pollAttempts.map { $0 >= 5 } ?? false
        if tier > .initial, isOverBudgetByTime || isOverBudgetByPolls {
            tierQualifiedSteps = 0
            slowSteps += 1
            if slowSteps >= 2 {
                let previous = tier
                let lowered = PaceTier(rawValue: tier.rawValue - 1) ?? .initial
                tier = lowered
                maxTier = min(maxTier, lowered)
                minInterval = lowered.minInterval
                postScrollWaitNs = lowered.postScrollWaitNs
                slowSteps = 0
                Log.write(String(format: "auto pace stepped down: %@ -> %@ (active=%.1fms polls=%d budget=%.0fms, cap=%@)",
                                 previous.label, lowered.label, activeStepMs ?? -1, pollAttempts ?? -1, previous.overBudgetMs, maxTier.label))
            }
            return
        }
        slowSteps = 0

        guard isQualified, userFraction > Self.safePresetCeilingFraction, tier < maxTier else {
            if !isQualified { tierQualifiedSteps = 0 }
            return
        }
        if let polls = pollAttempts, polls > 3 {
            tierQualifiedSteps = 0
            return
        }
        if let stepMs = activeStepMs, let promoteBudget = tier.promoteBudgetMs, stepMs > promoteBudget {
            tierQualifiedSteps = 0
            return
        }
        tierQualifiedSteps += 1
        if tierQualifiedSteps >= 3, let next = PaceTier(rawValue: tier.rawValue + 1), next <= maxTier {
            let previous = tier
            tier = next
            minInterval = next.minInterval
            postScrollWaitNs = next.postScrollWaitNs
            tierQualifiedSteps = 0
            Log.write("auto pace promoted: \(previous.label) -> \(next.label)")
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

    func remainingIntervalNs(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
        guard let sentNs = scrollSentNs else { return 0 }
        let targetNs = UInt64((minInterval * 1_000_000_000.0).rounded())
        let elapsedNs = nowNs >= sentNs ? (nowNs - sentNs) : 0
        return targetNs > elapsedNs ? (targetNs - elapsedNs) : 0
    }

    func postScrollDelayNs(unchanged: Int) -> UInt64 {
        if unchanged > 0 {
            let ladder: [UInt64] = [180_000_000, 280_000_000, 400_000_000, 500_000_000]
            return ladder[min(unchanged - 1, ladder.count - 1)]
        }
        return postScrollWaitNs
    }
}
