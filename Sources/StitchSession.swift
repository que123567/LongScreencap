import Cocoa

/// 保存少量等距采样帧。位置均为相对截图起点的像素偏移，分段不改变坐标。
struct ScrollAnchorHistory {
    struct Entry {
        let scrollOffset: Int
        let data: [UInt8]
    }

    private var entries: [Entry] = []

    mutating func recordStart(data: [UInt8]) {
        entries = [Entry(scrollOffset: 0, data: data)]
    }

    mutating func recordIfNeeded(scrollOffset: Int, data: [UInt8], viewportHeight: Int) {
        let minSpacing = max(120, viewportHeight * 2 / 5)
        if let last = entries.last, scrollOffset - last.scrollOffset < minSpacing { return }
        entries.append(Entry(scrollOffset: scrollOffset, data: data))
        // 搜索范围与存储上限一致，避免长期保留不会被读取的帧。
        if entries.count > 11 { entries.remove(at: 1) }
    }

    mutating func pruneAfter(scrollOffset: Int) {
        while let last = entries.last, last.scrollOffset > scrollOffset { entries.removeLast() }
    }

    func snapshot() -> [Entry] { entries }

    /// 只向已截取区域恢复。多个锚点给出不同位置时保留原图，等待后续帧。
    static func recover(from entries: [Entry], frame data: [UInt8], height: Int, currentOffset: Int,
                        topInset: Int, bottomInset: Int) -> Int? {
        guard currentOffset > 0 else { return nil }
        var resolved: Int?
        for anchor in entries.reversed() where anchor.scrollOffset < currentOffset {
            let pair = displacementPair(anchor.data, data, height: height, wantReverse: true,
                                        topInset: topInset, bottomInset: bottomInset)
            let shift: Int
            switch (pair.forward, pair.reverse) {
            case (0, 0) where anchor.data == data: shift = 0
            case (let d?, nil): shift = d
            case (nil, let r?): shift = -r
            default: continue
            }
            let target = anchor.scrollOffset + shift
            guard target < currentOffset,
                  anchorMatches(anchor.data, data, height: height, shift: shift,
                                topInset: topInset, bottomInset: bottomInset) else { continue }
            if let resolved, resolved != target { return nil }
            resolved = target
        }
        return resolved.map { currentOffset - $0 }
    }
}

/// 纯逻辑、可独立单测的双向滚动拼接会话：
/// 将相邻匹配、周期剥离、浮层检测、锚点跨屏回退与尾帧刷新收敛为清晰的“后台分析 → 主状态提交”两阶段。
struct StitchSession {
    struct FrameAnalysis {
        let forward: Int?
        let reverse: Int?
        let peeledShift: Int?
        let peelSteps: [(Int, Int)]
        let detectedBottomOverlay: Int
        let detectedTopOverlay: Int
        let recoveredViaAnchor: Bool

        var rollbackDistance: Int? {
            guard forward == nil, let reverse, reverse > 0 else { return nil }
            return reverse
        }
    }

    enum StepOutcome: Equatable {
        case started
        case appended(shift: Int, topOverlay: Int, bottomOverlay: Int)
        case rolledBack(applied: Int, reachedStart: Bool, recoveredViaAnchor: Bool)
        case refreshedTail
        case aboveStart(distance: Int)
        case periodicConflict(forward: Int, reverse: Int)
        case noMatch
    }

    private(set) var assembler = StitchAssembler()
    private(set) var previousData: [UInt8]?
    private(set) var anchors = ScrollAnchorHistory()

    var totalHeight: Int { assembler.totalHeight }
    var isEmpty: Bool { assembler.isEmpty }
    var partCount: Int { assembler.partCount }
    var topInset: Int { assembler.topInset }
    var bottomInset: Int { assembler.bottomInset }
    var currentOffset: Int { assembler.scrollOffset }

    mutating func reset() {
        self = StitchSession()
    }

    mutating func start(with image: CGImage, data: [UInt8]) {
        assembler.start(with: image)
        previousData = data
        anchors.recordStart(data: data)
    }

