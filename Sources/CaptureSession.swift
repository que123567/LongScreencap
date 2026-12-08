import Cocoa
import ScreenCaptureKit
import CoreImage

// One ScreenCaptureKit session per long screenshot; callbacks never request permission.
final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate {
    // 回调在专用队列运行；与主线程共享的帧、错误和缓存均需持锁访问。
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var latestBuffer: CVPixelBuffer?
    private var latestFrameSeq: UInt64 = 0
    private var materializedSeq: UInt64 = 0
    private var latestImage: CGImage?
    private var pending: [CGImage] = []
    private var pendingBytes = 0
    private var buffering = false
    private var lastManualFingerprint: [UInt32]?
    var buffersFrames: Bool {
        get { lock.lock(); defer { lock.unlock() }; return buffering }
        set { lock.lock(); buffering = newValue; if !newValue { lastManualFingerprint = nil }; lock.unlock() }
    }
    // A bounded chronological queue preserves overlap during manual scrolling.
    func nextSnapshot() throws -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        guard !pending.isEmpty else { return nil }
        let image = pending.removeFirst()
        pendingBytes -= image.bytesPerRow * image.height
        return image
    }
    func resetPending() {
        lock.lock(); pending.removeAll(); pendingBytes = 0; lastManualFingerprint = nil; lock.unlock()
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
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "long-screenshot.frames"))
        try await stream.startCapture()
    }
    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        lock.withLock {
            latestBuffer = nil
            latestImage = nil
            pending.removeAll()
            pendingBytes = 0
            lastManualFingerprint = nil
        }
    }
    /// 直接从 CVPixelBuffer 的选区抽样 16×16 网格（仅 1KB），用于手动模式入队前零拷贝跳过静止帧。
    private func sampleFingerprint(_ buffer: CVPixelBuffer) -> [UInt32]? {
        guard !CVPixelBufferIsPlanar(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 32, height >= 32 else { return nil }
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
        guard cw >= 16, ch >= 16 else { return nil }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard bytesPerRow >= maxX * 4 else { return nil }

        let grid = 16
        var fp = [UInt32](repeating: 0, count: grid * grid)
        for gy in 0..<grid {
            let y = minY + (gy * ch + ch / 2) / grid
            let rowPtr = base.advanced(by: y * bytesPerRow)
            for gx in 0..<grid {
                let x = minX + (gx * cw + cw / 2) / grid
                fp[gy * grid + gx] = rowPtr.load(fromByteOffset: x * 4, as: UInt32.self)
            }
        }
        return fp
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
    /// 直接从 CVPixelBuffer 裁剪并导出 8bpc RGBA CGImage，免去整窗读回和二次 CGContext 拷贝。
    private func materialize(_ buffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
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
    private func snapshotWithSequence() throws -> (image: CGImage, seq: UInt64)? {
        let bufferToMaterialize: CVPixelBuffer?
        let seq: UInt64
        lock.lock()
        if let failure {
            lock.unlock()
            throw failure
        }
        seq = latestFrameSeq
        if let cached = latestImage, materializedSeq == seq {
            lock.unlock()
            return (cached, seq)
        }
        bufferToMaterialize = latestBuffer
        lock.unlock()
        guard let buffer = bufferToMaterialize, let image = materialize(buffer) else { return nil }
        lock.lock()
        if latestFrameSeq == seq {
            latestImage = image
            materializedSeq = seq
        }
        lock.unlock()
        return (image, seq)
    }
    func snapshot() throws -> CGImage? {
        try snapshotWithSequence()?.image
    }
    func currentFrameSequence() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return latestFrameSeq
    }
    // 命中帧的采样像素一并返回，采集循环不必为位移计算再采一次。
    // 若传入 afterSequence（滚动前的帧序号），在尚未收到任何新渲染帧前会先多宽限几轮，
    // 避免目标 App 偶发渲染卡顿被误判成“滚到底了”。
    func stableSnapshot(after afterSequence: UInt64? = nil) async throws -> (image: CGImage, data: [UInt8])? {
        var prior: [UInt8]?
        var priorSeq: UInt64 = 0
        var consecutive = 0
        for attempt in 0..<20 {
            try Task.checkCancellation()
            if let hit = try snapshotWithSequence() {
                // 若滚动后尚未收到新帧，前 3 轮（~150ms）继续等待渲染，不急着把旧帧当静止返回。
                if let after = afterSequence, hit.seq == after, attempt < 3 {
                    prior = nil
                    priorSeq = 0
                    consecutive = 0
                    try await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                // 若 SCStream 未输出新帧（窗口完全静止无重绘），直接复用上次采样并视作一致。
                if let existing = prior, hit.seq == priorSeq {
                    consecutive += 1
                    if consecutive >= 2 { return (hit.image, existing) }
                } else {
                    let data = pixels(hit.image)
                    if let existing = prior, framesAgree(existing, data, height: hit.image.height) {
                        consecutive += 1
                    } else {
                        consecutive = 0
                    }
                    if consecutive >= 2 { return (hit.image, data) }
                    prior = data
                    priorSeq = hit.seq
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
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
        lock.lock()
        let needBuffer = buffering
        if !needBuffer {
            // 自动模式：仅零拷贝更新最新 CVPixelBuffer，避免未消费帧白白做 GPU→CPU 读回。
            latestBuffer = buffer
            latestFrameSeq &+= 1
            lock.unlock()
            return
        }
        lock.unlock()

        // 手动模式：先抽样 16×16 指纹跳过静止帧，避免用户停顿/慢滚时 60fps 持续 GPU→CPU 读回占满队列。
        let fp = sampleFingerprint(buffer)
        if let fp {
            lock.lock()
            let isDuplicate = lastManualFingerprint.map { fingerprintsEqual($0, fp) } ?? false
            if isDuplicate {
                lock.unlock()
                return
            }
            lock.unlock()
        }

        // 手动模式：立即裁剪为紧凑选区 CGImage 入队，防止占用 SCStream 的像素缓冲池。
        guard let image = materialize(buffer) else { return }
        lock.lock()
        latestFrameSeq &+= 1
        latestImage = image
        materializedSeq = latestFrameSeq
        latestBuffer = nil
        if buffering {
            lastManualFingerprint = fp
            let cost = image.bytesPerRow * image.height
            // 缓存超限会丢帧；消费方仍须验证重叠，不能盲目追加。
            while !pending.isEmpty && (pendingBytes + cost > 256_000_000 || pending.count >= 64) {
                let removed = pending.removeFirst()
                pendingBytes -= removed.bytesPerRow * removed.height
            }
            pending.append(image); pendingBytes += cost
        }
        lock.unlock()
    }
}

