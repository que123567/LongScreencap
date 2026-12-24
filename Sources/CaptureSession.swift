import Cocoa
import ScreenCaptureKit
import CoreImage

/// 自动模式单步稳定快照的单调时钟分段指标（仅记录时间与计数，不保留画面内容）。
struct StableSnapshotMetrics: Equatable {
    let receivedNewFrame: Bool
    let withinScrollGrace: Bool
    /// 从发轮到首个新帧到达的耗时（ms）；无新帧或无发轮基准时为 nil。
    let renderMs: Double?
    /// 从首个新帧到达（或进入判稳）到判稳完成的耗时（ms）。
    let settleMs: Double
    /// 判稳完成时刻距最近一次新帧到达的间隔（ms），用于量化轮询空等损耗。
    let postLastFrameWaitMs: Double?
    /// 本次判稳执行的轮询次数。
    let pollAttempts: Int
    /// 判稳完成时的单调时钟时间戳（ns）。
    let settledAtNs: UInt64

    /// 光标或浮层重绘也会产生新帧。只有正文位移为零时才复查，正常前进无需等满宽限期。
    func needsScrollRecheck(shift: Int?) -> Bool {
        withinScrollGrace && shift == 0
    }
}

private final class TimeoutContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<Bool, Never>

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resumeOnce(_ value: Bool) {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(returning: value)
        }
    }
}

/// 在非结构化任务中执行可能忽略协作取消的异步清理操作；超过 `timeoutNs` 后立即返回 `false`，
/// 避免结构化 `withTaskGroup` 在离开作用域时仍隐式等待挂起的子任务而卡死。
func awaitWithTimeout(timeoutNs: UInt64, operation: @escaping @Sendable () async -> Void) async -> Bool {
    await withCheckedContinuation { continuation in
        let gate = TimeoutContinuationGate(continuation)
        let timerTask = Task.detached {
            try? await Task.sleep(nanoseconds: timeoutNs)
            gate.resumeOnce(false)
        }
        Task.detached {
            await operation()
            timerTask.cancel()
            gate.resumeOnce(true)
        }
    }
}

/// 判断采集流错误是否属于屏幕录制权限拒绝，用于无画面失败时弹出权限引导卡片。
func isScreenCapturePermissionError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == SCStreamErrorDomain {
        return ns.code == SCStreamError.userDeclined.rawValue
    }
    let msg = ns.localizedDescription.lowercased()
    return msg.contains("permission") || msg.contains("declined") || msg.contains("screen recording") || msg.contains("屏幕录制")
}

/// 判断当前是否应持有全局停止热键（Esc / ⌘⇧X）：
/// 仅在采集中、已明确目标应用且目标应用位于前台时持有，避免切去别的应用或目标未知时全局劫持 Esc。
func shouldHoldStopHotkeys(capturing: Bool, targetPID: pid_t?, frontmostPID: pid_t?) -> Bool {
    guard capturing, let targetPID, let frontmostPID else { return false }
    return targetPID == frontmostPID
}

/// 判断当前是否允许执行放弃操作：收尾写盘（stopping）期间禁止放弃，避免与后台封存竞态或误清成果。
func canDiscardCapture(capturing: Bool, stopping: Bool, hasCapture: Bool) -> Bool {
    !stopping && (capturing || hasCapture)
}

/// 生成多段导出的目标文件路径列表（`_01`, `_02`, ...）。
func segmentedExportURLs(baseURL: URL, count: Int, fileExtension: String) -> [URL] {
    guard count > 0 else { return [] }
    let dir = baseURL.deletingLastPathComponent()
    let stem = baseURL.deletingPathExtension().lastPathComponent
    return (1...count).map { idx in
        dir.appendingPathComponent(String(format: "%@_%02d.%@", stem, idx, fileExtension))
    }
}

/// 筛选出目标路径中已存在于磁盘的冲突文件，避免多段保存绕过系统保存面板静默覆写。
func existingFileConflicts(for urls: [URL], fileManager: FileManager = .default) -> [URL] {
    urls.filter { fileManager.fileExists(atPath: $0.path) }
}

/// 校验后台保存完成回调是否仍对应当前截图与编辑版本，避免迟到回调误把新截图标为已保存。
func shouldMarkSaved(saveToken: UInt64, currentToken: UInt64) -> Bool {
    saveToken == currentToken
}

