import Cocoa
import Accelerate

// 独立的图像运算与坐标转换，不依赖采集会话或界面，供回归测试直接调用。
// 只缩小横向采样，保留纵向像素精度，使匹配位移可直接用于裁剪。
let sampleWidth = 96
let defaultSampleColumns = 4..<(sampleWidth - 4)

func pixels(_ image: CGImage) -> [UInt8] {
    let height = image.height
    let width = image.width
    var data = [UInt8](repeating: 0, count: sampleWidth * height * 4)
    guard height > 0, width > 0 else { return data }

    // 快速路径：8bpc 32bpp RGBA/RGBX 或小端 BGRA/BGRX 直接按行等距指针采样 96 列（只读 O(sampleWidth * H) 字节，
    // 不做整行 2400px 的缩放卷积），保持行间独立性，采样耗时从 ~4ms 降至 ~0.05ms。
    let alpha = image.alphaInfo
    let byteOrder = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
    let isRGBA = image.bitsPerComponent == 8 && image.bitsPerPixel == 32 &&
        (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast) &&
        byteOrder == 0
    let isBGRA = image.bitsPerComponent == 8 && image.bitsPerPixel == 32 &&
        (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst) &&
        byteOrder == CGBitmapInfo.byteOrder32Little.rawValue
    if (isRGBA || isBGRA), let cfData = image.dataProvider?.data, let srcBase = CFDataGetBytePtr(cfData) {
        let bytesPerRow = image.bytesPerRow
        let needed = (height - 1) * bytesPerRow + width * 4
        if CFDataGetLength(cfData) >= needed {
            // 预计算 96 个列字节偏移，内层循环纯 UInt32 整像素拷贝。
            var colOffsets = [Int](repeating: 0, count: sampleWidth)
            for sx in 0..<sampleWidth {
                let x = min(width - 1, (sx * width + width / 2) / sampleWidth)
                colOffsets[sx] = x * 4
            }
            data.withUnsafeMutableBytes { dstRaw in
                let dst32 = dstRaw.bindMemory(to: UInt32.self).baseAddress!
                colOffsets.withUnsafeBufferPointer { offBuf in
                    let offs = offBuf.baseAddress!
                    if isRGBA {
                        for y in 0..<height {
                            let srcRow = srcBase + y * bytesPerRow
                            let dstRow = dst32 + y * sampleWidth
                            for sx in 0..<sampleWidth {
                                dstRow[sx] = (srcRow + offs[sx]).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
                            }
                        }
                    } else {
                        for y in 0..<height {
                            let srcRow = srcBase + y * bytesPerRow
                            let dstRow = dst32 + y * sampleWidth
                            for sx in 0..<sampleWidth {
                                let px = (srcRow + offs[sx]).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
                                // 小端 BGRA [B,G,R,A] -> RGBA [R,G,B,255]
                                dstRow[sx] = 0xFF00_0000 | (px & 0x0000_FF00) | ((px & 0x00FF_0000) >> 16) | ((px & 0x0000_00FF) << 16)
                            }
                        }
                    }
                }
            }
            return data
        }
    }

    data.withUnsafeMutableBytes { buf in
        let ctx = CGContext(data: buf.baseAddress, width: sampleWidth, height: height, bitsPerComponent: 8, bytesPerRow: sampleWidth * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: height))
    }
    return data
}

@inline(__always)
private func rowErrorPtr(_ a: UnsafePointer<UInt8>, _ ay: Int, _ b: UnsafePointer<UInt8>, _ by: Int, cols: Range<Int> = defaultSampleColumns) -> Double {
    let aRow = a + ay * sampleWidth * 4
    let bRow = b + by * sampleWidth * 4
    var sum = 0
    var x = cols.lowerBound
    let end = cols.upperBound
    while x < end {
        let p = x * 4
        sum += abs(Int(aRow[p]) - Int(bRow[p]))
        sum += abs(Int(aRow[p + 1]) - Int(bRow[p + 1]))
        sum += abs(Int(aRow[p + 2]) - Int(bRow[p + 2]))
        x += 1
    }
    return Double(sum) / Double(max(1, end - cols.lowerBound) * 3)
}

func rowError(_ a: [UInt8], _ ay: Int, _ b: [UInt8], _ by: Int) -> Double {
    a.withUnsafeBufferPointer { ab in
        b.withUnsafeBufferPointer { bb in
            rowErrorPtr(ab.baseAddress!, ay, bb.baseAddress!, by)
        }
    }
}

@inline(__always)
private func rowDetailPtr(_ data: UnsafePointer<UInt8>, _ y: Int, cols: Range<Int> = defaultSampleColumns) -> Int {
    let row = data + y * sampleWidth * 4
    var low = 255
    var high = 0
    var x = cols.lowerBound
    let end = cols.upperBound
    while x < end {
        let v = Int(row[x * 4])
        if v < low { low = v }
        if v > high { high = v }
        x += 1
    }
    return high - low
}

func rowDetail(_ data: [UInt8], _ y: Int) -> Double {
    data.withUnsafeBufferPointer { buf in
        Double(rowDetailPtr(buf.baseAddress!, y))
    }
}

// 线程安全缓存各 2 次幂长度的实数 FFT 配置与工作缓冲，避免每帧重复构造与堆分配。
private final class FFTWorkspace {
    let n: Int
    let log2n: vDSP_Length
    let setup: FFTSetup
    var aReal: [Float]
    var aImag: [Float]
    var bReal: [Float]
    var bImag: [Float]
    var padded: [Float]
    var sigA: [Float] = []
    var sigB: [Float] = []
    var prefixA1: [Float] = []
    var prefixB1: [Float] = []
    var prefixA2: [Float] = []
    var prefixB2: [Float] = []
    var corrFwd: [Float] = []
    var energyAFwd: [Float] = []
    var energyBFwd: [Float] = []
    var corrRev: [Float] = []
    var energyARev: [Float] = []
    var energyBRev: [Float] = []

    init?(log2n: vDSP_Length) {
        guard let s = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.log2n = log2n
        self.n = 1 << Int(log2n)
        self.setup = s
        let halfN = self.n / 2
        self.aReal = [Float](repeating: 0, count: halfN)
        self.aImag = [Float](repeating: 0, count: halfN)
        self.bReal = [Float](repeating: 0, count: halfN)
        self.bImag = [Float](repeating: 0, count: halfN)
        self.padded = [Float](repeating: 0, count: self.n)
    }

    func ensureCapacity(height: Int, bands: Int, maxShift: Int) {
        if sigA.count < bands * height {
            sigA = [Float](repeating: 0, count: bands * height)
            sigB = [Float](repeating: 0, count: bands * height)
        }
        if prefixA2.count < height + 1 {
            prefixA1 = [Float](repeating: 0, count: height + 1)
            prefixB1 = [Float](repeating: 0, count: height + 1)
            prefixA2 = [Float](repeating: 0, count: height + 1)
            prefixB2 = [Float](repeating: 0, count: height + 1)
        }
        if corrFwd.count < maxShift + 1 {
            corrFwd = [Float](repeating: 0, count: maxShift + 1)
            energyAFwd = [Float](repeating: 0, count: maxShift + 1)
            energyBFwd = [Float](repeating: 0, count: maxShift + 1)
            corrRev = [Float](repeating: 0, count: maxShift + 1)
            energyARev = [Float](repeating: 0, count: maxShift + 1)
            energyBRev = [Float](repeating: 0, count: maxShift + 1)
        }
    }
}

private final class FFTWorkspacePool {
    private let lock = NSLock()
    private var pool: [vDSP_Length: [FFTWorkspace]] = [:]
    static let shared = FFTWorkspacePool()

    func checkout(log2n: vDSP_Length) -> FFTWorkspace? {
        lock.lock()
        if var list = pool[log2n], !list.isEmpty {
            let ws = list.removeLast()
            pool[log2n] = list
            lock.unlock()
            return ws
        }
        lock.unlock()
        return FFTWorkspace(log2n: log2n)
    }

    func checkin(_ ws: FFTWorkspace) {
        lock.lock()
        var list = pool[ws.log2n] ?? []
        if list.count < 4 {
            list.append(ws)
            pool[ws.log2n] = list
        }
        lock.unlock()
    }
}

/// 从归一化互相关曲线中用非极大值抑制（NMS）选出最多 10 个彼此间隔 >= 4px 的独立峰，
/// 并为最高峰补充 ±1 邻点以防量化偏差。既保留所有周期次优峰供歧义守卫检验，又防止边角次峰挤掉真实位移。
private func selectPeakCandidates(corr: [Float], energyA: [Float], energyB: [Float], maxShift: Int) -> [Int] {
    var topPeaks: [(Int, Float)] = []
    topPeaks.reserveCapacity(11)
    let limit = 10

    for d in 1...maxShift {
        let ea = energyA[d]
        let eb = energyB[d]
        guard ea > 1e-2 && eb > 1e-2 else { continue }
        let denom = sqrtf(ea * eb)
        guard denom > 1e-2 else { continue }
        let ncc = corr[d] / denom
        if topPeaks.count == limit && ncc <= topPeaks[limit - 1].1 { continue }

        // 检查是否落在已有峰的 ±3 邻域内：若更高则替换旧峰，否则跳过，确保各峰相互独立。
        var merged = false
        for i in 0..<topPeaks.count {
            if abs(topPeaks[i].0 - d) <= 3 {
                if ncc > topPeaks[i].1 {
                    topPeaks.remove(at: i)
                    let idx = topPeaks.firstIndex { ncc > $0.1 } ?? topPeaks.count
                    topPeaks.insert((d, ncc), at: idx)
                }
                merged = true
                break
            }
        }
        if merged { continue }

        let idx = topPeaks.firstIndex { ncc > $0.1 } ?? topPeaks.count
        topPeaks.insert((d, ncc), at: idx)
        if topPeaks.count > limit { topPeaks.removeLast() }
    }

    var result: [Int] = []
    result.reserveCapacity(topPeaks.count + 2)
    for (d, _) in topPeaks { result.append(d) }
    if let best = topPeaks.first?.0 {
        if best > 1 && !result.contains(best - 1) { result.append(best - 1) }
        if best < maxShift && !result.contains(best + 1) { result.append(best + 1) }
    }
    return result
}

