import Cocoa

// 独立的图像运算与坐标转换，不依赖采集会话或界面，供回归测试直接调用。
// 只缩小横向采样，保留纵向像素精度，使匹配位移可直接用于裁剪。
let sampleWidth = 96
func pixels(_ image: CGImage) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: sampleWidth * image.height * 4)
    data.withUnsafeMutableBytes { buf in
        let ctx = CGContext(data: buf.baseAddress, width: sampleWidth, height: image.height, bitsPerComponent: 8, bytesPerRow: sampleWidth * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: image.height))
    }
    return data
}
func rowError(_ a: [UInt8], _ ay: Int, _ b: [UInt8], _ by: Int) -> Double {
    var sum = 0, count = 0
    for x in stride(from: 4, to: sampleWidth - 4, by: 2) {
        for c in 0..<3 {
            sum += abs(Int(a[(ay * sampleWidth+x)*4+c]) - Int(b[(by * sampleWidth+x)*4+c])); count += 1
        }
    }
    return Double(sum) / Double(count)
}
func rowDetail(_ data: [UInt8], _ y: Int) -> Double {
    var low = 255, high = 0
    for x in 4..<(sampleWidth-4) {
        let value = Int(data[(y*sampleWidth+x)*4])
        low = min(low,value); high = max(high,value)
    }
    return Double(high-low)
}
/// 0 为未变化，nil 为无法可靠匹配；失败时不能跳过缺失内容继续追加。
func displacement(_ old: [UInt8], _ new: [UInt8], height: Int) -> Int? {
    guard height > 32, old.count == new.count, old.count == height*sampleWidth*4 else { return nil }
    let rows = Array(stride(from: 4, to: height-4, by: max(1,height/100)))
    let stationary = rows.map { rowError(old,$0,new,$0) }.reduce(0,+) / Double(rows.count)
    if stationary < 0.6 { return 0 }
    let detailed = (0..<height).map { rowDetail(new,$0) > 12 }
    // Reuse scratch space across candidate shifts. The score and acceptance
    // thresholds stay identical; only temporary allocations are removed.
    var errors: [Double] = []
    errors.reserveCapacity(128)
    func score(_ d: Int, coarse: Bool = false) -> Double {
        errors.removeAll(keepingCapacity:true)
        for row in stride(from:4,to:height-d-4,by:max(1,(height-d)/(coarse ? 12 : 90))) where detailed[row] {
            errors.append(rowError(old,row+d,new,row))
        }
        guard errors.count >= (coarse ? 2 : 8) else { return .infinity }
        errors.sort()
        // Require almost all textured overlap to agree; ignore minor rendering noise.
        let count = max(coarse ? 2 : 8, errors.count * 9 / 10)
        return errors.prefix(count).reduce(0,+) / Double(count)
    }
    // Shortlist with sparse rows, then verify with the original dense score.
    let maxShift = height - max(32, height/20)
    // Keep only the best 24 instead of allocating and sorting every shift.
    // Insert after ties to preserve the original ascending-shift tie order.
    var shortlist: [(Int,Double)] = []
    shortlist.reserveCapacity(25)
    for d in 1...maxShift {
        let value = score(d,coarse:true)
        if shortlist.count == 24 && value >= shortlist[23].1 { continue }
        let index = shortlist.firstIndex { value < $0.1 } ?? shortlist.count
        shortlist.insert((d,value),at:index)
        if shortlist.count > 24 { shortlist.removeLast() }
    }
    let scores = shortlist.map { ($0.0,score($0.0)) }
    guard let best = scores.min(by: {$0.1 < $1.1}), best.1 < 5, best.1 < stationary*0.5 else { return nil }
    let alternative = scores.filter { abs($0.0-best.0) > 3 }.map { $0.1 }.min() ?? .infinity
    guard alternative > best.1 + 0.6 else { return nil } // Repeated patterns have no unique seam.
    return best.0
}
func framesAgree(_ a: [UInt8], _ b: [UInt8], height: Int) -> Bool {
    guard a.count == b.count, a.count == height*sampleWidth*4 else { return false }
    let rows = stride(from:0,to:height,by:max(1,height/80))
    let errors = rows.map { rowError(a,$0,b,$0) }.sorted()
    let count = max(1,errors.count*9/10)
    return errors.prefix(count).reduce(0,+) / Double(count) < 1.0
}
/// 有限次回退，恢复后临时降低步长；不改写用户保存的距离。
struct ScrollRecovery {
    var attempts = 0
    var fraction = 0.50
    mutating func backtrackFraction() -> Double? {
        guard attempts < 3 else { return nil }
        attempts += 1
        return fraction / 6
    }
    mutating func recovered() { if attempts > 0 { fraction = max(0.25,fraction*0.7) }; attempts = 0 }
}

// The user selects only scrolling content. Retain the first frame verbatim,
// then append exactly the newly exposed rows, without inferred margins.
/// 仅追加新露出的底部像素；禁止猜测裁除固定栏或正文。
func appendFrame(_ image: CGImage, shift: Int, parts: inout [CGImage]) -> Bool {
    guard shift > 0, shift < image.height,
          let first = parts.first, first.width == image.width,
          let addition = image.cropping(to:CGRect(x:0,y:image.height-shift,width:image.width,height:shift)) else { return false }
    parts.append(addition)
    return true
}

// Convert desktop coordinates into the target window's capture coordinates.
func windowCrop(selection: CGRect, window: CGRect) -> CGRect? {
    guard window.contains(selection), selection.width > 0, selection.height > 0 else { return nil }
    return selection.offsetBy(dx: -window.minX, dy: -window.minY)
}

// Round both edges once; window capture itself is never scaled to a fractional crop.
func capturePixelCrop(_ crop: CGRect, window: CGSize, pixels: CGSize) -> CGRect {
    let sx = pixels.width / window.width, sy = pixels.height / window.height
    let x = (crop.minX*sx).rounded(), y = (crop.minY*sy).rounded()
    return CGRect(x:x,y:y,width:(crop.maxX*sx).rounded()-x,height:(crop.maxY*sy).rounded()-y)
}