    /// 线程安全的纯分析函数，可在后台并发队列调用，不触碰可变状态。
    static func analyze(
        reference: [UInt8],
        data: [UInt8],
        height: Int,
        wantReverse: Bool,
        topInset: Int,
        bottomInset: Int,
        anchorSnapshot: [ScrollAnchorHistory.Entry],
        currentOffset: Int,
        allowAnchorRecovery: Bool
    ) -> FrameAnalysis {
        let pair = displacementPairDetailed(reference, data, height: height, wantReverse: wantReverse, topInset: topInset, bottomInset: bottomInset)
        let activeCols = pair.activeColumns ?? defaultSampleColumns
        var effective = pair.forward
        var steps: [(Int, Int)] = []
        let hasReverseConflict = (pair.reverse ?? 0) > 0
        if !pair.confirmedByRows, !hasReverseConflict, let m = effective, m >= 12 {
            var d = m, peels = 0
            while peels < 3 {
                let delta = repeatedTailLength(data, reference, height: height, shift: d, topInset: topInset, bottomInset: bottomInset, cols: activeCols)
                if delta == 0 { break }
                steps.append((delta, d))
                d -= delta
                peels += 1
                if d < 1 { break }
            }
            effective = d >= 1 ? d : nil
        }

        let overlay: Int
        let topOverlay: Int
        if !hasReverseConflict, let d = effective, d > 0 {
            overlay = detectBottomOverlay(reference, data, height: height, shift: d, cols: activeCols)
            topOverlay = detectTopOverlay(reference, data, height: height, shift: d, cols: activeCols)
        } else {
            overlay = 0
            topOverlay = 0
        }

        let recovery: Int?
        if allowAnchorRecovery && pair.forward == nil && pair.reverse == nil && !anchorSnapshot.isEmpty {
            recovery = ScrollAnchorHistory.recover(
                from: anchorSnapshot,
                frame: data,
                height: height,
                currentOffset: currentOffset,
                topInset: topInset,
                bottomInset: bottomInset
            )
        } else {
            recovery = nil
        }

        return FrameAnalysis(
            forward: pair.forward,
            reverse: pair.reverse ?? recovery,
            peeledShift: effective,
            peelSteps: steps,
            detectedBottomOverlay: overlay,
            detectedTopOverlay: topOverlay,
            recoveredViaAnchor: recovery != nil
        )
    }

    /// 先完成磁盘读取，再原子提交。读取或裁剪失败时不会前移匹配基准。
    mutating func apply(
        _ analysis: FrameAnalysis, image: CGImage, data: [UInt8], allowRollback: Bool,
        overrideForward: Int? = nil, restoring segment: CGImage? = nil
    ) -> StepOutcome {
        guard previousData != nil else {
            start(with: image, data: data)
            return .started
        }
        if overrideForward == nil, let f = analysis.forward, let r = analysis.reverse, f > 0 && r > 0 {
            return .periodicConflict(forward: f, reverse: r)
        }
        if let amount = analysis.rollbackDistance {
            guard allowRollback else { return .noMatch }
            let available = currentOffset
            guard available > 0 else { return .aboveStart(distance: amount) }
            guard assembler.rewind(to: image, shift: amount, restoring: segment,
                                   viaAnchor: analysis.recoveredViaAnchor),
                  let tail = assembler.tailImage else { return .noMatch }
            let reference = tail === image ? data : pixels(tail)
            previousData = reference
            if currentOffset == 0 {
                anchors.recordStart(data: reference)
            } else {
                anchors.pruneAfter(scrollOffset: currentOffset)
                anchors.recordIfNeeded(scrollOffset: currentOffset, data: reference, viewportHeight: image.height)
            }
            return .rolledBack(applied: available - currentOffset, reachedStart: currentOffset == 0,
                               recoveredViaAnchor: analysis.recoveredViaAnchor)
        }
        guard let d = overrideForward ?? analysis.peeledShift else { return .noMatch }
        if d == 0 {
            guard assembler.refreshTail(image) else { return .noMatch }
            // 不逐帧追随被判为静止的微小变化，避免慢滚累积位移丢失。
            return .refreshedTail
        }
        guard assembler.append(image, shift: d, detectedBottomInset: analysis.detectedBottomOverlay,
                               detectedTopInset: analysis.detectedTopOverlay) else { return .noMatch }
        previousData = data
        anchors.recordIfNeeded(scrollOffset: currentOffset, data: data, viewportHeight: image.height)
        return .appended(shift: d, topOverlay: analysis.detectedTopOverlay, bottomOverlay: analysis.detectedBottomOverlay)
    }

    mutating func sealSegment(maxSearchFromBottom: Int = 300) -> [CGImage]? {
        assembler.sealSegment(maxSearchFromBottom: maxSearchFromBottom)
    }
}