/// 2 分区 1D 归一化互相关（基于 vDSP 实数 FFT），O(H log H) 单次 FFT 同时产出正向与反向候选峰。
/// 正向滞后 +d 位于 IFFT 输出的 [d]，反向滞后 -r 位于循环卷积后半段 [N - r]，反向候选零额外 FFT 开销。
/// 传入已知的 `topInset` / `bottomInset` 时，仅在纯正文行区间计算相关性，避免顶/底固定栏污染峰值。
private func fftShortlistPair(_ old: UnsafePointer<UInt8>, _ new: UnsafePointer<UInt8>, height: Int, maxShift: Int, wantReverse: Bool, topInset: Int = 0, bottomInset: Int = 0, cols: Range<Int> = defaultSampleColumns, inspect: (([Float], [Float], [Float]) -> Void)? = nil) -> (forward: [Int], reverse: [Int]) {
    let bodyH = height - topInset - bottomInset
    let effMaxShift = min(maxShift, bodyH - max(24, bodyH / 20))
    let totalCols = cols.count
    guard bodyH > 32, effMaxShift >= 1, totalCols >= 8 else { return ([], []) }

    var n = 1
    var log2n: vDSP_Length = 0
    while n < bodyH * 2 {
        n <<= 1
        log2n += 1
    }
    guard let ws = FFTWorkspacePool.shared.checkout(log2n: log2n) else { return ([], []) }
    defer { FFTWorkspacePool.shared.checkin(ws) }

    let halfN = n / 2
    let bands = 2
    let bandCols = totalCols / bands // 全宽时为 44
    let strideX = bandCols >= 24 ? 2 : 1
    let samplesPerBand = (bandCols + strideX - 1) / strideX
    let invBand = Float(1.0 / Double(max(1, samplesPerBand) * 3))
    ws.ensureCapacity(height: bodyH, bands: bands, maxShift: effMaxShift)

    var meanA0: Float = 0, meanA1: Float = 0
    var meanB0: Float = 0, meanB1: Float = 0
    let colStart = cols.lowerBound
    let mid = colStart + bandCols
    let end = mid + bandCols

    ws.sigA.withUnsafeMutableBufferPointer { sigABuf in
        ws.sigB.withUnsafeMutableBufferPointer { sigBBuf in
            let sAPtr = sigABuf.baseAddress!
            let sBPtr = sigBBuf.baseAddress!
            let rowBytes = sampleWidth * 4
            for y in 0..<bodyH {
                let srcRow = (y + topInset) * rowBytes
                let aRow = old + srcRow
                let bRow = new + srcRow

                var sA0 = 0, sB0 = 0
                var x = colStart
                while x < mid {
                    let p = x * 4
                    sA0 += Int(aRow[p]) + Int(aRow[p + 1]) + Int(aRow[p + 2])
                    sB0 += Int(bRow[p]) + Int(bRow[p + 1]) + Int(bRow[p + 2])
                    x += strideX
                }
                let vA0 = Float(sA0) * invBand
                let vB0 = Float(sB0) * invBand
                sAPtr[y] = vA0
                sBPtr[y] = vB0
                meanA0 += vA0
                meanB0 += vB0

                var sA1 = 0, sB1 = 0
                x = mid
                while x < end {
                    let p = x * 4
                    sA1 += Int(aRow[p]) + Int(aRow[p + 1]) + Int(aRow[p + 2])
                    sB1 += Int(bRow[p]) + Int(bRow[p + 1]) + Int(bRow[p + 2])
                    x += strideX
                }
                let vA1 = Float(sA1) * invBand
                let vB1 = Float(sB1) * invBand
                sAPtr[bodyH + y] = vA1
                sBPtr[bodyH + y] = vB1
                meanA1 += vA1
                meanB1 += vB1
            }
        }
    }

    let invH = 1.0 / Float(bodyH)
    let meansA = [meanA0 * invH, meanA1 * invH]
    let meansB = [meanB0 * invH, meanB1 * invH]

    let clearBytes = (effMaxShift + 1) * MemoryLayout<Float>.size
    ws.corrFwd.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
    ws.energyAFwd.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
    ws.energyBFwd.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
    if wantReverse {
        ws.corrRev.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
        ws.energyARev.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
        ws.energyBRev.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, clearBytes) }
    }

    for band in 0..<bands {
        let mA = meansA[band]
        let mB = meansB[band]
        let base = band * bodyH
        var sumA1: Float = 0
        var sumB1: Float = 0
        var accA: Float = 0
        var accB: Float = 0
        ws.prefixA1[0] = 0
        ws.prefixB1[0] = 0
        ws.prefixA2[0] = 0
        ws.prefixB2[0] = 0
        for y in 0..<bodyH {
            // 先减整帧均值改善浮点精度，再在每个滞后窗口用 prefix1 精确扣除局部均值得到严格局部 ZNCC，
            // 避免首尾留白主导候选峰。
            let va = ws.sigA[base + y] - mA
            let vb = ws.sigB[base + y] - mB
            ws.sigA[base + y] = va
            ws.sigB[base + y] = vb
            sumA1 += va
            sumB1 += vb
            accA += va * va
            accB += vb * vb
            ws.prefixA1[y + 1] = sumA1
            ws.prefixB1[y + 1] = sumB1
            ws.prefixA2[y + 1] = accA
            ws.prefixB2[y + 1] = accB
        }
        if accA < 1e-3 || accB < 1e-3 { continue }
        for d in 1...effMaxShift {
            let invLen = 1.0 / Float(bodyH - d)
            let sA = sumA1 - ws.prefixA1[d]
            let sB = ws.prefixB1[bodyH - d]
            ws.energyAFwd[d] += max(0, (accA - ws.prefixA2[d]) - sA * sA * invLen)
            ws.energyBFwd[d] += max(0, ws.prefixB2[bodyH - d] - sB * sB * invLen)
            ws.corrFwd[d] -= sA * sB * invLen
        }
        if wantReverse {
            for r in 1...effMaxShift {
                let invLen = 1.0 / Float(bodyH - r)
                let sA = ws.prefixA1[bodyH - r]
                let sB = sumB1 - ws.prefixB1[r]
                ws.energyARev[r] += max(0, ws.prefixA2[bodyH - r] - sA * sA * invLen)
                ws.energyBRev[r] += max(0, (accB - ws.prefixB2[r]) - sB * sB * invLen)
                ws.corrRev[r] -= sA * sB * invLen
            }
        }

        ws.padded.withUnsafeMutableBufferPointer { padBuf in
            let dst = padBuf.baseAddress!
            ws.sigA.withUnsafeBufferPointer { sA in
                _ = memcpy(dst, sA.baseAddress! + base, bodyH * MemoryLayout<Float>.size)
            }
            if bodyH < n { memset(dst + bodyH, 0, (n - bodyH) * MemoryLayout<Float>.size) }
            ws.aReal.withUnsafeMutableBufferPointer { ar in
                ws.aImag.withUnsafeMutableBufferPointer { ai in
                    var splitA = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
                    dst.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cptr in
                        vDSP_ctoz(cptr, 2, &splitA, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(ws.setup, &splitA, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }

            ws.sigB.withUnsafeBufferPointer { sB in
                _ = memcpy(dst, sB.baseAddress! + base, bodyH * MemoryLayout<Float>.size)
            }
            if bodyH < n { memset(dst + bodyH, 0, (n - bodyH) * MemoryLayout<Float>.size) }
            ws.bReal.withUnsafeMutableBufferPointer { br in
                ws.bImag.withUnsafeMutableBufferPointer { bi in
                    var splitB = DSPSplitComplex(realp: br.baseAddress!, imagp: bi.baseAddress!)
                    dst.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cptr in
                        vDSP_ctoz(cptr, 2, &splitB, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(ws.setup, &splitB, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }

            ws.aReal.withUnsafeMutableBufferPointer { ar in
                ws.aImag.withUnsafeMutableBufferPointer { ai in
                    ws.bReal.withUnsafeMutableBufferPointer { br in
                        ws.bImag.withUnsafeMutableBufferPointer { bi in
                            let dc = ar[0] * br[0]
                            let nyq = ai[0] * bi[0]
                            var sA = DSPSplitComplex(realp: ar.baseAddress! + 1, imagp: ai.baseAddress! + 1)
                            var sB = DSPSplitComplex(realp: br.baseAddress! + 1, imagp: bi.baseAddress! + 1)
                            vDSP_zvmul(&sB, 1, &sA, 1, &sA, 1, vDSP_Length(halfN - 1), -1)
                            ar[0] = dc
                            ai[0] = nyq
                            var splitOut = DSPSplitComplex(realp: ar.baseAddress!, imagp: ai.baseAddress!)
                            vDSP_fft_zrip(ws.setup, &splitOut, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                            dst.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cptr in
                                vDSP_ztoc(&splitOut, 1, cptr, 2, vDSP_Length(halfN))
                            }
                        }
                    }
                }
            }

            // 两次 vDSP 实数正变换各放大两倍。乘积还原为行点积后，
            // 才能与上面扣除的局部均值项使用相同量纲。
            let scale = 0.25 / Float(n)
            for d in 1...effMaxShift {
                ws.corrFwd[d] += dst[d] * scale
            }
            if wantReverse {
                for r in 1...effMaxShift {
                    ws.corrRev[r] += dst[n - r] * scale
                }
            }
        }
    }

    inspect?(ws.corrFwd, ws.energyAFwd, ws.energyBFwd)
    let fwd = selectPeakCandidates(corr: ws.corrFwd, energyA: ws.energyAFwd, energyB: ws.energyBFwd, maxShift: effMaxShift)
    let rev = wantReverse ? selectPeakCandidates(corr: ws.corrRev, energyA: ws.energyARev, energyB: ws.energyBRev, maxShift: effMaxShift) : []
    return (fwd, rev)
}

#if STITCH_TESTS
// 复核真实 FFT 输出，而不是在测试里重新实现一份加速算法。
func fftCorrelation(_ old: [UInt8], _ new: [UInt8], height: Int, shift: Int) -> Float? {
    guard old.count == height * sampleWidth * 4, new.count == old.count,
          shift > 0, shift <= height - max(32, height / 20) else { return nil }
    var result: Float?
    old.withUnsafeBufferPointer { a in
        new.withUnsafeBufferPointer { b in
            _ = fftShortlistPair(a.baseAddress!, b.baseAddress!, height: height, maxShift: shift, wantReverse: true) { corr, ea, eb in
                let denominator = sqrtf(ea[shift] * eb[shift])
                if denominator > 0.01 { result = corr[shift] / denominator }
            }
        }
    }
    return result
}
#endif

/// 夹紧传入的顶/底固定栏高度，保证正文有效匹配区至少占视口 40% 且 ≥ 48px。
private func clampedBodyInsets(height: Int, topInset: Int, bottomInset: Int) -> (top: Int, bottom: Int) {
    let t = min(height / 3, max(0, topInset))
    let b = min(height / 3, max(0, bottomInset))
    if height - t - b >= max(48, height * 2 / 5) {
        return (t, b)
    }
    return (0, 0)
}

/// 计算纯正文区（避开已知顶/底固定栏）的静止误差：
/// - `raw`: 整段正文均值，用于快速零变化判定与相对误差比较；
/// - `trimmed`: 90% 截尾均值，用于无匹配位移时容忍悬浮 `↓` 按钮淡出、光标/滚动条微动效等局部变化。
private func stationaryErrors(_ o: UnsafePointer<UInt8>, _ n: UnsafePointer<UInt8>, height: Int, topInset: Int, bottomInset: Int, cols: Range<Int> = defaultSampleColumns) -> (raw: Double, trimmed: Double) {
    let startY = max(4, topInset)
    let endY = height - max(4, bottomInset)
    guard endY > startY else { return (0, 0) }
    let span = endY - startY
    let step = max(1, span / 100)
    var errs: [Double] = []
    errs.reserveCapacity(104)
    var rawSum = 0.0
    var r = startY
    while r < endY {
        let e = rowErrorPtr(o, r, n, r, cols: cols)
        errs.append(e)
        rawSum += e
        r += step
    }
    guard !errs.isEmpty else { return (0, 0) }
    let raw = rawSum / Double(errs.count)
    if raw < 0.6 { return (raw, raw) }
    errs.sort()
    let trimCount = max(1, errs.count * 9 / 10)
    var trimSum = 0.0
    for i in 0..<trimCount { trimSum += errs[i] }
    return (raw, trimSum / Double(trimCount))
}

private struct MatchCandidateResult {
    let shift: Int
    let score: Double
    let overlap: Int
}

/// 用给定候选列表在两帧之间做精确截尾匹配与歧义守卫，返回命中的位移、得分与正文重叠高度。
/// 传入已知的 `topInset` / `bottomInset` 时，仅采样避开固定栏的纯正文重叠区，避免固定栏拉爆均值。
/// 按需惰性计算行细节标记（仅计算实际采样行），避免扫描整帧所有行。
private func evaluateCandidatesDetailed(_ o: UnsafePointer<UInt8>, _ n: UnsafePointer<UInt8>, height: Int, stationary: Double, candidates: [Int], topInset: Int = 0, bottomInset: Int = 0, cols: Range<Int> = defaultSampleColumns) -> MatchCandidateResult? {
    guard !candidates.isEmpty else { return nil }
    // -1: 未计算, 0: 无细节, 1: 有细节
    var detailCache = [Int8](repeating: -1, count: height)
    var errors: [Double] = []
    var sampledRows: [Int] = []
    errors.reserveCapacity(128)
    sampledRows.reserveCapacity(128)
    let minRow = max(4, topInset)
    let bottomMargin = max(4, bottomInset)
    let bodyH = max(1, (height - bottomMargin) - minRow)

    func hasVerticalVariation(_ rows: [Int], range: Range<Int>) -> Bool {
        guard range.count >= 4 else { return false }
        var varyingPairs = 0
        var prev = rows[range.lowerBound]
        for i in (range.lowerBound + 1)..<range.upperBound {
            let cur = rows[i]
            if rowErrorPtr(n, prev, n, cur, cols: cols) > 2.0 {
                varyingPairs += 1
            }
            prev = cur
        }
        return varyingPairs >= max(3, (range.count - 1) / 4)
    }

    func score(_ d: Int) -> Double {
        errors.removeAll(keepingCapacity: true)
        sampledRows.removeAll(keepingCapacity: true)
        let limit = height - d - bottomMargin
        let span = limit - minRow
        guard span >= 16 else { return .infinity }
        let rowStep = max(1, span / 90)
        var row = minRow
        while row < limit {
            var flag = detailCache[row]
            if flag < 0 {
                flag = rowDetailPtr(n, row, cols: cols) > 12 ? 1 : 0
                detailCache[row] = flag
            }
            if flag == 1 {
                errors.append(rowErrorPtr(o, row + d, n, row, cols: cols))
                sampledRows.append(row)
            }
            row += rowStep
        }
        guard errors.count >= 8 else { return .infinity }
        let nErr = errors.count
        // 先保留按行顺序排列的副本前，检查顶/底连续 ≤30% 边缘突发悬浮遮挡（稀疏留白页滤掉空白行后，
        // 物理 10%~15% 高的满纹理悬浮条在有效纹理行中占比可达 20%~28%）。
        // 仅当其余连续 70%（≥16 行）正文几乎像素级吻合（均值 < 1.5）且具备真实纵向内容变化（非纯色代码块/留白盒）时才启用。
        var edgeTrimMean = Double.infinity
        if nErr >= 24 {
            let keep = max(16, nErr * 7 / 10)
            var headSum = 0.0
            for i in 0..<keep { headSum += errors[i] }
            let mHead = headSum / Double(keep)
            var tailSum = 0.0
            for i in (nErr - keep)..<nErr { tailSum += errors[i] }
            let mTail = tailSum / Double(keep)
            if mHead < 1.5 && hasVerticalVariation(sampledRows, range: 0..<keep) {
                edgeTrimMean = min(edgeTrimMean, mHead)
            }
            if mTail < 1.5 && hasVerticalVariation(sampledRows, range: (nErr - keep)..<nErr) {
                edgeTrimMean = min(edgeTrimMean, mTail)
            }
        }
        errors.sort()
        let count90 = max(8, nErr * 9 / 10)
        var sum90 = 0.0
        for i in 0..<count90 { sum90 += errors[i] }
        let mean90 = sum90 / Double(count90)
        if mean90 >= 5.0 && edgeTrimMean < 1.5 {
            return edgeTrimMean
        }
        return mean90
    }

    var bestD = 0
    var bestScore = Double.infinity
    var scored: [(shift: Int, score: Double, overlap: Int)] = []
    scored.reserveCapacity(candidates.count)
    for c in candidates {
        let s = score(c)
        let ov = max(0, (height - c - bottomMargin) - minRow)
        scored.append((c, s, ov))
        if s < bestScore {
            bestScore = s
            bestD = c
        }
    }
    guard bestScore < 5, bestScore < stationary * 0.5 else { return nil }
    let bestOverlap = max(0, (height - bestD - bottomMargin) - minRow)
    var alternative = Double.infinity
    for item in scored where abs(item.shift - bestD) > 3 {
        // 同向重叠优势守卫：当最优候选覆盖大面积正文（≥1/3 正文且 ≥竞争者 3 倍）且误差不劣于对方时，
        // 视对方为页边极窄区域的偶发巧合（如两行相同项目符号或代码块顶边），不让窄边角巧合否决整屏真匹配。
        let bestDominates = bestOverlap >= item.overlap * 3 && bestOverlap >= bodyH / 3 && bestScore <= item.score + 0.5
        if bestDominates { continue }
        if item.score < alternative { alternative = item.score }
    }
    guard alternative > bestScore + 0.6 else { return nil } // Repeated patterns have no unique seam.
    return MatchCandidateResult(shift: bestD, score: bestScore, overlap: bestOverlap)
}

private func evaluateCandidates(_ o: UnsafePointer<UInt8>, _ n: UnsafePointer<UInt8>, height: Int, stationary: Double, candidates: [Int], topInset: Int = 0, bottomInset: Int = 0) -> Int? {
    evaluateCandidatesDetailed(o, n, height: height, stationary: stationary, candidates: candidates, topInset: topInset, bottomInset: bottomInset)?.shift
}

@inline(__always)
private func verticalEdge(_ row: UnsafePointer<UInt8>, _ x: Int) -> Int {
    let i = x * 4, j = i + 2 * sampleWidth * 4
    let a = Int(row[i]) + 2 * Int(row[i + 1]) + Int(row[i + 2])
    let b = Int(row[j]) + 2 * Int(row[j + 1]) + Int(row[j + 2])
    return (a - b) / 4
}

// 同时在两帧中找只出现一次的文字边缘。以相隔 2 行的亮度变化作为特征，
// 纯色背景、竖线和整段重复的表格边框不能投票。正负位移在同一张表中竞争。
private func distinctRowShift(_ old: UnsafePointer<UInt8>, _ new: UnsafePointer<UInt8>,
                              rows: Range<Int>, maxShift: Int, cols: Range<Int> = defaultSampleColumns) -> Int? {
    guard rows.count >= 32, cols.count >= 8 else { return nil }
    func index(_ data: UnsafePointer<UInt8>) -> [UInt64: Int] {
        var positions = [UInt64: Int]()
        positions.reserveCapacity(rows.count)
        var previous: UInt64 = 0
        for y in rows.lowerBound..<(rows.upperBound - 2) {
            let a = data + y * sampleWidth * 4
            var key: UInt64 = 0
            for x in cols.lowerBound..<cols.upperBound {
                let delta = verticalEdge(a, x)
                if abs(delta) >= 16 {
                    key = key &* 257 &+ UInt64(delta > 0 ? x : x + sampleWidth)
                }
            }
            // 单行短笔画常在不同字符中重复。以相邻两行的组合区分它们。
            if y > rows.lowerBound && (key != 0 || previous != 0) {
                let pair = previous &* 0x9e3779b97f4a7c15 &+ key
                positions[pair] = positions[pair] == nil ? y : -1
            }
            previous = key
        }
        return positions
    }
    let a = index(old), b = index(new)
    var votes = [Int: Int]()
    for (yKey, y) in a where y >= 0 {
        guard let z = b[yKey], z >= 0, y != z, abs(y - z) <= maxShift else { continue }
        votes[y - z, default: 0] += 1
    }
    guard let (shift, count) = votes.max(by: { $0.value < $1.value }), count >= 12,
          votes.values.reduce(0, +) * 2 <= count * 3 else { return nil }
    return shift
}

// 按候选位移对齐后，对整个重叠区的纵向边缘复核。两帧任一侧的边缘都计入分母，
// 防止一侧几乎全白时，少量巧合行在截尾评分中得到零误差。
private func edgesAgree(_ old: UnsafePointer<UInt8>, _ new: UnsafePointer<UInt8>,
                        rows: Range<Int>, shift: Int, cols: Range<Int> = defaultSampleColumns) -> Bool {
    // 尚未识别的固定栏可能比正文更密。仅排除从两端连续静止、含纹理的条带，
    // 其内部的空行一起排除。不能跳过正文里零散的相同空行。
    let stride = sampleWidth * 4
    let cmpOffset = cols.lowerBound * 4
    let cmpBytes = cols.count * 4
    func fixedBand(from y: Int, step: Int) -> Int {
        var length = 0, textured = false
        while length < rows.count / 4 {
            let row = y + step * length
            if memcmp(old + row * stride + cmpOffset, new + row * stride + cmpOffset, cmpBytes) != 0 { break }
            if !textured && rowDetailPtr(old, row, cols: cols) > 12 { textured = true }
            length += 1
        }
        return textured ? length : 0
    }
    let start = rows.lowerBound + fixedBand(from: rows.lowerBound, step: 1) + max(0, -shift)
    let end = rows.upperBound - fixedBand(from: rows.upperBound - 1, step: -1) - max(0, shift) - 2
    guard end > start else { return false }
    var edges = 0, matches = 0, supported = 0
    var first = end, last = start
    // 按行记录 (rowEdges, rowMatches)，用于全局比例被局部浮层/吸顶条/hover 图标拉低时做严格的行级截尾复核。
    var rowStats: [(edges: Int, matches: Int)] = []
    rowStats.reserveCapacity(end - start)
    var strongSupported = 0
    var strongFirst = end, strongLast = start
    for y in start..<end {
        let a = old + (y + shift) * stride
        let b = new + y * stride
        var rowEdges = 0
        var rowMatches = 0
        for x in cols.lowerBound..<cols.upperBound {
            let u = verticalEdge(a, x)
            let v = verticalEdge(b, x)
            let contrast = max(abs(u), abs(v))
            if contrast < 16 { continue }
            rowEdges += 1
            if abs(u - v) <= max(8, contrast / 3) { rowMatches += 1 }
        }
        if rowEdges > 0 {
            edges += rowEdges
            matches += rowMatches
            rowStats.append((rowEdges, rowMatches))
            if rowMatches > 0 {
                supported += 1
                first = min(y, first)
                last = y
            }
            if rowMatches * 4 >= rowEdges * 3 {
                strongSupported += 1
                strongFirst = min(y, strongFirst)
                strongLast = y
            }
        }
    }
    if supported >= 8 && last - first >= (end - start) / 6 && matches * 3 >= edges * 2 {
        return true
    }
    // 局部动态元素（悬浮 ↓ 按钮、临时吸顶栏、hover 操作图标）会同时在两帧各贡献一次未匹配边缘，
    // 稀疏正文下容易把全局 matches/edges 拖到 2/3 以下。仅当 ≥60% 有效行各自达到 ≥75% 匹配、
    // 覆盖 ≥1/4 重叠跨度，且丢弃最差 25% 有效行后其余 75% 达到 ≥80% 边缘一致时才放行，
    // 不相关帧和错位帧仍会被严格拦截。
    let activeCount = rowStats.count
    guard activeCount >= 16,
          strongSupported >= max(10, activeCount * 3 / 5),
          strongLast - strongFirst >= (end - start) / 4 else { return false }
    rowStats.sort { ($0.edges - $0.matches) < ($1.edges - $1.matches) }
    let keepCount = activeCount - activeCount / 4
    var keptEdges = 0, keptMatches = 0
    for i in 0..<keepCount {
        keptEdges += rowStats[i].edges
        keptMatches += rowStats[i].matches
    }
    return keptEdges >= 24 && keptMatches * 5 >= keptEdges * 4
}

/// 当默认全屏或宽选区包含大面积静止侧边栏（如多栏 IDE、聊天/文档目录栏）导致全宽匹配失败时，
/// 剔除连续的有纹理静止侧栏屏障，定位集中承载垂直滚动的主活跃列区间。
private func detectActiveScrollColumns(
    _ o: UnsafePointer<UInt8>, _ n: UnsafePointer<UInt8>,
    height: Int, topInset: Int, bottomInset: Int
) -> Range<Int>? {
    let startY = max(4, topInset)
    let endY = height - max(4, bottomInset)
    guard endY - startY >= 32 else { return nil }
    let rowStride = sampleWidth * 4
    let step = max(1, (endY - startY) / 80)

    var diffAcc = [Int](repeating: 0, count: sampleWidth)
    var vertAcc = [Int](repeating: 0, count: sampleWidth)
    var sampleCount = 0
    var prevRow = -1
    var y = startY
    while y < endY {
        let oRow = o + y * rowStride
        let nRow = n + y * rowStride
        let pRow = prevRow >= 0 ? (o + prevRow * rowStride) : nil
        for x in defaultSampleColumns {
            let p = x * 4
            diffAcc[x] += abs(Int(oRow[p]) - Int(nRow[p]))
                + abs(Int(oRow[p + 1]) - Int(nRow[p + 1]))
                + abs(Int(oRow[p + 2]) - Int(nRow[p + 2]))
            if let pRow {
                vertAcc[x] += abs(Int(oRow[p]) - Int(pRow[p]))
                    + abs(Int(oRow[p + 1]) - Int(pRow[p + 1]))
                    + abs(Int(oRow[p + 2]) - Int(pRow[p + 2]))
            }
        }
        prevRow = y
        sampleCount += 1
        y += step
    }
    guard sampleCount >= 8 else { return nil }

    let diffDenom = Double(sampleCount * 3)
    let vertDenom = Double(max(1, sampleCount - 1) * 3)
    var meanDiff = [Double](repeating: 0, count: sampleWidth)
    var isStatic = [Bool](repeating: false, count: sampleWidth)
    var isStaticTextured = [Bool](repeating: false, count: sampleWidth)
    var isMoving = [Bool](repeating: false, count: sampleWidth)
    var totalMoving = 0
    var totalStaticTextured = 0
    for x in defaultSampleColumns {
        let md = Double(diffAcc[x]) / diffDenom
        let vv = Double(vertAcc[x]) / vertDenom
        meanDiff[x] = md
        if md < 1.2 {
            isStatic[x] = true
            if vv >= 3.5 {
                isStaticTextured[x] = true
                totalStaticTextured += 1
            }
        } else if md >= 2.0 {
            isMoving[x] = true
            totalMoving += 1
        }
    }
    // 必须同时具备足够的运动列与实质性的有纹理静止侧栏，才启动分栏隔离。
    guard totalMoving >= 10, totalStaticTextured >= 6 else { return nil }

    var isBarrier = [Bool](repeating: false, count: sampleWidth)
    var x = defaultSampleColumns.lowerBound
    while x < defaultSampleColumns.upperBound {
        if !isStatic[x] {
            x += 1
            continue
        }
        let segStart = x
        var texturedInSeg = 0
        while x < defaultSampleColumns.upperBound && isStatic[x] {
            if isStaticTextured[x] { texturedInSeg += 1 }
            x += 1
        }
        let segEnd = x
        let touchesEdge = (segStart == defaultSampleColumns.lowerBound || segEnd == defaultSampleColumns.upperBound)
        if texturedInSeg >= 2 && (segEnd - segStart >= 4 || touchesEdge) {
            for bx in segStart..<segEnd { isBarrier[bx] = true }
        }
    }

    var bestRange: Range<Int>?
    var bestMoving = 0
    x = defaultSampleColumns.lowerBound
    while x < defaultSampleColumns.upperBound {
        if isBarrier[x] {
            x += 1
            continue
        }
        let paneStart = x
        while x < defaultSampleColumns.upperBound && !isBarrier[x] { x += 1 }
        let paneEnd = x
        // 紧贴静止侧栏屏障的空白/静止边缘向内收紧，保留最多 1 列边界余量。
        var trimL = paneStart
        while trimL < paneEnd && isStatic[trimL] { trimL += 1 }
        var trimR = paneEnd
        while trimR > trimL && isStatic[trimR - 1] { trimR -= 1 }
        if trimL > paneStart { trimL -= 1 }
        if trimR < paneEnd { trimR += 1 }
        guard trimR > trimL else { continue }
        var paneMoving = 0
        for px in trimL..<trimR where isMoving[px] { paneMoving += 1 }
        if paneMoving > bestMoving || (paneMoving == bestMoving && (trimR - trimL) > (bestRange?.count ?? 0)) {
            bestMoving = paneMoving
            bestRange = trimL..<trimR
        }
    }

    guard let range = bestRange,
          range.count >= 18,
          range.count <= defaultSampleColumns.count - 8,
          bestMoving >= 10,
          bestMoving * 10 >= totalMoving * 7 else { return nil }

    var outsideStaticTextured = 0
    for cx in defaultSampleColumns where !range.contains(cx) && isStaticTextured[cx] {
        outsideStaticTextured += 1
    }
    guard outsideStaticTextured >= 6 else { return nil }
    return range
}

private func matchInColumns(
    _ o: UnsafePointer<UInt8>, _ n: UnsafePointer<UInt8>,
    height: Int, wantReverse: Bool,
    effTop: Int, effBottom: Int,
    cols: Range<Int>,
    requireEdgesAgree: Bool
) -> (forward: Int?, reverse: Int?, confirmedByRows: Bool, stat: (raw: Double, trimmed: Double)) {
    let bodyH = max(1, height - effTop - effBottom)
    let maxShift = height - max(32, height / 20)
    let rows = effTop..<(height - effBottom)
    let voted = distinctRowShift(o, n, rows: rows, maxShift: min(maxShift, bodyH - max(24, bodyH / 20)), cols: cols)
    if let shift = voted, edgesAgree(o, n, rows: rows, shift: shift, cols: cols) {
        return (shift > 0 ? shift : nil, shift < 0 && wantReverse ? -shift : nil, true, (Double.infinity, Double.infinity))
    }
    let stat = stationaryErrors(o, n, height: height, topInset: effTop, bottomInset: effBottom, cols: cols)
    if stat.raw < 0.6 { return (0, wantReverse ? 0 : nil, false, stat) }
    var fwdHit: MatchCandidateResult?
    var revHit: MatchCandidateResult?
    if maxShift <= 64 {
        let all = Array(1...maxShift)
        fwdHit = evaluateCandidatesDetailed(o, n, height: height, stationary: stat.raw, candidates: all, topInset: effTop, bottomInset: effBottom, cols: cols)
        let needRev = wantReverse || fwdHit != nil || stat.trimmed < 0.6
        revHit = needRev ? evaluateCandidatesDetailed(n, o, height: height, stationary: stat.raw, candidates: all, topInset: effTop, bottomInset: effBottom, cols: cols) : nil
    } else {
        // 无论自动还是手动，单次 FFT 都顺便计算反向（仅多一次 O(H) 能量累加，远小于重做 FFT）。
        let (fwdCands, revCands) = fftShortlistPair(o, n, height: height, maxShift: maxShift, wantReverse: true, topInset: effTop, bottomInset: effBottom, cols: cols)
        fwdHit = evaluateCandidatesDetailed(o, n, height: height, stationary: stat.raw, candidates: fwdCands, topInset: effTop, bottomInset: effBottom, cols: cols)
        let needRev = wantReverse || fwdHit != nil || stat.trimmed < 0.6
        revHit = needRev ? evaluateCandidatesDetailed(n, o, height: height, stationary: stat.raw, candidates: revCands, topInset: effTop, bottomInset: effBottom, cols: cols) : nil
    }

    // 纹理稀少时仍可由 FFT 定位，但不能推翻明确的行投票，或只凭一小块
    // 相似的空白/边框大幅裁图。先独立复核，再对称处理两个方向的冲突。
    func plausible(_ shift: Int) -> Bool {
        if let voted, voted != shift { return false }
        return (!requireEdgesAgree && abs(shift) < bodyH / 4) || edgesAgree(o, n, rows: rows, shift: shift, cols: cols)
    }
    if let f = fwdHit, !plausible(f.shift) { fwdHit = nil }
    if let r = revHit, !plausible(-r.shift) { revHit = nil }
    if let f = fwdHit, let r = revHit {
        func dominates(_ a: MatchCandidateResult, _ b: MatchCandidateResult) -> Bool {
            (a.overlap >= b.overlap * 2 && a.overlap >= bodyH / 3 && a.score <= b.score + 0.5) ||
            (a.score < 1 && b.score > a.score * 3 + 1 && a.overlap >= b.overlap)
        }
        if dominates(f, r) { revHit = nil }
        else if dominates(r, f) { fwdHit = nil }
    }

    let fwd = fwdHit?.shift
    var rev = revHit?.shift
    // 未命中正向真实滚动且正文 90% 行完全静止（仅 ≤10% 局部区域有悬浮按钮淡出或 1–8px 触底微抖动），判定为未滚动。
    if fwd == nil && stat.trimmed < 0.6 && (rev == nil || rev! <= 8) {
        return (0, wantReverse ? 0 : nil, false, stat)
    }
    if !wantReverse && fwd == nil { rev = nil }
    return (fwd, rev, false, stat)
}

/// 历史锚点必须有大面积可复核的重叠，静止判定本身不能证明是同一页。
func anchorMatches(_ old: [UInt8], _ new: [UInt8], height: Int, shift: Int,
                   topInset: Int, bottomInset: Int) -> Bool {
    guard old.count == new.count, old.count == height * sampleWidth * 4, height > 32 else { return false }
    let (top, bottom) = clampedBodyInsets(height: height, topInset: topInset, bottomInset: bottomInset)
    let body = height - top - bottom
    guard body - abs(shift) >= max(48, body / 3) else { return false }
    return old.withUnsafeBufferPointer { a in
        new.withUnsafeBufferPointer { b in
            let rows = top..<(height - bottom)
            if edgesAgree(a.baseAddress!, b.baseAddress!, rows: rows, shift: shift) {
                return true
            }
            if shift != 0,
               let activeCols = detectActiveScrollColumns(a.baseAddress!, b.baseAddress!, height: height, topInset: top, bottomInset: bottom) {
                return edgesAgree(a.baseAddress!, b.baseAddress!, rows: rows, shift: shift, cols: activeCols)
            }
            return false
        }
    }
}

/// 正反方向共用正文特征和一次 FFT，并附带可能触发的活跃滚动列区间（供浮层与周期剥离避开静态侧栏）：
/// - `wantReverse == true` 时（手动模式或回退探测）：零额外 FFT 开销产出双向结果；
/// - `wantReverse == false` 时（自动模式正常步进）：仅在正向命中后按需补算反向用于周期内容消歧；
/// - `topInset` / `bottomInset`：已知的顶/底固定栏高度，匹配与静止判定均避开固定栏区域。
func displacementPairDetailed(_ old: [UInt8], _ new: [UInt8], height: Int, wantReverse: Bool, topInset: Int = 0, bottomInset: Int = 0) -> (forward: Int?, reverse: Int?, confirmedByRows: Bool, activeColumns: Range<Int>?) {
    guard height > 32, old.count == new.count, old.count == height * sampleWidth * 4 else { return (nil, nil, false, nil) }
    let (effTop, effBottom) = clampedBodyInsets(height: height, topInset: topInset, bottomInset: bottomInset)
    return old.withUnsafeBufferPointer { oldBuf in
        new.withUnsafeBufferPointer { newBuf in
            let o = oldBuf.baseAddress!
            let n = newBuf.baseAddress!
            let full = matchInColumns(o, n, height: height, wantReverse: wantReverse, effTop: effTop, effBottom: effBottom, cols: defaultSampleColumns, requireEdgesAgree: false)
            if full.forward != nil || full.reverse != nil || full.stat.raw < 0.6 || full.stat.trimmed < 0.6 {
                return (full.forward, full.reverse, full.confirmedByRows, nil)
            }
            // 全宽匹配失败时，检查是否因选区包含大面积静止侧栏（如全屏多栏应用）拉爆误差；
            // 仅在检出明确静止侧栏与集中滚动主栏时做严格边缘复核的局部列匹配。
            guard let activeCols = detectActiveScrollColumns(o, n, height: height, topInset: effTop, bottomInset: effBottom) else {
                return (nil, nil, false, nil)
            }
            let scoped = matchInColumns(o, n, height: height, wantReverse: wantReverse, effTop: effTop, effBottom: effBottom, cols: activeCols, requireEdgesAgree: true)
            let hasPositiveForward = (scoped.forward ?? 0) > 0
            let hasPositiveReverse = (scoped.reverse ?? 0) > 0
            guard hasPositiveForward || hasPositiveReverse else {
                return (nil, nil, false, nil)
            }
            return (scoped.forward, scoped.reverse, scoped.confirmedByRows, activeCols)
        }
    }
}

func displacementPair(_ old: [UInt8], _ new: [UInt8], height: Int, wantReverse: Bool, topInset: Int = 0, bottomInset: Int = 0) -> (forward: Int?, reverse: Int?, confirmedByRows: Bool) {
    let result = displacementPairDetailed(old, new, height: height, wantReverse: wantReverse, topInset: topInset, bottomInset: bottomInset)
    return (result.forward, result.reverse, result.confirmedByRows)
}

/// 0 为未变化，nil 为无法可靠匹配；失败时不能跳过缺失内容继续追加。
func displacement(_ old: [UInt8], _ new: [UInt8], height: Int, topInset: Int = 0, bottomInset: Int = 0) -> Int? {
    guard height > 32, old.count == new.count, old.count == height * sampleWidth * 4 else { return nil }
    let (effTop, effBottom) = clampedBodyInsets(height: height, topInset: topInset, bottomInset: bottomInset)
    return old.withUnsafeBufferPointer { oldBuf in
        new.withUnsafeBufferPointer { newBuf in
            let o = oldBuf.baseAddress!
            let n = newBuf.baseAddress!
            let stat = stationaryErrors(o, n, height: height, topInset: effTop, bottomInset: effBottom)
            if stat.raw < 0.6 { return 0 }

            let maxShift = height - max(32, height / 20)
            let candidates: [Int]
            if maxShift <= 64 {
                candidates = Array(1...maxShift)
            } else {
                candidates = fftShortlistPair(o, n, height: height, maxShift: maxShift, wantReverse: false, topInset: effTop, bottomInset: effBottom).forward
            }
            if let fwd = evaluateCandidates(o, n, height: height, stationary: stat.raw, candidates: candidates, topInset: effTop, bottomInset: effBottom) {
                return fwd
            }
            if stat.trimmed < 0.6 { return 0 }
            return nil
        }
    }
}

/// 辅助计算给定整帧位移 d 时的全重叠区 90 分位误差（供 repeatedTailLength 做整帧防误剥校验）。
/// 避开已知顶/底固定栏，避免底部输入框拉高原始位移误差而诱发误剥。
private func fullOverlapScore(_ old: UnsafePointer<UInt8>, _ new: UnsafePointer<UInt8>, height: Int, shift d: Int, topInset: Int = 0, bottomInset: Int = 0, cols: Range<Int> = defaultSampleColumns) -> Double {
    let minRow = max(4, topInset)
    let limit = height - d - max(4, bottomInset)
    guard d >= 0, limit > minRow + 8 else { return .infinity }
    var errors: [Double] = []
    errors.reserveCapacity(96)
    let rowStep = max(1, (limit - minRow) / 90)
    var row = minRow
    while row < limit {
        if rowDetailPtr(new, row, cols: cols) > 12 {
            errors.append(rowErrorPtr(old, row + d, new, row, cols: cols))
        }
        row += rowStep
    }
    guard errors.count >= 8 else { return .infinity }
    errors.sort()
    let count = max(8, errors.count * 9 / 10)
    var sum = 0.0
    for i in 0..<count { sum += errors[i] }
    return sum / Double(count)
}

/// 位移匹配在近似周期内容（信息流卡片）上可能多走一个周期：d' = d_true + C。
/// 此时待追加正文条带（位于底部固定栏之上、长度 shift 行）的开头 δ = C 行与参考帧对应正文末尾 δ 行
/// 是同一段文档内容。返回重复段长度 δ；0 表示条带确属新内容，不应剥离。
func repeatedTailLength(_ data: [UInt8], _ reference: [UInt8], height: Int, shift: Int, topInset: Int = 0, bottomInset: Int = 0, cols: Range<Int> = defaultSampleColumns) -> Int {
    guard shift >= 12, shift < height, height > 32,
          data.count == reference.count, data.count == height * sampleWidth * 4 else { return 0 }
    let (effTop, effBottom) = clampedBodyInsets(height: height, topInset: topInset, bottomInset: bottomInset)
    let bodyEnd = height - effBottom
    guard shift < bodyEnd - effTop else { return 0 }
    return data.withUnsafeBufferPointer { dataBuf in
        reference.withUnsafeBufferPointer { refBuf in
            let dPtr = dataBuf.baseAddress!
            let rPtr = refBuf.baseAddress!
            var originalScore: Double?
            var delta = 8 // 更短的周期重复在视觉上不可见，不剥离
            while delta <= shift {
                let block = min(delta, 24, shift)
                // 条带至少一半行要有真实细节；整段空白或分隔带不能当重复证据。
                var textured = 0
                for i in 0..<block where rowDetailPtr(dPtr, bodyEnd - shift + i, cols: cols) > 12 { textured += 1 }
                if textured >= block / 2 {
                    var sum = 0.0
                    var rejected = false
                    for i in 0..<block {
                        sum += rowErrorPtr(rPtr, bodyEnd - delta + i, dPtr, bodyEnd - shift + i, cols: cols)
                        if sum > 2.5 * Double(block) { rejected = true; break } // 和单调增，最终均值必然超阈
                    }
                    if !rejected, sum / Double(block) < 2.5 {
                        // 整帧重叠守卫：若真的多走了一个周期 δ，则修正后位移 dNew = shift - delta
                        // 必须在纯正文重叠区高度吻合（误差 < 5 且不差于原 shift）。
                        // 避免因空行或竖向分隔线误删正文。
                        let orig = originalScore ?? {
                            let s = fullOverlapScore(rPtr, dPtr, height: height, shift: shift, topInset: effTop, bottomInset: effBottom, cols: cols)
                            originalScore = s
                            return s
                        }()
                        let dNew = shift - delta
                        let corrected = fullOverlapScore(rPtr, dPtr, height: height, shift: dNew, topInset: effTop, bottomInset: effBottom, cols: cols)
                        if corrected < 5.0 && corrected <= orig + 0.25 {
                            return delta
                        }
                    }
                }
                delta += 1
            }
            return 0
        }
    }
}
func framesAgree(_ a: [UInt8], _ b: [UInt8], height: Int) -> Bool {
    guard a.count == b.count, a.count == height * sampleWidth * 4, height > 0 else { return false }
    let step = max(1, height / 80)
    var errors: [Double] = []
    errors.reserveCapacity((height + step - 1) / step)
    a.withUnsafeBufferPointer { ab in
        b.withUnsafeBufferPointer { bb in
            let ap = ab.baseAddress!
            let bp = bb.baseAddress!
            var r = 0
            while r < height {
                errors.append(rowErrorPtr(ap, r, bp, r))
                r += step
            }
        }
    }
    errors.sort()
    let count = max(1, errors.count * 9 / 10)
    var sum = 0.0
    for i in 0..<count { sum += errors[i] }
    return sum / Double(count) < 1.0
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
/// 仅追加新露出的底部像素；保留给既有单元测试与微基准直接调用。
func appendFrame(_ image: CGImage, shift: Int, parts: inout [CGImage]) -> Bool {
    guard shift > 0, shift < image.height,
          let first = parts.first, first.width == image.width,
          let addition = image.cropping(to:CGRect(x:0,y:image.height-shift,width:image.width,height:shift)) else { return false }
    parts.append(addition)
    return true
}

/// 检测视口底部固定悬浮元素（如“回到底部”圆钮、底部输入框/浮层栏）占据的高度（像素行）。
/// 两阶段扫描：
/// 1. 从视口底边向上扫出底部主固定栏（遇连续 6 行滚动正文即停，防跨正文误报表格竖线）；
/// 2. 若已检出底部栏，在其顶边上方 96px 缝隙内继续探测“紧邻底栏的孤立悬浮按钮”（如聊天输入框上方的居中「↓」圆钮）：
///    要求横向连续静态团块 ≥ 2 采样列、连续 ≥ 3 行、且具有封闭上边界（按钮自身高度 ≤ 110px），
///    既能把遮挡文字的小圆钮纳入底部避让，又不会误伤贯穿正文的表格竖线。
func detectBottomOverlay(_ old: [UInt8], _ new: [UInt8], height: Int, shift: Int, cols: Range<Int> = defaultSampleColumns) -> Int {
    guard shift > 0, shift < height, height > 48,
          old.count == new.count, old.count == height * sampleWidth * 4 else { return 0 }
    let maxScan = min(height / 3, min(440, height - shift))
    guard maxScan >= 8 else { return 0 }
    let minY = height - maxScan
    let rowStride = sampleWidth * 4
    var topMostOverlayRow: Int?
    var overlayRun = 0
    var scrollBodyRun = 0
    old.withUnsafeBufferPointer { oldBuf in
        new.withUnsafeBufferPointer { newBuf in
            guard let o = oldBuf.baseAddress, let n = newBuf.baseAddress else { return }

            func scanRow(_ y: Int, movedThreshold: Int) -> (overlayHits: Int, maxContiguousOverlay: Int, scrollHits: Int) {
                let rowOff = y * rowStride
                let movedOff = (y - shift) * rowStride
                var overlayHits = 0
                var curContig = 0
                var maxContig = 0
                var scrollHits = 0
                for x in cols.lowerBound..<cols.upperBound {
                    let p = rowOff + x * 4
                    let mp = movedOff + x * 4
                    let staticDiff = max(abs(Int(o[p]) - Int(n[p])),
                                         max(abs(Int(o[p + 1]) - Int(n[p + 1])), abs(Int(o[p + 2]) - Int(n[p + 2]))))
                    let movedDiff = max(abs(Int(o[p]) - Int(n[mp])),
                                        max(abs(Int(o[p + 1]) - Int(n[mp + 1])), abs(Int(o[p + 2]) - Int(n[mp + 2]))))
                    if staticDiff <= 6 && movedDiff >= movedThreshold {
                        overlayHits += 1
                        curContig += 1
                        if curContig > maxContig { maxContig = curContig }
                    } else {
                        curContig = 0
                        if staticDiff >= 20 && movedDiff <= 8 {
                            scrollHits += 1
                        }
                    }
                }
                return (overlayHits, maxContig, scrollHits)
            }

            // 阶段 1：扫描底部主固定栏（输入框 / 底部浮条 / 无底栏时的贴底悬浮钮）
            var y = height - 1
            while y >= minY {
                let row = scanRow(y, movedThreshold: 24)
                if row.overlayHits >= 2 {
                    overlayRun += 1
                    scrollBodyRun = 0
                    if overlayRun >= 3 {
                        topMostOverlayRow = y
                    }
                } else {
                    overlayRun = 0
                    if row.scrollHits >= 4 {
                        scrollBodyRun += 1
                        // 已扫到固定栏后遇到连续 6 行滚动正文即停止；
                        // 若尚未扫到固定栏，保留距底边 80px 的悬浮按钮边距窗口，超出后再遇连续正文即停。
                        let pastFloatingMargin = (height - 1 - y) > 80
                        if scrollBodyRun >= 6 && (topMostOverlayRow != nil || pastFloatingMargin) {
                            break
                        }
                    } else {
                        scrollBodyRun = 0
                    }
                }
                y -= 1
            }

            // 阶段 2：在底部主固定栏上方有限缝隙内探测孤立悬浮小按钮（例如输入框上方的「↓ 回到最新」圆钮）
            if let baseTop = topMostOverlayRow {
                let maxGapAboveBar = 96
                let maxButtonHeight = 110
                let probeStopY = max(minY, baseTop - maxGapAboveBar - maxButtonHeight - 10)
                var py = baseTop - 1
                var clusterRun = 0
                var clusterBottom: Int?
                var clusterTop: Int?
                var clearAboveRun = 0

                while py >= probeStopY {
                    let row = scanRow(py, movedThreshold: 20)
                    if row.maxContiguousOverlay >= 2 {
                        if clusterBottom == nil {
                            // 仅接受紧邻底部栏上方 maxGapAboveBar 内的悬浮按钮
                            if baseTop - py > maxGapAboveBar { break }
                            clusterBottom = py
                        }
                        clusterRun += 1
                        clearAboveRun = 0
                        if clusterRun >= 3 {
                            clusterTop = py
                        }
                        if let bot = clusterBottom, bot - py > maxButtonHeight {
                            // 高度超出普通悬浮按钮上限，可能是贯穿正文的大块静态结构，放弃本次团块
                            clusterTop = nil
                            break
                        }
                    } else {
                        if let top = clusterTop, let bot = clusterBottom {
                            clearAboveRun += 1
                            // 上方出现连续 6 行无静态团块，确认该按钮具有封闭上边界
                            if clearAboveRun >= 6 && (bot - top) <= maxButtonHeight {
                                topMostOverlayRow = top
                                break
                            }
                        } else {
                            clusterRun = 0
                            clusterBottom = nil
                            if baseTop - py > maxGapAboveBar { break }
                        }
                    }
                    py -= 1
                }
            }
        }
    }
    guard let top = topMostOverlayRow else { return 0 }
    // 向上留 8 行余量覆盖按钮/输入框柔和投影。
    return min(maxScan, height - top + 8)
}

/// 检测视口顶部固定栏（如标题栏、导航栏、标签栏）占据的高度（像素行）。
/// 从视口顶边向下扫描，一旦遇到连续 6 行随滚动移动的正文行即立刻停止，绝不跨过正文误报表格竖线。
func detectTopOverlay(_ old: [UInt8], _ new: [UInt8], height: Int, shift: Int, cols: Range<Int> = defaultSampleColumns) -> Int {
    guard shift > 0, shift < height, height > 48,
          old.count == new.count, old.count == height * sampleWidth * 4 else { return 0 }
    let maxScan = min(height / 5, min(240, height - shift))
    guard maxScan >= 8 else { return 0 }
    let rowStride = sampleWidth * 4
    var bottomMostOverlayRow: Int?
    var overlayRun = 0
    var scrollBodyRun = 0
    old.withUnsafeBufferPointer { oldBuf in
        new.withUnsafeBufferPointer { newBuf in
            guard let o = oldBuf.baseAddress, let n = newBuf.baseAddress else { return }
            for y in 0..<maxScan {
                let rowOff = y * rowStride
                let movedOff = (y + shift) * rowStride
                var overlayHits = 0
                var scrollHits = 0
                for x in cols.lowerBound..<cols.upperBound {
                    let p = rowOff + x * 4
                    let mp = movedOff + x * 4
                    let staticDiff = max(abs(Int(o[p]) - Int(n[p])),
                                         max(abs(Int(o[p + 1]) - Int(n[p + 1])), abs(Int(o[p + 2]) - Int(n[p + 2]))))
                    let movedDiff = max(abs(Int(n[p]) - Int(o[mp])),
                                        max(abs(Int(n[p + 1]) - Int(o[mp + 1])), abs(Int(n[p + 2]) - Int(o[mp + 2]))))
                    if staticDiff <= 6 && movedDiff >= 24 {
                        overlayHits += 1
                    } else if staticDiff >= 20 && movedDiff <= 8 {
                        scrollHits += 1
                    }
                }
                if overlayHits >= 2 {
                    overlayRun += 1
                    scrollBodyRun = 0
                    if overlayRun >= 3 {
                        bottomMostOverlayRow = y
                    }
                } else {
                    overlayRun = 0
                    if scrollHits >= 4 {
                        scrollBodyRun += 1
                        // 已扫到顶部栏后遇到连续 6 行滚动正文即停止；
                        // 若顶边 24px 内未出现顶部栏且已进入连续正文，直接停止。
                        if scrollBodyRun >= 6 && (bottomMostOverlayRow != nil || y > 24) {
                            break
                        }
                    } else {
                        scrollBodyRun = 0
                    }
                }
            }
        }
    }
    guard let bottom = bottomMostOverlayRow else { return 0 }
    // 向下留 8 行余量覆盖顶部栏底部分割线/投影。
    return min(maxScan, bottom + 1 + 8)
}

/// 已提交的前缀 + 当前视口的未提交后缀。正向和反向拼接都保留完整的末屏底部。
struct StitchAssembler {
    private(set) var committedParts: [CGImage] = []
    private(set) var tailImage: CGImage?
    private(set) var tailCommittedY: Int = 0
    private(set) var topInset: Int = 0
    private(set) var bottomInset: Int = 0
    private var recentTopDetections: [Int] = []
    private(set) var totalHeight: Int = 0
    private var firstImage: CGImage?
    private var sealedHeights: [Int] = []
    private var sealedHeight: Int { sealedHeights.reduce(0, +) }
    var scrollOffset: Int { sealedHeight + totalHeight - (tailImage?.height ?? 0) }

    var isEmpty: Bool { tailImage == nil }
    var partCount: Int { committedParts.count + (tailImage == nil ? 0 : 1) }

    mutating func reset() {
        self = StitchAssembler()
    }

    mutating func start(with first: CGImage) {
        reset()
        firstImage = first
        tailImage = first
        totalHeight = first.height
    }

    /// 位移为零时仍可收到按钮淡出后的清晰帧，不改变接缝或高度。
    mutating func refreshTail(_ image: CGImage) -> Bool {
        guard let tail = tailImage, tail.width == image.width, tail.height == image.height else { return false }
        if firstImage === tail { firstImage = image }
        tailImage = image
        return true
    }

    // 封存后仍用文档绝对位置。大幅回甩只需解码包含新接缝的分段。
    func segmentsToReopen(reversing shift: Int) -> Int {
        guard let tail = tailImage, shift > 0 else { return 0 }
        if shift >= scrollOffset { return sealedHeights.count }
        var remaining = totalHeight - shift
        var count = 0
        for height in sealedHeights.reversed() {
            if remaining >= tail.height - tail.height / 2 { break }
            count += 1
            remaining += height
        }
        return count
    }

    func needsPreviousSegment(reversing shift: Int) -> Bool {
        segmentsToReopen(reversing: shift) > 0
    }

    /// 相邻帧回退受视口高度限制。只有已核实的历史锚点才能跨屏定位。
    mutating func rewind(to image: CGImage, shift: Int, restoring segment: CGImage? = nil,
                         viaAnchor: Bool = false) -> Bool {
        guard let tail = tailImage, image.width == tail.width, image.height == tail.height,
              shift > 0, (shift < image.height || viaAnchor), let firstImage else { return false }
        let count = segmentsToReopen(reversing: shift)
        if count > 0 {
            guard let segment, segment.width == image.width,
                  segment.height == sealedHeights[sealedHeights.count - count] else { return false }
        } else if segment != nil { return false }
        let height = image.height
        let target = scrollOffset - shift
        if target <= 0 {
            start(with: target == 0 ? image : firstImage)
            return true
        }
        let origin = target - sealedHeights.dropLast(count).reduce(0, +)
        let remaining = origin + height
        var parts = count > 1 ? [] : committedParts
        if let segment { parts.insert(segment, at: 0) }
        let oldBoundary = (segment?.height ?? 0) + (count > 1 ? 0 : totalHeight - height + tailCommittedY)
        // 只缩短前缀，避免把新帧的固定标题或滚动按钮带入已确认的正文。
        let boundary = oldBoundary <= origin + height / 2 ? oldBoundary : max(0, origin + height / 3)
        guard boundary >= 0, boundary >= origin, boundary - origin < height else { return false }
        var end = oldBoundary
        while end > boundary {
            guard let last = parts.popLast() else { return false }
            end -= last.height
            if end < boundary {
                guard let prefix = last.cropping(to: CGRect(x: 0, y: 0, width: last.width, height: boundary - end)) else { return false }
                parts.append(prefix)
            }
        }
        committedParts = parts
        sealedHeights.removeLast(count)
        tailImage = image
        tailCommittedY = boundary - origin
        totalHeight = remaining
        return true
    }

    @discardableResult
    mutating func append(_ image: CGImage, shift: Int, detectedBottomInset: Int = 0, detectedTopInset: Int = 0) -> Bool {
        guard shift > 0, shift < image.height,
              let tail = tailImage, tail.width == image.width, tail.height == image.height else { return false }
        if detectedBottomInset > 0 {
            bottomInset = max(bottomInset, min(detectedBottomInset, min(image.height / 3, 440)))
        }
        let clampedTop = detectedTopInset > 0 ? min(detectedTopInset, min(image.height / 5, 240)) : 0
        // 顶部栏采用近 4 步次大值确认与自然回落：单次短暂吸顶/误检仅保护当前帧接缝，
        // 不会永久锁死 topInset 压缩后续整场匹配的有效重叠带；真正持久的顶部栏第 2 步起立即生效。
        let frameTopInset = max(topInset, clampedTop)
        recentTopDetections.append(clampedTop)
        if recentTopDetections.count > 4 { recentTopDetections.removeFirst() }
        if recentTopDetections.count >= 2 {
            let sortedTop = recentTopDetections.sorted(by: >)
            topInset = sortedTop[1]
        }
        // 96 列采样可能只命中白底圆钮的一小段，甚至只看到输入框。
        // 在可用重叠正文中部交接，给两侧都留出余量，不沿检测到的按钮边缘下刀。
        let start = shift + frameTopInset
        // 大步滚动时重叠区较窄，仍优先避开下方四分之一，并给新帧顶部留出空间。
        let reserve = min(image.height / 4, max(0, image.height - start) * 3 / 4)
        let end = image.height - max(bottomInset, reserve)
        // 以可用正文的 30%～65% 作为接缝复用区。小步滚动只更新尾帧，
        // 大步滚动回到实际重叠的中部，仍预留约四分之一屏躲开浮钮。
        let span = max(0, end - frameTopInset)
        let bandLow = frameTopInset + span * 3 / 10
        let bandHigh = frameTopInset + span * 65 / 100
        let middle = start + max(0, end - start) / 2
        let keepSeam = tailCommittedY - shift >= bandLow && tailCommittedY <= end
        let oldY = keepSeam ? tailCommittedY : min(image.height, max(tailCommittedY, bandHigh, middle))
        let newY = oldY - shift
        if oldY > tailCommittedY {
            let stripHeight = oldY - tailCommittedY
            guard let strip = tail.cropping(to: CGRect(x: 0, y: tailCommittedY, width: tail.width, height: stripHeight)) else { return false }
            committedParts.append(strip)
        }
        tailImage = image
        tailCommittedY = newY
        totalHeight += shift
        return true
    }

    /// HUD 和导出共用同一段尾帧，回退后也使用相同的接缝。
    var tailStrip: CGImage? {
        guard let tail = tailImage, tailCommittedY > 0 else { return tailImage }
        return tail.cropping(to: CGRect(x: 0, y: tailCommittedY, width: tail.width, height: tail.height - tailCommittedY))
    }

    func allParts() -> [CGImage] {
        guard let tailStrip else { return committedParts }
        return committedParts + [tailStrip]
    }

    /// 封存当前已提交片段为独立分段（不动尾帧与底部避让状态），用于在超长截图时无感切段落盘。
    /// 在已提交区域末尾 `maxSearchFromBottom` 行内寻找最干净的留白/均匀行下刀，避免把文字拦腰切开；
    /// 切缝以下的少量行顺延到下一段开头，保证像素总数严格守恒、零丢行零重复。
    mutating func sealSegment(maxSearchFromBottom: Int = 300) -> [CGImage]? {
        let committedHeight = committedParts.reduce(0) { $0 + $1.height }
        guard committedHeight >= 64 else { return nil }
        let splitY = findBlankSplitRow(in: committedParts, committedHeight: committedHeight, maxSearchFromBottom: maxSearchFromBottom)
        guard splitY >= 32, splitY <= committedHeight else { return nil }

        var sealed: [CGImage] = []
        var carry: [CGImage] = []
        var cursor = 0
        for part in committedParts {
            let next = cursor + part.height
            if next <= splitY {
                sealed.append(part)
            } else if cursor >= splitY {
                carry.append(part)
            } else {
                let topH = splitY - cursor
                let botH = next - splitY
                if topH > 0, let top = part.cropping(to: CGRect(x: 0, y: 0, width: part.width, height: topH)) {
                    sealed.append(top)
                }
                if botH > 0, let bot = part.cropping(to: CGRect(x: 0, y: topH, width: part.width, height: botH)) {
                    carry.append(bot)
                }
            }
            cursor = next
        }
        guard !sealed.isEmpty else { return nil }
        committedParts = carry
        totalHeight -= splitY
        sealedHeights.append(splitY)
        return sealed
    }
}

/// 将从上到下排列的图像条带拼接为单张 24-bit 不透明 RGB CGImage（去掉无用 Alpha 通道，PNG 体积直降 ~20%）。
/// 当所有条带均为相同 32bpp 内存布局时走按行 memcpy 快速路径，比逐片段 CGContext.draw 快 2–5×。
func stitchParts(_ parts: [CGImage]) -> CGImage? {
    guard let first = parts.first else { return nil }
    let width = first.width
    let totalH = parts.reduce(0) { $0 + $1.height }
    guard totalH > 0, width > 0 else { return nil }

    let alpha0 = first.alphaInfo
    let order0 = first.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
    let isRGBA0 = first.bitsPerComponent == 8 && first.bitsPerPixel == 32 &&
        (alpha0 == .premultipliedLast || alpha0 == .last || alpha0 == .noneSkipLast) && order0 == 0
    let isBGRA0 = first.bitsPerComponent == 8 && first.bitsPerPixel == 32 &&
        (alpha0 == .premultipliedFirst || alpha0 == .first || alpha0 == .noneSkipFirst) && order0 == CGBitmapInfo.byteOrder32Little.rawValue

    if isRGBA0 || isBGRA0 {
        let cs0 = first.colorSpace
        let uniform = parts.allSatisfy { p in
            p.width == width && p.bitsPerComponent == 8 && p.bitsPerPixel == 32 &&
            p.colorSpace == cs0 &&
            (p.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue) == order0 &&
            (isRGBA0
                ? (p.alphaInfo == .premultipliedLast || p.alphaInfo == .last || p.alphaInfo == .noneSkipLast)
                : (p.alphaInfo == .premultipliedFirst || p.alphaInfo == .first || p.alphaInfo == .noneSkipFirst))
        }
        if uniform {
            let dstBPR = width * 4
            let totalBytes = dstBPR * totalH
            let dstBase = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 16)
            var dstY = 0
            var copiedAll = true
            for part in parts {
                guard let cfData = part.dataProvider?.data,
                      let srcBase = CFDataGetBytePtr(cfData) else {
                    copiedAll = false
                    break
                }
                let srcBPR = part.bytesPerRow
                let needed = (part.height - 1) * srcBPR + dstBPR
                guard CFDataGetLength(cfData) >= needed else {
                    copiedAll = false
                    break
                }
                let dstSlice = dstBase.advanced(by: dstY * dstBPR)
                if srcBPR == dstBPR {
                    memcpy(dstSlice, srcBase, dstBPR * part.height)
                } else {
                    for row in 0..<part.height {
                        memcpy(dstSlice.advanced(by: row * dstBPR),
                               srcBase.advanced(by: row * srcBPR),
                               dstBPR)
                    }
                }
                dstY += part.height
            }
            if copiedAll {
                let outBitmapInfo: CGBitmapInfo = isRGBA0
                    ? CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
                    : CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
                let cs = first.colorSpace ?? CGColorSpaceCreateDeviceRGB()
                if let provider = CGDataProvider(dataInfo: nil, data: dstBase, size: totalBytes, releaseData: { _, ptr, _ in
                    UnsafeMutableRawPointer(mutating: ptr).deallocate()
                }) {
                    if let img = CGImage(
                        width: width,
                        height: totalH,
                        bitsPerComponent: 8,
                        bitsPerPixel: 32,
                        bytesPerRow: dstBPR,
                        space: cs,
                        bitmapInfo: outBitmapInfo,
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: false,
                        intent: .defaultIntent
                    ) {
                        return img
                    }
                    // provider 已接管 dstBase 释放权，此处不再重复释放。
                } else {
                    dstBase.deallocate()
                }
            } else {
                dstBase.deallocate()
            }
        }
    }

    guard let ctx = CGContext(data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: 0, space: first.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        return nil
    }
    ctx.interpolationQuality = .none
    ctx.setShouldAntialias(false)
    ctx.setBlendMode(.copy)
    var y = totalH
    for part in parts {
        y -= part.height
        ctx.draw(part, in: CGRect(x: 0, y: y, width: width, height: part.height))
    }
    return ctx.makeImage()
}

/// 在 `parts` 末尾 `maxSearchFromBottom` 行内寻找最干净的水平留白行（行内方差最小且与上下相邻行一致），
/// 返回从 `parts` 顶部起算的切割行号 `splitY`。
func findBlankSplitRow(in parts: [CGImage], committedHeight: Int, maxSearchFromBottom: Int = 300) -> Int {
    guard committedHeight > 64 else { return committedHeight }
    let windowH = min(maxSearchFromBottom, committedHeight - 32)
    guard windowH >= 4 else { return committedHeight }
    let winStart = committedHeight - windowH

    var buf = [UInt8](repeating: 0, count: sampleWidth * windowH * 4)
    let ok = buf.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let ctx = CGContext(data: base, width: sampleWidth, height: windowH, bitsPerComponent: 8, bytesPerRow: sampleWidth * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return false
        }
        ctx.interpolationQuality = .none
        var cursor = 0
        for part in parts {
            let next = cursor + part.height
            let ov0 = max(cursor, winStart)
            let ov1 = min(next, committedHeight)
            if ov1 > ov0 {
                let cropH = ov1 - ov0
                if let sub = (ov0 == cursor && ov1 == next)
                    ? part
                    : part.cropping(to: CGRect(x: 0, y: ov0 - cursor, width: part.width, height: cropH)) {
                    // CGContext 原点在左下角：文档底边 committedHeight 对应 y=0。
                    ctx.draw(sub, in: CGRect(x: 0, y: committedHeight - ov1, width: sampleWidth, height: cropH))
                }
            }
            cursor = next
        }
        return true
    }
    guard ok else { return committedHeight }

    let x0 = 6
    let x1 = sampleWidth - 6
    let cols = max(1, x1 - x0)
    let rowStride = sampleWidth * 4

    func rowSpread(_ r: Int) -> Double {
        let base = r * rowStride
        var sumR = 0, sumG = 0, sumB = 0
        for x in x0..<x1 {
            let p = base + x * 4
            sumR += Int(buf[p]); sumG += Int(buf[p + 1]); sumB += Int(buf[p + 2])
        }
        let mR = sumR / cols, mG = sumG / cols, mB = sumB / cols
        var dev = 0
        for x in x0..<x1 {
            let p = base + x * 4
            dev += abs(Int(buf[p]) - mR) + abs(Int(buf[p + 1]) - mG) + abs(Int(buf[p + 2]) - mB)
        }
        return Double(dev) / Double(cols * 3)
    }

    func rowPairDiff(_ r1: Int, _ r2: Int) -> Double {
        let b1 = r1 * rowStride, b2 = r2 * rowStride
        var diff = 0
        for x in x0..<x1 {
            let p1 = b1 + x * 4, p2 = b2 + x * 4
            diff += abs(Int(buf[p1]) - Int(buf[p2]))
                + abs(Int(buf[p1 + 1]) - Int(buf[p2 + 1]))
                + abs(Int(buf[p1 + 2]) - Int(buf[p2 + 2]))
        }
        return Double(diff) / Double(cols * 3)
    }

    var bestR = windowH - 1
    var bestScore = Double.infinity
    for r in 0..<windowH {
        let s = rowSpread(r)
        let up = r > 0 ? rowPairDiff(r, r - 1) : 0
        let dn = r + 1 < windowH ? rowPairDiff(r, r + 1) : 0
        let score = s + 0.5 * (up + dn) * 0.5
        // 同等干净的留白行优先取靠下的，让每段尽量饱满。
        if score <= bestScore + 0.15 {
            if score < bestScore || r > bestR {
                bestScore = min(bestScore, score)
                bestR = r
            }
        }
    }
    return winStart + bestR
}

// Convert desktop coordinates into the target window's capture coordinates.
// edgeTolerance 与框选 UI 越界容差对齐，允许贴边误差向窗口内收敛而不误拒合法选区。
func windowCrop(selection: CGRect, window: CGRect, edgeTolerance: CGFloat = 0) -> CGRect? {
    guard selection.width > 0, selection.height > 0 else { return nil }
    let tol = max(0, edgeTolerance)
    let allowed = tol > 0 ? window.insetBy(dx: -tol, dy: -tol) : window
    guard allowed.contains(selection) else { return nil }
    let clamped = tol > 0 ? selection.intersection(window) : selection
    guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
    return clamped.offsetBy(dx: -window.minX, dy: -window.minY)
}

// Round both edges once; window capture itself is never scaled to a fractional crop.
func capturePixelCrop(_ crop: CGRect, window: CGSize, pixels: CGSize) -> CGRect {
    let sx = pixels.width / window.width, sy = pixels.height / window.height
    let x = (crop.minX*sx).rounded(), y = (crop.minY*sy).rounded()
    return CGRect(x:x,y:y,width:(crop.maxX*sx).rounded()-x,height:(crop.maxY*sy).rounded()-y)
}