// One ScreenCaptureKit session per long screenshot; callbacks never request permission.
final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    // 回调在专用队列运行；与主线程共享的帧、错误和缓存均需持锁访问。
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var stopped = false
    private var latestBuffer: CVPixelBuffer?
    private var latestFrameSeq: UInt64 = 0
    private var latestFrameUptimeNs: UInt64 = 0
    private var watchedAfterSeq: UInt64?
    private var firstFrameAfterWatchNs: UInt64?
    private var materializedSeq: UInt64 = 0
    private var latestImage: CGImage?
    private var pending: [(sequence: UInt64, image: CGImage)] = []
    private var pendingBytes = 0
    private var buffering = false
    // 指纹相同的最后一帧仍可能包含按钮淡出。只保留一个缓冲，空闲时限频读回。
    private var idleBuffer: CVPixelBuffer?
    private var lastManualRead: TimeInterval = 0
    private var lastManualFingerprint: [UInt32]?
    // 仅在 sampleHandlerQueue 串行访问，避免 60fps 下每帧重复堆分配指纹数组。
    private var fpScratch = [UInt32](repeating: 0, count: 256)
    var buffersFrames: Bool {
        get { lock.lock(); defer { lock.unlock() }; return buffering }
        set {
            lock.withLock {
                // 自动转手动时承接用户接管前最后一帧，即使页面没有再重绘也能拼到当前位置。
                if newValue && !buffering {
                    idleBuffer = latestBuffer
                    latestBuffer = nil
                }
                buffering = newValue
                lastManualFingerprint = nil
            }
        }
    }
    // A bounded chronological queue preserves overlap during manual scrolling.
    func nextSnapshot() throws -> CGImage? {
        let now = ProcessInfo.processInfo.systemUptime
        let next: (CGImage?, CVPixelBuffer?) = try lock.withLock {
            if let failure { throw failure }
            if !pending.isEmpty {
                let image = pending.removeFirst().image
                pendingBytes -= image.bytesPerRow * image.height
                lastManualRead = now
                return (image, nil)
            }
            guard let idleBuffer, !buffering || now - lastManualRead >= 0.18 else { return (nil, nil) }
            self.idleBuffer = nil
            lastManualRead = now
            return (nil, idleBuffer)
        }
        return next.0 ?? next.1.flatMap(materialize)
    }
    // 配置仅在 start 前写入；采集中不得修改。
    var frameRate = 60
    var cropInPoints: CGRect?
    var windowSize = CGSize.zero
    private var failure: Error?
    private var stream: SCStream?
    func start(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws {
        configuration.capturesAudio = false
        if #available(macOS 15.0, *) { configuration.captureMicrophone = false }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(frameRate))
        configuration.queueDepth = 5
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        lock.withLock {
            self.stopped = false
            self.stream = stream
        }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "long-screenshot.frames"))
        try await stream.startCapture()
    }
    /// 立刻停止接收新帧并释放帧缓冲；即使后续 SCStream.stopCapture() 挂起也不会继续占用缓冲池。
    func clearBuffersAndStopReceiving() {
        lock.withLock {
            stopped = true
            latestBuffer = nil
            idleBuffer = nil
            latestImage = nil
            latestFrameUptimeNs = 0
            watchedAfterSeq = nil
            firstFrameAfterWatchNs = nil
            pending.removeAll()
            pendingBytes = 0
            lastManualFingerprint = nil
        }
    }
    func stop() async {
        let activeStream: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            stopped = true
            latestBuffer = nil
            idleBuffer = nil
            latestImage = nil
            latestFrameUptimeNs = 0
            watchedAfterSeq = nil
            firstFrameAfterWatchNs = nil
            pending.removeAll()
            pendingBytes = 0
            lastManualFingerprint = nil
            return s
        }
        if let activeStream { try? await activeStream.stopCapture() }
        clearBuffersAndStopReceiving()
    }
    /// 计算 CVPixelBuffer 中的整数像素裁剪区域。
    private func pixelCropBounds(width: Int, height: Int) -> (minX: Int, minY: Int, width: Int, height: Int)? {
        let cropRect: CGRect
        if let crop = cropInPoints, windowSize.width > 0, windowSize.height > 0 {
            cropRect = capturePixelCrop(crop, window: windowSize, pixels: CGSize(width: width, height: height))
        } else {
            cropRect = CGRect(x: 0, y: 0, width: width, height: height)
        }
        let minX = max(0, Int(cropRect.minX))
        let minY = max(0, Int(cropRect.minY))
        let maxX = min(width, Int(cropRect.maxX))
        let maxY = min(height, Int(cropRect.maxY))
        let cw = maxX - minX
        let ch = maxY - minY
        guard cw > 0, ch > 0 else { return nil }
        return (minX, minY, cw, ch)
    }

    /// 直接从 CVPixelBuffer 的选区抽样 16×16 网格（仅 1KB），写入复用缓冲，用于手动模式入队前零拷贝跳过静止帧。
    private func fillFingerprint(_ buffer: CVPixelBuffer, into fp: inout [UInt32]) -> Bool {
        guard !CVPixelBufferIsPlanar(buffer) else { return false }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 32, height >= 32,
              let bounds = pixelCropBounds(width: width, height: height),
              bounds.width >= 16, bounds.height >= 16 else { return false }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard bytesPerRow >= (bounds.minX + bounds.width) * 4 else { return false }

        let grid = 16
        if fp.count != grid * grid { fp = [UInt32](repeating: 0, count: grid * grid) }
        fp.withUnsafeMutableBufferPointer { dst in
            let out = dst.baseAddress!
            for gy in 0..<grid {
                let y = bounds.minY + (gy * bounds.height + bounds.height / 2) / grid
                let rowPtr = base.advanced(by: y * bytesPerRow)
                let dstRow = out + gy * grid
                for gx in 0..<grid {
                    let x = bounds.minX + (gx * bounds.width + bounds.width / 2) / grid
                    dstRow[gx] = rowPtr.load(fromByteOffset: x * 4, as: UInt32.self)
                }
            }
        }
        return true
    }

    /// 直接从 32BGRA CVPixelBuffer 选区按行抽取 96 列 RGBA 采样数据，与 `pixels(_:)` 比特等价，
    /// 使自动模式稳定检测期间完全跳过 CGImage 分配和 CoreImage/Metal 读回。
    private func samplePixelsFromBuffer(_ buffer: CVPixelBuffer) -> (data: [UInt8], height: Int)? {
        guard !CVPixelBufferIsPlanar(buffer),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard let bounds = pixelCropBounds(width: width, height: height) else { return nil }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard bytesPerRow >= (bounds.minX + bounds.width) * 4 else { return nil }

        let cw = bounds.width
        let ch = bounds.height
        var colOffsets = [Int](repeating: 0, count: sampleWidth)
        for sx in 0..<sampleWidth {
            let x = bounds.minX + min(cw - 1, (sx * cw + cw / 2) / sampleWidth)
            colOffsets[sx] = x * 4
        }

        var data = [UInt8](repeating: 0, count: sampleWidth * ch * 4)
        let srcBase = base.assumingMemoryBound(to: UInt8.self)
        data.withUnsafeMutableBytes { dstRaw in
            let dst32 = dstRaw.bindMemory(to: UInt32.self).baseAddress!
            colOffsets.withUnsafeBufferPointer { offBuf in
                let offs = offBuf.baseAddress!
                for y in 0..<ch {
                    let srcRow = srcBase + (bounds.minY + y) * bytesPerRow
                    let dstRow = dst32 + y * sampleWidth
                    for sx in 0..<sampleWidth {
                        let px = (srcRow + offs[sx]).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
                        // 小端 BGRA [B,G,R,A] -> RGBA [R,G,B,255]
                        dstRow[sx] = 0xFF00_0000 | (px & 0x0000_FF00) | ((px & 0x00FF_0000) >> 16) | ((px & 0x0000_00FF) << 16)
                    }
                }
            }
        }
        return (data, ch)
    }

    private func fingerprintsEqual(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        guard a.count == b.count else { return false }
        var diffSum = 0
        for i in 0..<a.count {
            let pa = a[i]
            let pb = b[i]
            if pa == pb { continue }
            let db = abs(Int(pa & 0xFF) - Int(pb & 0xFF))
            let dg = abs(Int((pa >> 8) & 0xFF) - Int((pb >> 8) & 0xFF))
            let dr = abs(Int((pa >> 16) & 0xFF) - Int((pb >> 16) & 0xFF))
            diffSum += dr + dg + db
            if diffSum > a.count * 2 { return false }
        }
        return true
    }

    /// 直接从 CVPixelBuffer 裁剪并导出 CGImage：
    /// 快速路径对 32BGRA 线性缓冲做纯行级 memcpy（绕过 CoreImage/Metal 同步调度，快 10–20×）；
    /// 非 32BGRA 或 planar 格式自动回退 CoreImage。
    private func materialize(_ buffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }

        if !CVPixelBufferIsPlanar(buffer),
           CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
           let bounds = pixelCropBounds(width: width, height: height),
           CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            if let srcBase = CVPixelBufferGetBaseAddress(buffer) {
                let srcBytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                let dstBytesPerRow = bounds.width * 4
                let totalBytes = dstBytesPerRow * bounds.height
                if srcBytesPerRow >= (bounds.minX + bounds.width) * 4 {
                    let dstBase = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 16)
                    let srcStart = srcBase.advanced(by: bounds.minY * srcBytesPerRow + bounds.minX * 4)
                    if srcBytesPerRow == dstBytesPerRow && bounds.minX == 0 {
                        memcpy(dstBase, srcStart, totalBytes)
                    } else {
                        for y in 0..<bounds.height {
                            memcpy(dstBase.advanced(by: y * dstBytesPerRow),
                                   srcStart.advanced(by: y * srcBytesPerRow),
                                   dstBytesPerRow)
                        }
                    }
                    let cs = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? colorSpace
                    let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
                    if let provider = CGDataProvider(dataInfo: nil, data: dstBase, size: totalBytes, releaseData: { _, ptr, _ in
                        UnsafeMutableRawPointer(mutating: ptr).deallocate()
                    }) {
                        if let cgImage = CGImage(
                            width: bounds.width,
                            height: bounds.height,
                            bitsPerComponent: 8,
                            bitsPerPixel: 32,
                            bytesPerRow: dstBytesPerRow,
                            space: cs,
                            bitmapInfo: bitmapInfo,
                            provider: provider,
                            decode: nil,
                            shouldInterpolate: false,
                            intent: .defaultIntent
                        ) {
                            return cgImage
                        }
                        // provider 已接管 dstBase 释放权，此处不再重复释放。
                    } else {
                        dstBase.deallocate()
                    }
                }
            }
        }

        let input = CIImage(cvPixelBuffer: buffer)
        let targetRect: CGRect
        if let crop = cropInPoints, windowSize.width > 0, windowSize.height > 0 {
            let rect = capturePixelCrop(crop, window: windowSize, pixels: CGSize(width: width, height: height))
            guard rect.width > 0, rect.height > 0 else { return nil }
            // CIImage 原点在左下角，将左上角像素坐标翻转为 CI 坐标。
            targetRect = CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
        } else {
            targetRect = input.extent
        }
        return context.createCGImage(input, from: targetRect, format: .RGBA8, colorSpace: colorSpace)
    }

    private func latestFrameHandle() throws -> (buffer: CVPixelBuffer?, image: CGImage?, seq: UInt64, frameUptimeNs: UInt64, firstNewFrameNs: UInt64?)? {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        let seq = latestFrameSeq
        let frameUptimeNs = latestFrameUptimeNs
        let firstNewNs = firstFrameAfterWatchNs
        if let cached = latestImage, materializedSeq == seq {
            return (nil, cached, seq, frameUptimeNs, firstNewNs)
        }
        guard let buf = latestBuffer else { return nil }
        return (buf, nil, seq, frameUptimeNs, firstNewNs)
    }

    private func materializeIfNeeded(buffer: CVPixelBuffer?, image: CGImage?, seq: UInt64) -> CGImage? {
        if let image { return image }
        guard let buffer, let created = materialize(buffer) else { return nil }
        lock.lock()
        if latestFrameSeq == seq {
            latestImage = created
            materializedSeq = seq
        }
        lock.unlock()
        return created
    }

    private func snapshotWithSequence() throws -> (image: CGImage, seq: UInt64)? {
        guard let handle = try latestFrameHandle(),
              let image = materializeIfNeeded(buffer: handle.buffer, image: handle.image, seq: handle.seq) else {
            return nil
        }
        return (image, handle.seq)
    }
    func snapshot() throws -> CGImage? {
        try snapshotWithSequence()?.image
    }
    func currentFrameSequence() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return latestFrameSeq
    }

    /// 滚轮事件发前调用：锁定当前帧序号并返回单调时钟发轮时间戳，用于准确记录滚后首个新帧到达延迟。
    func markScrollDispatch(at nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (seq: UInt64, sentNs: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let seq = latestFrameSeq
        watchedAfterSeq = seq
        firstFrameAfterWatchNs = nil
        return (seq, nowNs)
    }

    // 命中帧的采样像素与分段耗时一并返回，采集循环不必为位移计算再采一次。
    // 稳定检测期间直接从 CVPixelBuffer 抽 96 列采样，零 CGImage 分配，仅在确认稳定时材质化一次。
    // 若传入 afterSequence（滚动前的帧序号），在尚未收到任何新渲染帧前会先宽限一段渲染窗口：
    // 传入 scrollSentNs 时以发轮时刻为基准（默认 230ms，对应旧 80ms 等待 + 150ms 宽限），
    // 确保缩短滚后等待后不会压缩无新帧宽限或误判到底；未传时沿用 5 轮轮询。
    func stableSnapshot(
        after afterSequence: UInt64? = nil,
        scrollSentNs: UInt64? = nil,
        noFrameGraceNs: UInt64 = 230_000_000,
        pollIntervalNs: UInt64 = 30_000_000
    ) async throws -> (image: CGImage, data: [UInt8], metrics: StableSnapshotMetrics)? {
        var prior: [UInt8]?
        var priorSeq: UInt64 = 0
        var consecutive = 0
        let enteredNs = DispatchTime.now().uptimeNanoseconds
        // 30ms 细粒度轮询：静止画面 2 轮（~60ms）即放行；总上限 32 轮（~960ms）。
        for attempt in 0..<32 {
            try Task.checkCancellation()
            if buffersFrames { return nil } // 用户已接管，改由手动队列按顺序处理
            if let handle = try latestFrameHandle() {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                // 若滚动后尚未收到新帧，在宽限窗口内继续等待渲染，不急着把旧帧当静止返回。
                let withinScrollGrace = scrollSentNs.map { nowNs < $0 &+ noFrameGraceNs }
                if let after = afterSequence, handle.seq == after,
                   withinScrollGrace ?? (attempt < 5) {
                    prior = nil
                    priorSeq = 0
                    consecutive = 0
                    try await Task.sleep(nanoseconds: pollIntervalNs)
                    continue
                }
                func makeMetrics(settledAtNs: UInt64) -> StableSnapshotMetrics {
                    let receivedNew = afterSequence.map { handle.seq != $0 } ?? true
                    let firstNs: UInt64?
                    if receivedNew, afterSequence != nil {
                        firstNs = handle.firstNewFrameNs ?? (handle.frameUptimeNs > 0 ? handle.frameUptimeNs : nil)
                    } else {
                        firstNs = nil
                    }
                    let renderMs: Double?
                    if let sentNs = scrollSentNs, let firstNs {
                        renderMs = firstNs >= sentNs ? Double(firstNs - sentNs) / 1_000_000.0 : 0
                    } else {
                        renderMs = nil
                    }
                    let settleStartNs = firstNs ?? enteredNs
                    let settleMs = settledAtNs >= settleStartNs ? Double(settledAtNs - settleStartNs) / 1_000_000.0 : 0
                    let postLastWaitMs: Double?
                    if receivedNew, handle.frameUptimeNs > 0 {
                        postLastWaitMs = settledAtNs >= handle.frameUptimeNs ? Double(settledAtNs - handle.frameUptimeNs) / 1_000_000.0 : 0
                    } else {
                        postLastWaitMs = nil
                    }
                    return StableSnapshotMetrics(
                        receivedNewFrame: receivedNew,
                        withinScrollGrace: afterSequence != nil && withinScrollGrace == true,
                        renderMs: renderMs,
                        settleMs: settleMs,
                        postLastFrameWaitMs: postLastWaitMs,
                        pollAttempts: attempt + 1,
                        settledAtNs: settledAtNs
                    )
                }
                // 若 SCStream 未输出新帧（窗口完全静止无重绘），直接复用上次采样并视作一致。
                if let existing = prior, handle.seq == priorSeq {
                    consecutive += 1
                    if consecutive >= 2 {
                        if let img = materializeIfNeeded(buffer: handle.buffer, image: handle.image, seq: handle.seq) {
                            let doneNs = DispatchTime.now().uptimeNanoseconds
                            return (img, existing, makeMetrics(settledAtNs: doneNs))
                        }
                    }
                } else {
                    let sampled: (data: [UInt8], height: Int)?
                    var resolvedImage = handle.image
                    if let buf = handle.buffer, resolvedImage == nil,
                       let direct = samplePixelsFromBuffer(buf) {
                        sampled = direct
                    } else if let img = materializeIfNeeded(buffer: handle.buffer, image: resolvedImage, seq: handle.seq) {
                        resolvedImage = img
                        sampled = (pixels(img), img.height)
                    } else {
                        sampled = nil
                    }
                    if let sampled {
                        if let existing = prior, framesAgree(existing, sampled.data, height: sampled.height) {
                            consecutive += 1
                        } else {
                            consecutive = 0
                        }
                        if consecutive >= 2 {
                            if let img = materializeIfNeeded(buffer: handle.buffer, image: resolvedImage, seq: handle.seq) {
                                let doneNs = DispatchTime.now().uptimeNanoseconds
                                return (img, sampled.data, makeMetrics(settledAtNs: doneNs))
                            }
                        }
                        prior = sampled.data
                        priorSeq = handle.seq
                    }
                }
            }
            try await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return nil
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); failure = error; lock.unlock()
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let buffer = sampleBuffer.imageBuffer else { return }
        receiveFrame(buffer)
    }

    // 由采集队列串行调用。回归测试可直接送入像素缓冲，无需请求录屏权限。
    func receiveFrame(_ buffer: CVPixelBuffer, at nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        let needBuffer = buffering
        if !needBuffer {
            // 自动模式：仅零拷贝更新最新 CVPixelBuffer，避免未消费帧白白做 GPU→CPU 读回。
            latestBuffer = buffer
            latestFrameSeq &+= 1
            latestFrameUptimeNs = nowNs
            if let watched = watchedAfterSeq, latestFrameSeq != watched, firstFrameAfterWatchNs == nil {
                firstFrameAfterWatchNs = nowNs
            }
            lock.unlock()
            return
        }
        lock.unlock()

        // 手动模式：先抽样 16×16 指纹跳过静止帧，避免用户停顿/慢滚时 60fps 持续读回占满队列。
        let hasFP = fillFingerprint(buffer, into: &fpScratch)
        if hasFP {
            lock.lock()
            let isDuplicate = lastManualFingerprint.map { fingerprintsEqual($0, fpScratch) } ?? false
            if isDuplicate {
                if buffering { idleBuffer = buffer }
                lock.unlock()
                return
            }
            lock.unlock()
        }

        // 手动模式：立即裁剪为紧凑选区 CGImage 入队，防止占用 SCStream 的像素缓冲池。
        guard let image = materialize(buffer) else { return }
        lock.lock()
        latestFrameSeq &+= 1
        latestFrameUptimeNs = nowNs
        latestImage = image
        materializedSeq = latestFrameSeq
        latestBuffer = nil
        if buffering {
            idleBuffer = nil
            if hasFP {
                lastManualFingerprint = fpScratch
            } else {
                lastManualFingerprint = nil
            }
            let cost = image.bytesPerRow * image.height
            pending.append((latestFrameSeq, image))
            pendingBytes += cost
            // 保留队头衔接帧和最新帧，在最密集处抽稀。反复删除第二帧会让
            // 队头到下一帧的跨度无限增长，即使匀速慢滚也可能失去重叠。
            while pending.count > 1 && (pendingBytes > 384_000_000 || pending.count > 64) {
                var dropIndex = 0, shortest = UInt64.max
                for i in 1..<(pending.count - 1) {
                    let span = pending[i + 1].sequence &- pending[i - 1].sequence
                    if span < shortest { shortest = span; dropIndex = i }
                }
                let removed = pending.remove(at: dropIndex).image
                pendingBytes -= removed.bytesPerRow * removed.height
            }
        }
        lock.unlock()
    }
}

