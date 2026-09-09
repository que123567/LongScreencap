import Cocoa
import ScreenCaptureKit
import CoreImage

// One ScreenCaptureKit session per long screenshot; callbacks never request permission.
final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate {
    // 回调在专用队列运行；与主线程共享的帧、错误和缓存均需持锁访问。
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var latest: CGImage?
    private var pending: [CGImage] = []
    private var pendingBytes = 0
    private var buffering = false
    var buffersFrames: Bool {
        get { lock.lock(); defer { lock.unlock() }; return buffering }
        set { lock.lock(); buffering = newValue; lock.unlock() }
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
        lock.lock(); pending.removeAll(); pendingBytes = 0; lock.unlock()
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
        configuration.queueDepth = 3
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "long-screenshot.frames"))
        try await stream.startCapture()
    }
    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
    }
    func snapshot() throws -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return latest
    }
    func stableSnapshot() async throws -> CGImage? {
        var prior: [UInt8]?
        var consecutive = 0
        for _ in 0..<12 {
            try Task.checkCancellation()
            if let image = try snapshot() {
                let data = pixels(image)
                if let prior, framesAgree(prior,data,height:image.height) { consecutive += 1 } else { consecutive = 0 }
                if consecutive >= 2 { return image }
                prior = data
            }
            try await Task.sleep(nanoseconds:100_000_000)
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
        let input = CIImage(cvPixelBuffer: buffer)
        guard let full = context.createCGImage(input, from: input.extent) else { return }
        let image: CGImage
        if let crop = cropInPoints, windowSize.width > 0, windowSize.height > 0 {
            let rect = capturePixelCrop(crop, window:windowSize, pixels:CGSize(width:full.width,height:full.height))
            guard let selected = full.cropping(to:rect),
                  let bitmap = CGContext(data:nil,width:selected.width,height:selected.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            bitmap.interpolationQuality = .none
            bitmap.setShouldAntialias(false)
            bitmap.setBlendMode(.copy)
            bitmap.draw(selected,in:CGRect(x:0,y:0,width:selected.width,height:selected.height))
            guard let snapshot = bitmap.makeImage() else { return }
            image = snapshot
        } else { image = full }
        lock.lock()
        latest = image
        if buffering {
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

