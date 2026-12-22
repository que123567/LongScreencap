import Cocoa

// 自动滚动 A/B 节奏基准：在真实 Retina 选区（1600×1200）上串联 CaptureSession + StitchSession + AutoScrollPacer，
// 对照旧版固定 180/80 节奏与新版两级自适应节奏在不同页面响应场景下的吞吐量、单步耗时及各阶段拆解。
// 注意：使用合成 32BGRA 像素缓冲，不含 ScreenCaptureKit 采集与 HUD 渲染。

let benchWidth = 1600
let benchHeight = 1200

/// 预生成一张足够高的合成长图（32BGRA 连续内存），基准循环中按偏移零计算拷贝出窗口帧，避免把造图耗时混入渲染延迟。
final class SyntheticDocAtlas: @unchecked Sendable {
    let width: Int
    let totalHeight: Int
    let bytesPerRow: Int
    let storage: UnsafeMutableRawPointer

    init(width: Int, totalHeight: Int) {
        self.width = width
        self.totalHeight = totalHeight
        self.bytesPerRow = width * 4
        let totalBytes = bytesPerRow * totalHeight
        self.storage = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 16)
        let base = storage.assumingMemoryBound(to: UInt8.self)
        // 每行带不同明暗与高频文字状块纹理，确保真实行投票与边缘校验路径完全激活。
        for y in 0..<totalHeight {
            let rowPtr = base + y * bytesPerRow
            let band = (y / 28) % 2 == 0
            let rowSeed = UInt64(y + 1) &* 6364136223846793005
            for x in 0..<width {
                let colSeed = UInt64(x / 6 + 1) &* 1442695040888963407
                var h = rowSeed &+ colSeed
                h ^= h >> 23
                let isInk = (x > 64 && x < width - 64) && ((y % 28) >= 6 && (y % 28) <= 20) && ((h & 3) == 0)
                let bg: UInt8 = band ? 248 : 242
                let b: UInt8 = isInk ? UInt8(30 + (h & 63)) : bg
                let g: UInt8 = isInk ? UInt8(35 + ((h >> 8) & 63)) : bg
                let r: UInt8 = isInk ? UInt8(40 + ((h >> 16) & 63)) : bg
                let p = x * 4
                rowPtr[p] = b
                rowPtr[p + 1] = g
                rowPtr[p + 2] = r
                rowPtr[p + 3] = 255
            }
        }
    }

    deinit {
        storage.deallocate()
    }

    func makeFrame(offset: Int, height: Int) -> CVPixelBuffer {
        let clamped = max(0, min(offset, totalHeight - height))
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result)
        precondition(status == kCVReturnSuccess)
        let buffer = result!
        CVPixelBufferLockBaseAddress(buffer, [])
        let dst = CVPixelBufferGetBaseAddress(buffer)!
        let dstStride = CVPixelBufferGetBytesPerRow(buffer)
        let srcStart = storage.advanced(by: clamped * bytesPerRow)
        if dstStride == bytesPerRow {
            memcpy(dst, srcStart, bytesPerRow * height)
        } else {
            for y in 0..<height {
                memcpy(dst.advanced(by: y * dstStride), srcStart.advanced(by: y * bytesPerRow), bytesPerRow)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}

struct BenchScenario {
    let name: String
    let userFraction: Double
    let steps: Int
    let renderDelayMs: @Sendable (Int) -> UInt64
    let animationFrames: Int
}

struct BenchRunSummary {
    let totalScrollSec: Double
    let appendedPx: Int
    let throughputPxPerSec: Double
    let screensPerSec: Double
    let stepMedianMs: Double
    let stepP95Ms: Double
    let renderMedianMs: Double
    let settleMedianMs: Double
    let postLastMedianMs: Double
    let stitchMedianMs: Double
    let padMedianMs: Double
    let endTier: PaceTier
    let maxTier: PaceTier
    let exactHeightMatch: Bool
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return sorted[idx]
}

func runBench(atlas: SyntheticDocAtlas, scenario: BenchScenario, legacyPace: Bool) -> BenchRunSummary {
    let sem = DispatchSemaphore(value: 0)
    var output: BenchRunSummary?
    Task {
        let session = CaptureSession()
        var stitch = StitchSession()
        var pacer = AutoScrollPacer(scrollFraction: scenario.userFraction, legacyPace: legacyPace)
        var currentOffset = 0
        var maxTier: PaceTier = .initial

        session.receiveFrame(atlas.makeFrame(offset: 0, height: benchHeight))
        let first = try! await session.stableSnapshot()!
        stitch.start(with: first.image, data: first.data)

        var stepDurations: [Double] = []
        var renders: [Double] = []
        var settles: [Double] = []
        var postLasts: [Double] = []
        var stitches: [Double] = []
        var pads: [Double] = []

        let startAllNs = DispatchTime.now().uptimeNanoseconds
        var prevStepEndNs = startAllNs

        for stepIdx in 0..<scenario.steps {
            let padNs = pacer.remainingIntervalNs()
            if padNs > 0 { try! await Task.sleep(nanoseconds: padNs) }
            pads.append(Double(padNs) / 1_000_000.0)

            let dispatch = session.markScrollDispatch()
            pacer.seqBeforeScroll = dispatch.seq
            pacer.scrollSentNs = dispatch.sentNs
            let frac = pacer.nextStepFraction()
            pacer.lastSentFraction = frac
            let moved = Int((Double(benchHeight) * frac).rounded())
            let startOffset = currentOffset
            currentOffset += moved

            let delayMs = scenario.renderDelayMs(stepIdx)
            let animCount = max(1, scenario.animationFrames)
            let prebuilt: [CVPixelBuffer] = (1...animCount).map { f in
                atlas.makeFrame(offset: startOffset + moved * f / animCount, height: benchHeight)
            }
            Task {
                for f in 1...animCount {
                    let tMs = max(1, delayMs * UInt64(f) / UInt64(animCount))
                    let prevMs = f == 1 ? 0 : (delayMs * UInt64(f - 1) / UInt64(animCount))
                    if tMs > prevMs {
                        try? await Task.sleep(nanoseconds: (tMs - prevMs) * 1_000_000)
                    }
                    session.receiveFrame(prebuilt[f - 1])
                }
            }

            try! await Task.sleep(nanoseconds: pacer.postScrollDelayNs(unchanged: 0))
            let hit = try! await session.stableSnapshot(after: pacer.seqBeforeScroll, scrollSentNs: pacer.scrollSentNs)!
            let stitchStartNs = DispatchTime.now().uptimeNanoseconds
            let analysis = StitchSession.analyze(
                reference: stitch.previousData!, data: hit.data, height: hit.image.height,
                wantReverse: true, topInset: stitch.topInset, bottomInset: stitch.bottomInset,
                anchorSnapshot: [], currentOffset: stitch.currentOffset, allowAnchorRecovery: false
            )
            let outcome = stitch.apply(analysis, image: hit.image, data: hit.data, allowRollback: true)
            let stitchEndNs = DispatchTime.now().uptimeNanoseconds

            let stitchMs = Double(stitchEndNs &- stitchStartNs) / 1_000_000.0
            let activeMs = Double(stitchEndNs &- dispatch.sentNs) / 1_000_000.0
            let stepWallMs = Double(stitchEndNs &- prevStepEndNs) / 1_000_000.0
            prevStepEndNs = stitchEndNs

            if case .appended(let d, let top, let bottom) = outcome {
                pacer.calibrateAfterForwardStep(
                    shift: d, viewportHeight: hit.image.height,
                    topInset: stitch.topInset, bottomInset: stitch.bottomInset,
                    topOverlay: top, bottomOverlay: bottom,
                    userFraction: scenario.userFraction, wasRecovering: false,
                    receivedNewFrame: hit.metrics.receivedNewFrame,
                    unambiguousForward: true,
                    activeStepMs: activeMs,
                    pollAttempts: hit.metrics.pollAttempts
                )
                if pacer.tier > maxTier { maxTier = pacer.tier }
            } else {
                fatalError("benchmark step \(stepIdx) failed with \(outcome)")
            }

            stepDurations.append(stepWallMs)
            if let r = hit.metrics.renderMs { renders.append(r) }
            settles.append(hit.metrics.settleMs)
            if let pl = hit.metrics.postLastFrameWaitMs { postLasts.append(pl) }
            stitches.append(stitchMs)
        }

        let totalSec = Double(DispatchTime.now().uptimeNanoseconds &- startAllNs) / 1_000_000_000.0
        let appendedPx = stitch.totalHeight - benchHeight
        output = BenchRunSummary(
            totalScrollSec: totalSec,
            appendedPx: appendedPx,
            throughputPxPerSec: Double(appendedPx) / totalSec,
            screensPerSec: (Double(appendedPx) / Double(benchHeight)) / totalSec,
            stepMedianMs: percentile(stepDurations, 0.5),
            stepP95Ms: percentile(stepDurations, 0.95),
            renderMedianMs: percentile(renders, 0.5),
            settleMedianMs: percentile(settles, 0.5),
            postLastMedianMs: percentile(postLasts, 0.5),
            stitchMedianMs: percentile(stitches, 0.5),
            padMedianMs: percentile(pads, 0.5),
            endTier: pacer.tier,
            maxTier: maxTier,
            exactHeightMatch: stitch.totalHeight == benchHeight + currentOffset
        )
        sem.signal()
    }
    sem.wait()
    return output!
}

let atlas = SyntheticDocAtlas(width: benchWidth, totalHeight: 28_000)

let scenarios: [BenchScenario] = [
    BenchScenario(name: "快静态页(15ms·标准50%)", userFraction: 0.50, steps: 24, renderDelayMs: { _ in 15 }, animationFrames: 1),
    BenchScenario(name: "常规快页(20ms·标准50%)", userFraction: 0.50, steps: 24, renderDelayMs: { _ in 20 }, animationFrames: 1),
    BenchScenario(name: "快静态页(20ms·快速85%)", userFraction: 0.85, steps: 24, renderDelayMs: { _ in 20 }, animationFrames: 1),
    BenchScenario(name: "中速网页(55ms·标准50%)", userFraction: 0.50, steps: 20, renderDelayMs: { _ in 55 }, animationFrames: 1),
    BenchScenario(name: "慢响应页(85ms·标准50%)", userFraction: 0.50, steps: 16, renderDelayMs: { _ in 85 }, animationFrames: 1),
    BenchScenario(name: "波动页面(20→75ms·标准50%)", userFraction: 0.50, steps: 20, renderDelayMs: { $0 < 10 ? 20 : 75 }, animationFrames: 1),
    BenchScenario(name: "平滑动画(3帧55ms·标准50%)", userFraction: 0.50, steps: 18, renderDelayMs: { _ in 55 }, animationFrames: 3),
]

print("Resolution: \(benchWidth)x\(benchHeight) (32BGRA), CPUs: \(ProcessInfo.processInfo.processorCount)")
print("scenario,mode,steps,scroll_s,screens_per_s,throughput_gain,step_p50_ms,step_p95_ms,render_p50_ms,settle_p50_ms,post_last_p50_ms,stitch_p50_ms,pad_p50_ms,end_tier,exact")

for sc in scenarios {
    let old = runBench(atlas: atlas, scenario: sc, legacyPace: true)
    let new = runBench(atlas: atlas, scenario: sc, legacyPace: false)
    let gainPct = (new.throughputPxPerSec / old.throughputPxPerSec - 1.0) * 100.0
    print(String(format: "%@,legacy,%d,%.3f,%.2f,base,%.1f,%.1f,%.1f,%.1f,%.1f,%.2f,%.1f,%@,%@",
                 sc.name, sc.steps, old.totalScrollSec, old.screensPerSec,
                 old.stepMedianMs, old.stepP95Ms, old.renderMedianMs, old.settleMedianMs,
                 old.postLastMedianMs, old.stitchMedianMs, old.padMedianMs, old.endTier.label,
                 old.exactHeightMatch ? "OK" : "FAIL"))
    print(String(format: "%@,v1-tier,%d,%.3f,%.2f,%+.1f%%,%.1f,%.1f,%.1f,%.1f,%.1f,%.2f,%.1f,%@,%@",
                 sc.name, sc.steps, new.totalScrollSec, new.screensPerSec, gainPct,
                 new.stepMedianMs, new.stepP95Ms, new.renderMedianMs, new.settleMedianMs,
                 new.postLastMedianMs, new.stitchMedianMs, new.padMedianMs, new.endTier.label,
                 new.exactHeightMatch ? "OK" : "FAIL"))
    precondition(old.exactHeightMatch && new.exactHeightMatch, "Height mismatch in \(sc.name)")
}
