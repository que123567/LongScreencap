import Cocoa
import ScreenCaptureKit

func makeTest(_ offset: Int) -> CGImage {
 let w = 200, h = 300
 var bytes = [UInt8](repeating:255,count:w*h*4)
 for y in 0..<h { for x in 0..<w { for c in 0..<3 { bytes[(y*w+x)*4+c] = UInt8(((UInt64(y+offset+1) &* 6364136223846793005 &+ UInt64(x+1) &* 1442695040888963407) >> (32+c*8)) & 255) } } }
 let provider = CGDataProvider(data:Data(bytes) as CFData)!
 return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}
let a = makeTest(0), b = makeTest(83)
assert(displacement(pixels(a),pixels(a),height:300) == 0)
assert(displacement(pixels(a),pixels(b),height:300) == 83, "Wrong shift or orientation")
let strip = b.cropping(to:CGRect(x:0,y:217,width:200,height:83))!
assert(pixels(strip) == Array(pixels(b).suffix(83*sampleWidth*4)))
print("PASS: stationary, exact scroll displacement, bottom strip orientation")

for offset in [1, 20, 75, 149, 200] { assert(displacement(pixels(makeTest(0)), pixels(makeTest(offset)), height:300) == offset) }
print("PASS: small, partial and large forward scroll steps")

// A tall document with a fixed header and an opaque fixed composer, like the report.
func document(_ offset: Int, height: Int = 300, chrome: Bool = false) -> CGImage {
    let width = 200
    var bytes = [UInt8](repeating:255,count:width*height*4)
    for y in 0..<height {
        let fixed = chrome && (y < 24 || y >= 240)
        let row = fixed ? y+9000 : y+offset
        for x in 0..<width {
            var hash = UInt64(row+1) &* 6364136223846793005 &+ UInt64(x+1) &* 1442695040888963407
            hash ^= hash >> 23
            for c in 0..<3 { bytes[(y*width+x)*4+c] = UInt8((hash >> (c*8)) & 255) }
        }
    }
    return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}

for offsets in [[0,180,360,540,720,900], [0,1,21,70,150,200,400], [0,40,80,120,160,200,240,280,320,360,400]] {
    var parts = [document(0)]
    for i in 1..<offsets.count {
        let frame = document(offsets[i])
        let shift = displacement(pixels(document(offsets[i-1])),pixels(frame),height:300)
        assert(shift == offsets[i]-offsets[i-1])
        assert(appendFrame(frame,shift:shift!,parts:&parts))
    }
    let expected = document(0,height:300+offsets.last!)
    assert(parts.flatMap { pixels($0) } == pixels(expected), "Missing or duplicated selected content")
    let h = parts.reduce(0) { $0+$1.height }
    let canvas = CGContext(data:nil,width:200,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    var y = h
    for part in parts { y -= part.height; canvas.draw(part,in:CGRect(x:0,y:y,width:200,height:part.height)) }
    assert(pixels(canvas.makeImage()!) == pixels(expected))
}
var unchanged = [document(0)]
assert(!appendFrame(document(10),shift:0,parts:&unchanged))
assert(!appendFrame(document(10),shift:300,parts:&unchanged))
assert(unchanged.count == 1)
assert(displacement(pixels(document(0)),pixels(document(1700)),height:300) == nil)
print("PASS: variable scroll steps; 11-frame pure content reconstruction; exact first and last rows; export; invalid input")

assert(framesAgree(pixels(document(0)),pixels(document(0)),height:300))
assert(!framesAgree(pixels(document(0)),pixels(document(3)),height:300))
var recovery = ScrollRecovery()
assert(abs(recovery.backtrackFraction()! - (0.50/6)) < 0.0001)
recovery.recovered()
assert(abs(recovery.fraction - 0.35) < 0.0001 && recovery.attempts == 0)
for _ in 0..<3 { assert(recovery.backtrackFraction() != nil) }
assert(recovery.backtrackFraction() == nil)
// Overscroll has insufficient overlap; a bounded reverse step restores a valid match.
assert(displacement(pixels(document(0)),pixels(document(285)),height:300) == nil)
assert(displacement(pixels(document(0)),pixels(document(210)),height:300) == 210)
print("PASS: moving frames rejected; static frames accepted; overscroll recovery; reduced step; three-attempt bound")

var blinking = pixels(document(0))
for i in 0..<(sampleWidth*4*5) { blinking[i] = 255 }
assert(framesAgree(pixels(document(0)),blinking,height:300))
assert(displacement(pixels(document(0)),pixels(document(240)),height:300) == 240)
print("PASS: small animated area does not block stability; 80 percent displacement matches")

// Continuous manual scrolling must keep extending beyond the reported 2500/5000 px.
var longParts = [document(0)]
var lastData = pixels(longParts[0])
for offset in stride(from: 45, through: 6300, by: 45) {
    let frame = document(offset)
    let next = pixels(frame)
    assert(displacement(lastData, next, height: 300) == 45)
    assert(appendFrame(frame, shift: 45, parts: &longParts))
    lastData = next
}
assert(longParts.flatMap { pixels($0) } == pixels(document(0, height: 6600)))
print("PASS: 140 consecutive scroll frames reconstruct 6600 px without gaps")

// Large frames can recover from fast scrolling with only 5 percent overlap.
for shift in [900, 930, 950] {
    assert(displacement(pixels(document(0,height:1000)), pixels(document(shift,height:1000)), height:1000) == shift)
}
assert(displacement(pixels(document(0,height:1000)), pixels(document(1000,height:1000)), height:1000) == nil)
print("PASS: 90-95 percent scroll matches; missing overlap remains rejected")

let targetBounds = CGRect(x: -1440, y: 120, width: 1200, height: 900)
assert(windowCrop(selection:CGRect(x:-1400,y:180,width:800,height:600),window:targetBounds) == CGRect(x:40,y:60,width:800,height:600))
assert(windowCrop(selection:CGRect(x:-1500,y:180,width:800,height:600),window:targetBounds) == nil)
print("PASS: window-relative crop and out-of-window selection rejection")

// Fractional selections are rounded once to a pixel-aligned crop, without resampling.
let pixelCrop = capturePixelCrop(CGRect(x:10.25,y:20.25,width:100.5,height:80.5),window:CGSize(width:400,height:300),pixels:CGSize(width:800,height:600))
assert(pixelCrop == CGRect(x:21,y:41,width:201,height:161))
let fullWindow = document(0,height:600)
let integralCrop = capturePixelCrop(CGRect(x:0,y:20.25,width:100,height:80.5),window:CGSize(width:100,height:300),pixels:CGSize(width:200,height:600))
let croppedWindow = fullWindow.cropping(to:integralCrop)!
assert(pixels(croppedWindow) == pixels(document(41,height:161)), "Crop must preserve every selected pixel without adding border rows")
print("PASS: fractional selection converted to exact pixels without border rows")

// Check full-width source bytes too: the matcher downsamples horizontally, so
// comparing only pixels() could miss damage to individual original columns.
func sourceBytes(_ image: CGImage) -> [UInt8] {
    let data = image.dataProvider!.data! as Data
    return (0..<image.height).flatMap { row in
        Array(data[(row*image.bytesPerRow)..<(row*image.bytesPerRow+image.width*4)])
    }
}
assert(longParts.flatMap { sourceBytes($0) } == sourceBytes(document(0,height:6600)),
       "Every original pixel, including edge columns, must survive append")
print("PASS: full-resolution 6600 px reconstruction including both edge columns")

// Ambiguous content must never produce an invented positive displacement.
let blank = [UInt8](repeating:255,count:300*sampleWidth*4)
let darkerBlank = [UInt8](repeating:200,count:300*sampleWidth*4)
assert(displacement(blank,blank,height:300) == 0)
assert(displacement(blank,darkerBlank,height:300) == nil)
func repeatingRows(_ offset: Int) -> [UInt8] {
    let source = pixels(document(0))
    return (0..<300).flatMap { y in
        let row = (y+offset)%20
        return Array(source[(row*sampleWidth*4)..<((row+1)*sampleWidth*4)])
    }
}
assert(displacement(repeatingRows(0),repeatingRows(7),height:300) == nil,
       "Periodic rows have multiple equally plausible seams")
assert(displacement(pixels(document(83)),pixels(document(0)),height:300) == nil,
       "Backward scrolling must not append forward content")
print("PASS: blank changes, repeated patterns and backward scrolling rejected")

// Small RGB rendering noise should preserve a strong match; widespread changes
// must fail the stability check. Alpha is deliberately left unchanged.
var noisy = pixels(document(83))
for i in noisy.indices where i%4 != 3 { noisy[i] = UInt8(min(255,Int(noisy[i])+1)) }
assert(displacement(pixels(document(0)),noisy,height:300) == 83)
var changed = pixels(document(0))
for i in 0..<(150*sampleWidth*4) { changed[i] = 255 }
assert(!framesAgree(pixels(document(0)),changed,height:300))
print("PASS: slight rendering noise accepted and large changed area rejected")

let validData = pixels(document(0))
assert(displacement([],[],height:0) == nil)
assert(displacement(validData,Array(validData.dropLast()),height:300) == nil)
assert(displacement(validData,validData,height:32) == nil)
assert(!framesAgree(validData,Array(validData.dropLast()),height:300))
var rejectedParts = [document(0)]
let originalBytes = sourceBytes(rejectedParts[0])
for shift in [-1,0,300,301] {
    assert(!appendFrame(document(20),shift:shift,parts:&rejectedParts))
}
let narrow = document(20).cropping(to:CGRect(x:0,y:0,width:199,height:300))!
assert(!appendFrame(narrow,shift:20,parts:&rejectedParts))
var emptyParts: [CGImage] = []
assert(!appendFrame(document(20),shift:20,parts:&emptyParts))
assert(emptyParts.isEmpty && rejectedParts.count == 1 && sourceBytes(rejectedParts[0]) == originalBytes)
print("PASS: malformed inputs and rejected appends leave existing content intact")

// Exactly 32 rows of overlap is allowed for a 300-row viewport; one fewer isn't.
assert(displacement(pixels(document(0)),pixels(document(268)),height:300) == 268)
assert(displacement(pixels(document(0)),pixels(document(269)),height:300) == nil)
var boundedRecovery = ScrollRecovery(fraction:0.85)
boundedRecovery.recovered()
assert(boundedRecovery.fraction == 0.85, "Success without recovery must retain user distance")
for _ in 0..<12 {
    assert(boundedRecovery.backtrackFraction() != nil)
    boundedRecovery.recovered()
}
assert(boundedRecovery.fraction == 0.25 && boundedRecovery.attempts == 0)
assert(windowCrop(selection:targetBounds,window:targetBounds) == CGRect(origin:.zero,size:targetBounds.size))
assert(windowCrop(selection:CGRect(x:-1400,y:180,width:0,height:100),window:targetBounds) == nil)
print("PASS: exact overlap boundary, recovery distance floor and selection edges")

// Non-integer backing scales (e.g. 5K display at 1.67x) round each edge once.
let oddScale = capturePixelCrop(CGRect(x:10,y:20,width:100,height:80),window:CGSize(width:300,height:300),pixels:CGSize(width:500,height:500))
assert(oddScale == CGRect(x:17,y:33,width:166,height:134))
assert(capturePixelCrop(CGRect(x:0,y:0,width:300,height:300),window:CGSize(width:300,height:300),pixels:CGSize(width:500,height:500)) == CGRect(x:0,y:0,width:500,height:500))
print("PASS: non-integer scale crop rounds edges once; full window stays exact")

// Backtrack distance follows the already-reduced step after recovery.
var reducedRecovery = ScrollRecovery(fraction:0.60)
assert(abs(reducedRecovery.backtrackFraction()! - 0.10) < 0.0001)
reducedRecovery.recovered()
assert(abs(reducedRecovery.backtrackFraction()! - 0.07) < 0.0001)
print("PASS: backtrack step shrinks together with the reduced scroll distance")

// Manual review: scrolling back up never appends; the swapped-argument match
// only measures how far above the stitch tail the viewport sits.
var reviewParts = [document(0)]
assert(displacement(pixels(document(0)),pixels(document(120)),height:300) == 120)
assert(appendFrame(document(120),shift:120,parts:&reviewParts))
assert(displacement(pixels(document(120)),pixels(document(40)),height:300) == nil,
       "Up-scroll must never append")
assert(displacement(pixels(document(40)),pixels(document(120)),height:300) == 80,
       "Swapped match measures the distance above the stitch tail")
assert(displacement(pixels(document(120)),pixels(document(150)),height:300) == 30,
       "Scrolling back past the tail resumes forward stitching")
assert(reviewParts.count == 2, "Rejected up-scroll leaves captured content untouched")
print("PASS: up-scroll rejected, reverse distance measured, forward resume intact")

// Strictly periodic content stays ambiguous in the reverse direction too, so
// the app-level dual-direction check never sees a false up-scroll match.
assert(displacement(repeatingRows(7),repeatingRows(0),height:300) == nil)
print("PASS: periodic content rejected in both match directions")

// 近似周期内容（信息流卡片）上“多走一个周期”的重复拼接：displacement 会选出
// d'=d_true+C，把锚点末尾已拼接内容再拼一遍；repeatedTailLength 负责识别并剥掉。
// 每周期 60 行里 48 行是周期重复纹理、12 行（20%）是按绝对行号唯一的标记行：
// 标记行让错误的多周期候选在 90 分位过滤后仍留下足够误差通过歧义守卫（复现成因），
// 也让正确位移的条带因标记行对不上锚点末尾而绝不被误剥。
func periodicDocument(_ offset: Int, period: Int = 60, height: Int = 300) -> CGImage {
    let width = 200
    var bytes = [UInt8](repeating:255,count:width*height*4)
    for y in 0..<height {
        let row = y+offset
        let seed = row % period < period-12 ? row % period : row
        for x in 0..<width {
            var hash = UInt64(seed+1) &* 6364136223846793005 &+ UInt64(x+1) &* 1442695040888963407
            hash ^= hash >> 23
            for c in 0..<3 { bytes[(y*width+x)*4+c] = UInt8((hash >> (c*8)) & 255) }
        }
    }
    return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}

// 错误位移 90 = d_true 30 + 周期 60 的条带，开头 60 行与锚点末尾 60 行是同一段文档：识别出 δ=60。
assert(repeatedTailLength(pixels(periodicDocument(30)), pixels(periodicDocument(0)), height:300, shift:90) == 60,
       "Over-scroll by one period must expose the repeated tail")
// 正确位移的条带全是新内容（含唯一标记行，对不上锚点末尾），绝不误剥。
assert(repeatedTailLength(pixels(periodicDocument(30)), pixels(periodicDocument(0)), height:300, shift:30) == 0,
       "A correct shift must never be peeled")
// 非周期哈希内容任何位移都找不到重复段。
assert(repeatedTailLength(pixels(document(120)), pixels(document(0)), height:300, shift:120) == 0,
       "Non-periodic content has no repeated tail")
// 空白条带没有可辨识细节，被细节守卫拦下，不产生重复证据。
assert(repeatedTailLength(blank, blank, height:300, shift:100) == 0,
       "Blank bands carry no evidence of repetition")
// 位移不足 12 时不做周期剥离（更短的周期重复视觉上不可见）。
assert(repeatedTailLength(pixels(periodicDocument(2)), pixels(periodicDocument(0)), height:300, shift:10) == 0,
       "Shifts below 12 are never peeled")
// 20% 标记行使多周期候选（90/150/210）的 90 分位误差 > best+0.6，正确位移仍被唯一选出。
assert(displacement(pixels(periodicDocument(0)), pixels(periodicDocument(30)), height:300) == 30,
       "Correct shift on near-periodic content still passes the ambiguity guard")
// 反向（向上滚）匹配在近似周期内容上没有唯一接缝：d=30/90/150/210 的 90 分位误差
// 彼此接近（2.7~7.0），实测选出周期对齐的 210。此时正向也必然匹配，App 层双向消歧
// 会拦截（不追加）；单方向漏网的组合由 repeatedTailLength 剥离兜底。
assert(displacement(pixels(periodicDocument(30)), pixels(periodicDocument(0)), height:300) == 210,
       "Reverse match on near-periodic content stays ambiguous; app-level dual-direction check intercepts it")
print("PASS: repeated tail peel corrects one-period over-scroll without touching fresh content")

// 底部居中悬浮按钮（如聊天界面的“回到底部”圆形图标）回归测试：
// 中间帧底部存在固定悬浮按钮，最后一帧滚到底部后按钮消失；
// StitchAssembler 必须拼出与无按钮纯净文档逐字节完全一致的长图。
func documentWithFloatingButton(_ offset: Int, height: Int = 300, showButton: Bool) -> CGImage {
    let width = 200
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        let row = y + offset
        for x in 0..<width {
            var hash = UInt64(row + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
            hash ^= hash >> 23
            for c in 0..<3 { bytes[(y * width + x) * 4 + c] = UInt8((hash >> (c * 8)) & 255) }
        }
    }
    if showButton {
        // 底部居中 24x24 固定白色圆形按钮 + 深色边框（占据 y in 252..<276，距底 24~48px）
        for y in 252..<276 {
            for x in 88..<112 {
                let border = (y == 252 || y == 275 || x == 88 || x == 111)
                let v: UInt8 = border ? 40 : 250
                bytes[(y * width + x) * 4] = v
                bytes[(y * width + x) * 4 + 1] = v
                bytes[(y * width + x) * 4 + 2] = v
            }
        }
    }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

// 纯净文档和空白页面不应误报底部悬浮物。
assert(detectBottomOverlay(pixels(document(0)), pixels(document(40)), height: 300, shift: 40) == 0)
assert(detectBottomOverlay(blank, blank, height: 300, shift: 40) == 0)
// 带底部悬浮按钮的页面必须准确检出底部悬浮区高度（≥ 48px）。
let detectedInset = detectBottomOverlay(
    pixels(documentWithFloatingButton(0, showButton: true)),
    pixels(documentWithFloatingButton(40, showButton: true)),
    height: 300, shift: 40
)
assert(detectedInset >= 48 && detectedInset <= 100, "Expected bottom overlay inset in 48...100, got \(detectedInset)")

// 连续小步长（30px，模拟手动滚动）拼接 12 帧，最后一帧按钮消失：结果必须与纯净文档逐字节完全一致。
var cleanAssembler = StitchAssembler()
let startFrame = documentWithFloatingButton(0, showButton: true)
cleanAssembler.start(with: startFrame)
var prevOverlayData = pixels(startFrame)
for step in 1...12 {
    let isLast = step == 12
    let frame = documentWithFloatingButton(step * 30, showButton: !isLast)
    let data = pixels(frame)
    let shift = displacement(prevOverlayData, data, height: 300)
    assert(shift == 30, "Expected shift 30 with floating button, got \(String(describing: shift))")
    let overlay = detectBottomOverlay(prevOverlayData, data, height: 300, shift: shift!)
    assert(cleanAssembler.append(frame, shift: shift!, detectedBottomInset: overlay))
    prevOverlayData = data
}
assert(cleanAssembler.totalHeight == 300 + 12 * 30)
let expectedClean = documentWithFloatingButton(0, height: 300 + 12 * 30, showButton: false)
assert(cleanAssembler.allParts().flatMap { sourceBytes($0) } == sourceBytes(expectedClean),
       "Floating button must leave zero ghosts in stitched output")
print("PASS: bottom floating overlay detected and completely eliminated from stitched output")

// IDE 代码编辑器场景回归测试：
// 大面积纯白背景 + 左侧固定竖向浅灰分割线 + 42px 行距 + 空行/短行，
// 复现旧版 repeatedTailLength 在空行/短行处精准误剥 8px 吞字的 bug。
func ideCodeDocument(_ offset: Int, height: Int = 600, width: Int = 400) -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        let docY = y + offset
        let lineIdx = docY / 42
        let inLineY = docY % 42
        // 左侧固定竖向浅灰分割线（x = 40..42，RGB 210），让空行也满足 rowDetail > 12。
        for gx in 40..<42 {
            let p = (y * width + gx) * 4
            bytes[p] = 210; bytes[p+1] = 210; bytes[p+2] = 210
        }
        // 每 4 行留 1 个纯空行；文字仅占行内中间 18px（行间留白 24px），且每行长度与缩进唯一。
        let isBlankLine = (lineIdx % 4 == 3)
        if !isBlankLine && inLineY >= 12 && inLineY < 30 {
            // 左侧行号文字（x = 12..30）
            let numSeed = UInt64(lineIdx + 1) &* 2654435761
            for x in 12..<30 {
                if ((numSeed >> UInt64((x + inLineY) % 32)) & 1) == 1 {
                    let p = (y * width + x) * 4
                    bytes[p] = 140; bytes[p+1] = 140; bytes[p+2] = 140
                }
            }
            // 代码正文（只占左侧 20% 宽度，其余 80% 为纯白）
            let indent = 56 + ((lineIdx * 7) % 5) * 12
            let len = 24 + ((lineIdx * 13) % 7) * 14
            let codeSeed = UInt64(lineIdx + 101) &* 6364136223846793005
            for x in indent..<min(width - 10, indent + len) {
                let h = codeSeed ^ (UInt64(x) &* 1442695040888963407) ^ UInt64(inLineY * 31)
                if (h & 3) == 0 {
                    let p = (y * width + x) * 4
                    bytes[p] = 30; bytes[p+1] = 50; bytes[p+2] = 120
                }
            }
        }
    }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

// 验证单步与连续多步滚动（含回滚）在 IDE 代码页上绝不误剥、绝不丢行、绝不重复。
var ideAssembler = StitchAssembler()
let ideFirst = ideCodeDocument(0)
ideAssembler.start(with: ideFirst)
var idePrev = pixels(ideFirst)
let ideOffsets = [84, 210, 350, 290, 220, 350, 480, 630, 770] // 包含 350 -> 290 -> 220 回滚再继续向下
var idePosition = 0
for off in ideOffsets {
    let frame = ideCodeDocument(off)
    let data = pixels(frame)
    let pair = displacementPair(idePrev, data, height: 600, wantReverse: true)
    if off > idePosition {
        let expectedShift = off - idePosition
        assert(pair.forward == expectedShift, "IDE forward mismatch at off=\(off): expected \(expectedShift), got \(String(describing: pair.forward))")
        assert(pair.reverse == nil, "IDE forward scroll must not trigger reverse match at off=\(off)")
        let peeled = repeatedTailLength(data, idePrev, height: 600, shift: expectedShift)
        assert(peeled == 0, "IDE code page must NEVER falsely peel valid shift \(expectedShift) (got \(peeled))")
        assert(ideAssembler.append(frame, shift: expectedShift))
        idePrev = data
        idePosition = off
    } else if off < idePosition {
        let expectedBack = idePosition - off
        assert(pair.forward == nil, "IDE up-scroll must never match forward at off=\(off)")
        assert(pair.reverse == expectedBack, "IDE reverse mismatch at off=\(off): expected \(expectedBack), got \(String(describing: pair.reverse))")
        assert(ideAssembler.rewind(to: frame, shift: expectedBack))
        idePrev = data
        idePosition = off
    } else {
        assert(pair.forward == 0 && pair.reverse == 0)
    }
    assert(ideAssembler.totalHeight == 600 + off)
    assert(sourceBytes(stitchParts(ideAssembler.allParts())!) == sourceBytes(ideCodeDocument(0, height: 600 + off)))
}
assert(ideAssembler.totalHeight == 600 + 770)
let expectedIde = ideCodeDocument(0, height: 600 + 770)
assert(ideAssembler.allParts().flatMap { sourceBytes($0) } == sourceBytes(expectedIde),
       "IDE fast scroll + backtrack must stitch byte-for-byte identically with zero missing or duplicated rows")
print("PASS: IDE code page fast scroll + backtrack stitches byte-for-byte cleanly without false 8px peeling")

// 验证分段封存（sealSegment）：
// 1. 封存前一段 + 后续继续滚动的剩余段，合在一起与整张未切分长图逐字节完全一致（零丢行零重复）；
// 2. 智能留白切分优先落在空白行隙中，不会把文字行拦腰切开。
do {
    var segAssembler = StitchAssembler()
    segAssembler.start(with: ideCodeDocument(0, height: 600))
    for off in [180, 360, 540, 720] {
        assert(segAssembler.append(ideCodeDocument(off, height: 600), shift: 180))
    }
    let heightBeforeSeal = segAssembler.totalHeight
    let sealedParts = segAssembler.sealSegment(maxSearchFromBottom: 120)
    assert(sealedParts != nil, "sealSegment must succeed when committed height >= 64")
    let sealedImage = stitchParts(sealedParts!)!
    assert(sealedImage.height + segAssembler.totalHeight == heightBeforeSeal,
           "Total pixel height must be strictly conserved across sealSegment")
    // ideCodeDocument 每 42px 一行（lineIdx % 4 == 3 为整行空行；其余行文字在 12..<30，0..<12 与 30..<42 为留白）。
    let cutLine = sealedImage.height / 42
    let cutInLine = sealedImage.height % 42
    assert(cutLine % 4 == 3 || cutInLine < 12 || cutInLine >= 30,
           "Smart blank-row split should land in whitespace gap, not middle of text line (line=\(cutLine), inLine=\(cutInLine))")

    // 继续滚动追加更多帧，并验证两段拼接后与整图逐字节完全一致。
    for off in [900, 1080] {
        assert(segAssembler.append(ideCodeDocument(off, height: 600), shift: 180))
    }
    let part2Image = stitchParts(segAssembler.allParts())!
    let combined = stitchParts([sealedImage, part2Image])!
    let expectedFull = ideCodeDocument(0, height: 600 + 1080)
    assert(combined.height == expectedFull.height)
    assert(sourceBytes(combined) == sourceBytes(expectedFull),
           "Sealed segment + continued segment must reconstruct full image byte-for-byte")
    print("PASS: sealSegment conserves exact pixels, avoids slicing text lines, and resumes seamlessly")
}

// 验证小端 32BGRA（macOS ScreenCaptureKit 原生格式）快速采样路径与 stitchParts 直拷路径，
// 确保与 RGBA 路径在像素与拼接结果上比特级等价。
do {
    func bgraDocument(_ offset: Int, height: Int = 300) -> CGImage {
        let width = 200
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = y + offset
            for x in 0..<width {
                var hash = UInt64(row + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                hash ^= hash >> 23
                let r = UInt8(hash & 255)
                let g = UInt8((hash >> 8) & 255)
                let b = UInt8((hash >> 16) & 255)
                let p = (y * width + x) * 4
                bytes[p] = b
                bytes[p + 1] = g
                bytes[p + 2] = r
                bytes[p + 3] = 255
            }
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    let rgba0 = document(0, height: 300)
    let bgra0 = bgraDocument(0, height: 300)
    assert(pixels(bgra0) == pixels(rgba0), "BGRA fast path pixels() must match RGBA bit-for-bit")

    let bgra1 = bgraDocument(120, height: 300)
    assert(displacement(pixels(bgra0), pixels(bgra1), height: 300) == 120)

    var assembler = StitchAssembler()
    assembler.start(with: bgra0)
    assert(assembler.append(bgra1, shift: 120))
    assert(assembler.append(bgraDocument(260, height: 300), shift: 140))
    let stitched = stitchParts(assembler.allParts())!
    let expected = document(0, height: 560)
    assert(stitched.height == 560)
    assert(pixels(stitched) == pixels(expected), "BGRA stitchParts memcpy fast path must reconstruct exact pixels")
    print("PASS: native 32BGRA fast sampling and stitchParts memcpy path match RGBA bit-for-bit")
}

// 验证顶部固定栏 + 底部固定输入框同时存在（含大步长挤压切缝场景）：
// 顶部栏必须被 detectTopOverlay 准确检出，且 StitchAssembler 拼接后顶部栏只在整图顶端出现 1 次、
// 底部栏只在整图底端出现 1 次，中间正文区域与无遮挡纯正文逐像素完全一致。
do {
    func frameWithTopAndBottomChrome(_ offset: Int, height: Int = 1200, topH: Int = 48, bottomH: Int = 160) -> CGImage {
        let width = 200
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isTop = y < topH
            let isBot = y >= height - bottomH
            let row = isTop ? (50000 + y) : (isBot ? (80000 + (y - (height - bottomH))) : (y + offset))
            for x in 0..<width {
                var hash = UInt64(row + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                hash ^= hash >> 23
                let p = (y * width + x) * 4
                if isTop {
                    // 顶部标题栏：浅灰底 + 中间标题文字带 + 底部分割线
                    let bar: UInt8 = (y == topH - 1) ? 180 : ((x > 20 && x < 140 && y >= 6 && y <= topH - 6) ? UInt8(40 + (hash & 60)) : 244)
                    bytes[p] = bar; bytes[p + 1] = bar; bytes[p + 2] = bar
                } else if isBot {
                    // 底部输入框：顶部 4px 边框/阴影 + 留白输入区 + 底部图标栏
                    let relY = y - (height - bottomH)
                    let box: UInt8 = (relY < 4 || (relY >= bottomH - 12 && x > 140 && x < 185)) ? UInt8(50 + (hash & 70)) : 248
                    bytes[p] = box; bytes[p + 1] = box; bytes[p + 2] = box
                } else {
                    bytes[p] = UInt8(hash & 255)
                    bytes[p + 1] = UInt8((hash >> 8) & 255)
                    bytes[p + 2] = UInt8((hash >> 16) & 255)
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    let f0 = frameWithTopAndBottomChrome(0, height: 1200, topH: 30, bottomH: 36)
    let f1 = frameWithTopAndBottomChrome(300, height: 1200, topH: 30, bottomH: 36)
    let f2 = frameWithTopAndBottomChrome(720, height: 1200, topH: 30, bottomH: 36)
    let f3 = frameWithTopAndBottomChrome(1520, height: 1200, topH: 30, bottomH: 36)
    let p0 = pixels(f0), p1 = pixels(f1), p2 = pixels(f2)
    let d1 = displacement(p0, p1, height: 1200)
    let d2 = displacement(p1, p2, height: 1200)
    assert(d1 == 300 && d2 == 420, "Displacement must still match with top & bottom chrome: got \(String(describing: d1)), \(String(describing: d2))")

    let top1 = detectTopOverlay(p0, p1, height: 1200, shift: 300)
    let bot1 = detectBottomOverlay(p0, p1, height: 1200, shift: 300)
    assert(top1 >= 30 && top1 <= 50, "detectTopOverlay should detect 30px header (+margin), got \(top1)")
    assert(bot1 >= 36 && bot1 <= 56, "detectBottomOverlay should detect 36px bottom bar (+margin), got \(bot1)")

    var assembler = StitchAssembler()
    assembler.start(with: f0)
    assert(assembler.append(f1, shift: 300, detectedBottomInset: bot1, detectedTopInset: top1))
    let top2 = detectTopOverlay(p1, p2, height: 1200, shift: 420)
    let bot2 = detectBottomOverlay(p1, p2, height: 1200, shift: 420)
    assert(assembler.append(f2, shift: 420, detectedBottomInset: bot2, detectedTopInset: top2))
    // 极端挤压切缝场景：shift=800 + avoidBottom=400 = 1200（无顶部避让时 newY=0 会把顶部栏印进正文），
    // 有顶部避让后 oldY >= shift + topInset，确保 newY >= topInset 彻底排除顶部栏。
    assert(assembler.append(f3, shift: 800, detectedBottomInset: 400, detectedTopInset: top1))

    let stitched = stitchParts(assembler.allParts())!
    assert(stitched.height == 1200 + 300 + 420 + 800)
    // 验证整个正文区间 [30, totalH - 36) 与纯正文完全一致（顶部栏与底部栏均未印入正文）。
    let bodyStart = 30
    let bodyEnd = stitched.height - 36
    let bodyCrop = stitched.cropping(to: CGRect(x: 0, y: bodyStart, width: 200, height: bodyEnd - bodyStart))!
    let expectedBody = document(bodyStart, height: bodyEnd - bodyStart)
    assert(sourceBytes(bodyCrop) == sourceBytes(expectedBody),
           "Top/bottom chrome must never bleed into stitched body content")
    print("PASS: top & bottom fixed chrome both detected and completely excluded from stitched body")
}

// 验证纯正文无固定栏页面上，detectTopOverlay 与 detectBottomOverlay 均零误报。
do {
    let a = pixels(document(0, height: 600))
    let b = pixels(document(240, height: 600))
    assert(detectTopOverlay(a, b, height: 600, shift: 240) == 0, "Pure scrolling content must not trigger top overlay")
    assert(detectBottomOverlay(a, b, height: 600, shift: 240) == 0, "Pure scrolling content must not trigger bottom overlay")
    print("PASS: top & bottom overlay detectors produce zero false positives on pure scrolling content")
}

// 验证 stitchParts 在混合 RGBA 与 BGRA 片段时自动安全回退 CGContext 路径且像素完全正确。
do {
    func makeBGRAStrip(_ offset: Int, height: Int) -> CGImage {
        let width = 200
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = y + offset
            for x in 0..<width {
                var hash = UInt64(row + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                hash ^= hash >> 23
                let p = (y * width + x) * 4
                bytes[p] = UInt8((hash >> 16) & 255)
                bytes[p + 1] = UInt8((hash >> 8) & 255)
                bytes[p + 2] = UInt8(hash & 255)
            }
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    let partRGBA = document(0, height: 150)
    let partBGRA = makeBGRAStrip(150, height: 150)
    let mixed = stitchParts([partRGBA, partBGRA])!
    assert(mixed.height == 300)
    assert(pixels(mixed) == pixels(document(0, height: 300)), "Mixed RGBA/BGRA stitchParts fallback must preserve exact pixels")
    print("PASS: stitchParts safely falls back to CGContext on mixed RGBA/BGRA inputs")
}

// 验证正文含连续竖直表格边框线时，detectTopOverlay 与 detectBottomOverlay 遇正文滚动行即停扫，
// 绝不跨过正文将表格竖线误报为超大 topInset/bottomInset（防底部输入框或顶部栏被切进正文出现 2 次）。
do {
    func tablePageWithChrome(_ offset: Int, height: Int = 1200, topH: Int = 48, bottomH: Int = 120) -> CGImage {
        let width = 200
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isTop = y < topH
            let isBot = y >= height - bottomH
            let docY = y + offset
            for x in 0..<width {
                let p = (y * width + x) * 4
                if isTop {
                    let v: UInt8 = (y >= 14 && y <= 34 && x > 20 && x < 140) ? 60 : 244
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v
                } else if isBot {
                    let rel = y - (height - bottomH)
                    let v: UInt8 = (rel < 4 || (rel > bottomH - 16 && x > 20 && x < 180)) ? 70 : 248
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v
                } else {
                    // 正文含 3 条竖直表格线（静止在固定列 x=40,100,160），且在 docY >= 400 开始出现
                    if docY >= 400 && (x == 40 || x == 100 || x == 160) {
                        bytes[p] = 120; bytes[p + 1] = 120; bytes[p + 2] = 120
                    } else {
                        var hash = UInt64(docY + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                        hash ^= hash >> 23
                        bytes[p] = UInt8(hash & 255)
                        bytes[p + 1] = UInt8((hash >> 8) & 255)
                        bytes[p + 2] = UInt8((hash >> 16) & 255)
                    }
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    let p0 = pixels(tablePageWithChrome(0))
    let p1 = pixels(tablePageWithChrome(350))
    let topDet = detectTopOverlay(p0, p1, height: 1200, shift: 350)
    let botDet = detectBottomOverlay(p0, p1, height: 1200, shift: 350)
    assert(topDet >= 34 && topDet <= 70, "Vertical table lines in body must not inflate topInset, got \(topDet)")
    assert(botDet >= 120 && botDet <= 140, "Vertical table lines in body must not inflate bottomInset, got \(botDet)")
    print("PASS: vertical table borders in scrolling body never inflate top/bottom overlay heights")
}

// 验证高占比顶/底固定栏 + 留白较多的聊天正文下，传入已知 topInset/bottomInset 后：
// 1. 大步长正向滚动不再被固定栏拉爆 90 分位误差而误报 match failed；
// 2. 反向滚动仍能准确返回 reverse 位移（供自动回退护栏识别回退过头）；
// 3. 撞底静止时，即使底部输入框持续动效且正文内悬浮「↓」按钮淡出，也能稳稳判为 d=0 自动收尾；
// 4. 真实小步长正向滚动或反向滚动不会被截尾静止兜底误吞为 0。
do {
    func chatPageFrame(_ offset: Int, height: Int = 1000, topH: Int = 44, bottomH: Int = 140,
                       bottomAnimPhase: Int = 0, showScrollDownBtn: Bool = true) -> CGImage {
        let width = 200
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isTop = y < topH
            let isBot = y >= height - bottomH
            let docY = y + offset
            let isBlankBand = (docY % 40) < 20 // 50% 留白行模拟聊天段落间距
            for x in 0..<width {
                let p = (y * width + x) * 4
                if isTop {
                    let v: UInt8 = (y >= 10 && y <= 34 && x > 14 && x < 186) ? 70 : 242
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v
                } else if isBot {
                    let rel = y - (height - bottomH)
                    // 底部输入框高对比边框与图标 + 随 phase 变化的微动效（模拟粒子/波浪/发光边）
                    var base: Int = (rel < 10 || rel > bottomH - 22 || x < 24 || x > width - 24) ? 65 : 235
                    if bottomAnimPhase != 0 && (rel < 30 || x > width - 60) {
                        base = max(0, min(255, base + (bottomAnimPhase * 55) - 25))
                    }
                    let v = UInt8(base)
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v
                } else if showScrollDownBtn && y >= height - bottomH - 40 && y < height - bottomH - 8 && x >= 84 && x < 116 {
                    // 悬浮「↓」圆形按钮（撞底后会淡出）
                    bytes[p] = 75; bytes[p + 1] = 85; bytes[p + 2] = 95
                } else if isBlankBand {
                    bytes[p] = 248; bytes[p + 1] = 248; bytes[p + 2] = 248
                } else {
                    var hash = UInt64(docY + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                    hash ^= hash >> 23
                    let v = (x > 20 && x < 175) ? UInt8(40 + (hash & 180)) : 248
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    let p0 = pixels(chatPageFrame(0))
    let pBig = pixels(chatPageFrame(560))
    // 排除已知顶/底固定栏后，大步长（56% 视口）依然精确命中 560，零假失配。
    let fwdPair = displacementPair(p0, pBig, height: 1000, wantReverse: false, topInset: 44, bottomInset: 140)
    assert(fwdPair.forward == 560, "Large shift with heavy top/bottom chrome must match when insets are provided, got \(String(describing: fwdPair))")

    // 反向滚动时（例如回退过头）能准确报出 reverse=560、forward=nil。
    let revPair = displacementPair(pBig, p0, height: 1000, wantReverse: true, topInset: 44, bottomInset: 140)
    assert(revPair.forward == nil && revPair.reverse == 560,
           "Reverse scroll with heavy chrome must report reverse=560, got \(String(describing: revPair))")

    // 撞底静止：底部输入框动效变化 + 正文内悬浮「↓」按钮消失，仍稳定判为 d=0。
    let pBot1 = pixels(chatPageFrame(2000, bottomAnimPhase: 0, showScrollDownBtn: true))
    let pBot2 = pixels(chatPageFrame(2000, bottomAnimPhase: 1, showScrollDownBtn: false))
    let botPair = displacementPair(pBot1, pBot2, height: 1000, wantReverse: true, topInset: 44, bottomInset: 140)
    assert(botPair.forward == 0 && botPair.reverse == 0,
           "Stationary bottom with animated input bar and fading floating button must return 0, got \(String(describing: botPair))")

    // 真实小步长正向滚动（24px）与小步长反向滚动（80px）不能被截尾静止误吞为 0。
    let pSmall = pixels(chatPageFrame(24, bottomAnimPhase: 1))
    let smallFwd = displacementPair(p0, pSmall, height: 1000, wantReverse: false, topInset: 44, bottomInset: 140)
    assert(smallFwd.forward == 24, "Small forward shift must still match 24, got \(String(describing: smallFwd))")

    let pRevSmall = pixels(chatPageFrame(80))
    let smallRev = displacementPair(pRevSmall, p0, height: 1000, wantReverse: true, topInset: 44, bottomInset: 140)
    assert(smallRev.forward == nil && smallRev.reverse == 80,
           "Small reverse shift must not be misclassified as stationary, got \(String(describing: smallRev))")

    print("PASS: inset-aware matching eliminates fixed-chrome false failures and detects animated bottom stall as stationary")
}

// 验证底部固定输入框上方存在缝隙 + 居中孤立悬浮「↓」圆钮（总高度超 320px）时：
// 1. detectBottomOverlay 越过正文缝隙检出悬浮圆钮顶边；
// 2. 多帧经 StitchAssembler 拼接后，中间帧的「↓」圆钮被彻底消除，被遮挡正文完整还原。
do {
    func chatWithFloatingButton(_ offset: Int, width: Int = 1200, height: Int = 1800, inputBarH: Int = 220, gap: Int = 28, btnSize: Int = 72) -> CGImage {
        var bytes = [UInt8](repeating: 250, count: width * height * 4)
        let barTop = height - inputBarH
        let btnBottom = barTop - gap
        let btnTop = btnBottom - btnSize
        let btnCx = width / 2
        let btnCy = (btnTop + btnBottom) / 2
        let btnR2 = (btnSize / 2) * (btnSize / 2)

        for y in 0..<height {
            let docY = y + offset
            for x in 0..<width {
                let p = (y * width + x) * 4
                if y >= barTop {
                    // 底部输入框固定栏
                    let v: UInt8 = (y < barTop + 4 || (y > barTop + 30 && y < height - 30 && x > 40 && x < width - 40)) ? 210 : 242
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v; bytes[p + 3] = 255
                } else {
                    // 正文：绿色/深灰交替内容块
                    let dx = x - btnCx
                    let dy = y - btnCy
                    if dx * dx + dy * dy <= btnR2 {
                        // 居中悬浮「↓」白圆钮（带深灰圆边与中间箭头）
                        let dist2 = dx * dx + dy * dy
                        let isArrow = (abs(dx) <= 4 && abs(dy) <= 14) || (dy >= 4 && dy <= 14 && abs(dx) <= 14 - dy + 4)
                        let isBorder = dist2 >= (btnSize / 2 - 4) * (btnSize / 2 - 4)
                        let v: UInt8 = (isArrow || isBorder) ? 90 : 255
                        bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v; bytes[p + 3] = 255
                    } else {
                        var hash = UInt64(docY / 6 + 1) &* 6364136223846793005 &+ UInt64(x / 6 + 1) &* 1442695040888963407
                        hash ^= hash >> 23
                        let band = (docY / 120) % 2 == 0
                        bytes[p] = band ? UInt8(80 + (hash & 63)) : UInt8(140 + (hash & 63))
                        bytes[p + 1] = band ? UInt8(150 + ((hash >> 8) & 63)) : UInt8(100 + ((hash >> 8) & 63))
                        bytes[p + 2] = UInt8(90 + ((hash >> 16) & 63))
                        bytes[p + 3] = 255
                    }
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    let f0 = chatWithFloatingButton(0)
    let f1 = chatWithFloatingButton(700)
    let f2 = chatWithFloatingButton(1400)
    let p0 = pixels(f0), p1 = pixels(f1), p2 = pixels(f2)

    let det = detectBottomOverlay(p0, p1, height: 1800, shift: 700)
    assert(det >= 320 && det <= 350, "detectBottomOverlay must include isolated floating button above input bar (>=320), got \(det)")

    var asm = StitchAssembler()
    asm.start(with: f0)
    assert(asm.append(f1, shift: 700, detectedBottomInset: det))
    assert(asm.append(f2, shift: 700, detectedBottomInset: detectBottomOverlay(p1, p2, height: 1800, shift: 700)))
    let stitched = stitchParts(asm.allParts())!
    assert(stitched.height == 3200, "Expected stitched height 3200, got \(stitched.height)")

    // 检查原本第 0 帧「↓」圆钮所在的中心坐标 (x=600, y=1516) 在拼接后是否已被第 1 帧干净正文覆盖（不再是纯白/灰箭头）
    let data = stitched.dataProvider!.data! as Data
    let bpr = stitched.bytesPerRow
    let checkY = 1800 - 220 - 28 - 36 // 第 0 帧圆钮正中心
    let checkX = 600
    let off = checkY * bpr + checkX * 4
    let r = data[off], g = data[off + 1], b = data[off + 2]
    assert(!(r == 255 && g == 255 && b == 255) && !(r == 90 && g == 90 && b == 90),
           "Floating button pixel at (\(checkX), \(checkY)) should be replaced by clean scrolling body, got RGB(\(r),\(g),\(b))")

    print("PASS: isolated floating button above bottom input bar detected and completely eliminated from stitched body")
}

// 回归测试 1（对应 2026-12-11 日志 height=21381/25061）：
// 代码块/表格场景中，正向大重叠精准匹配（~49% 正文）时，帧顶与帧底极窄区域（~180px，约 11% 正文）
// 碰巧存在相同浅灰卡片/代码边框导致反向也能在极窄区间匹配，绝不能把正向误判为周期冲突。
do {
    let h = 1800
    let bottomInset = 230
    let bodyH = h - bottomInset // 1570
    let shift = 800             // 正向重叠 770px (49%)
    let edgeBlock = 180         // 伪反向重叠 180px (11.5%)

    func makeRow(_ seed: Int) -> [UInt8] {
        var row = [UInt8](repeating: 255, count: sampleWidth * 4)
        for x in 0..<sampleWidth {
            var hash = UInt64(seed + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
            hash ^= hash >> 23
            row[x * 4] = UInt8(60 + (hash & 127))
            row[x * 4 + 1] = UInt8(60 + ((hash >> 8) & 127))
            row[x * 4 + 2] = UInt8(60 + ((hash >> 16) & 127))
            row[x * 4 + 3] = 255
        }
        return row
    }

    var docRows: [[UInt8]] = (0..<(h + shift + 200)).map { makeRow($0) }
    // 让第 0 帧顶部 edgeBlock 行与第 1 帧底部正文 edgeBlock 行完全一致（模拟两个相同的 bash 代码块边框）
    for i in 0..<edgeBlock {
        docRows[shift + bodyH - edgeBlock + i] = docRows[i]
    }
    let barRow = makeRow(99999)
    func frameData(_ offset: Int) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(h * sampleWidth * 4)
        for y in 0..<h {
            out.append(contentsOf: y >= bodyH ? barRow : docRows[offset + y])
        }
        return out
    }

    let p0 = frameData(0)
    let p1 = frameData(shift)
    let pair = displacementPair(p0, p1, height: h, wantReverse: false, topInset: 0, bottomInset: bottomInset)
    assert(pair.forward == shift && pair.reverse == nil,
           "Dominant forward match (overlap 770px) must not be vetoed by narrow edge reverse match (180px), got \(String(describing: pair))")
    print("PASS: narrow edge false-reverse match no longer vetoes dominant forward displacement")
}

// 回归测试 2（对应 2026-12-11 日志 height=9985）：
// 稀疏留白对话页中，单步滚动 50% 时若重叠区底部突发局部悬浮遮挡（覆盖约 15%~18% 有效纹理行），
// 双层截尾仍能像素级精准命中真实位移；同时完全不相关的两帧仍被严格拒绝。
do {
    let h = 1800
    let bottomInset = 230
    let bodyH = h - bottomInset
    let shift = 900 // 正文重叠 670px

    let blankRow = [UInt8](repeating: 248, count: sampleWidth * 4)
    func textRow(_ seed: Int) -> [UInt8] {
        var row = [UInt8](repeating: 248, count: sampleWidth * 4)
        // 每行模拟不同长度与缩进的真实文本/气泡，避免行均值退化为严格周期方波。
        let lineSeed = UInt64(seed / 6 + 1) &* 6364136223846793005
        let startCol = 10 + Int((lineSeed >> 16) % 18)
        let spanCols = 14 + Int((lineSeed >> 24) % 52)
        let endCol = min(sampleWidth - 8, startCol + spanCols)
        for x in startCol..<endCol {
            var hash = UInt64(seed + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
            hash ^= hash >> 23
            if (hash & 3) != 0 {
                row[x * 4] = UInt8(40 + (hash & 63))
                row[x * 4 + 1] = UInt8(50 + ((hash >> 8) & 63))
                row[x * 4 + 2] = UInt8(60 + ((hash >> 16) & 63))
            }
            row[x * 4 + 3] = 255
        }
        return row
    }

    // 约一半行为留白、一半行为正文文字（模拟聊天气泡与大段留白）
    let docRows: [[UInt8]] = (0..<(h + shift + 3000)).map { y in
        ((y / 24) % 2 == 0) ? textRow(y) : blankRow
    }
    let barRow = textRow(88888)
    let popupRow = textRow(77777)

    func sparseFrame(_ offset: Int, popupHeight: Int = 0) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(h * sampleWidth * 4)
        let popupStart = bodyH - shift - popupHeight // 落在重叠区底部，直接遮住部分有效纹理行
        for y in 0..<h {
            if y >= bodyH {
                out.append(contentsOf: barRow)
            } else if popupHeight > 0 && y >= popupStart && y < bodyH - shift {
                out.append(contentsOf: popupRow)
            } else {
                out.append(contentsOf: docRows[offset + y])
            }
        }
        return out
    }

    let p0 = sparseFrame(0, popupHeight: 0)
    let p1 = sparseFrame(shift, popupHeight: 100) // ~15% 重叠区被突发悬浮物遮挡
    let pair = displacementPair(p0, p1, height: h, wantReverse: false, topInset: 0, bottomInset: bottomInset)
    assert(pair.forward == shift && pair.reverse == nil,
           "Sparse body with ~15% sudden local overlay must still match shift=\(shift), got \(String(describing: pair))")

    let unrelated = sparseFrame(2500, popupHeight: 0)
    let miss = displacementPair(p0, unrelated, height: h, wantReverse: false, topInset: 0, bottomInset: bottomInset)
    assert(miss.forward == nil, "Unrelated sparse frames must still be rejected, got \(String(describing: miss))")
    print("PASS: sparse body tolerates 15% sudden local overlay without false positives on unrelated frames")
}

// 回归测试 3（对应 2026-12-11 日志末尾 height=13093）：
// 已滚到底部且 90%+ 正文静止时，即使底部局部区域出现微小淡出或 3px 局部抖动，
// 仍应判定为静止 (0, 0) 以正常自动结束，而不会误报 reverse=3 触发补滚死循环。
do {
    let h = 1800
    let bottomInset = 230
    let bodyH = h - bottomInset

    func makeRow(_ seed: Int) -> [UInt8] {
        var row = [UInt8](repeating: 255, count: sampleWidth * 4)
        for x in 0..<sampleWidth {
            var hash = UInt64(seed + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
            hash ^= hash >> 23
            row[x * 4] = UInt8(50 + (hash & 140))
            row[x * 4 + 1] = UInt8(50 + ((hash >> 8) & 140))
            row[x * 4 + 2] = UInt8(50 + ((hash >> 16) & 140))
            row[x * 4 + 3] = 255
        }
        return row
    }

    let baseRows = (0..<h).map { makeRow($0) }
    var p0 = [UInt8](); p0.reserveCapacity(h * sampleWidth * 4)
    var p1 = [UInt8](); p1.reserveCapacity(h * sampleWidth * 4)
    for y in 0..<h {
        p0.append(contentsOf: baseRows[y])
        // 仅在正文最底部 90px（约 5.7%）模拟局部 3px 微抖动/悬浮条淡出，其余 94% 完全静止
        if y >= bodyH - 90 && y < bodyH {
            p1.append(contentsOf: baseRows[max(0, y - 3)])
        } else {
            p1.append(contentsOf: baseRows[y])
        }
    }
    let bot = displacementPair(p0, p1, height: h, wantReverse: true, topInset: 0, bottomInset: bottomInset)
    assert(bot.forward == 0 && bot.reverse == 0,
           "Stationary bottom with localized 3px jitter must resolve as (0, 0), got \(String(describing: bot))")
    print("PASS: localized 3px bottom jitter resolves as stationary instead of false reverse")
}

// 12-21 的两个选区：白底圆钮直径约 64px，箭杆宽度远小于 96 列采样间距。
// 复用实测的底栏检测值，分别覆盖完全漏检、切中按钮与停滚后才淡出的情况。
do {
    for (width, height, cx, cy, insets) in [(1782, 1834, 894, 1545, [183, 217, 217, 183, 295]),
                                           (2252, 1873, 1121, 1574, [303, 303, 193, 303, 193])] {
        let deltas = [136, 130, 126, 150, 146]
        let fullHeight = height + deltas.reduce(0, +)
        let clean = ideCodeDocument(0, height: fullHeight, width: width)
        func frame(_ offset: Int, button: Bool) -> CGImage {
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(clean, in: CGRect(x: 0, y: height - fullHeight + offset, width: width, height: fullHeight))
            if button {
                ctx.translateBy(x: CGFloat(cx), y: CGFloat(height - cy))
                ctx.setLineWidth(2)
                ctx.setStrokeColor(gray: 0.92, alpha: 1)
                ctx.strokeEllipse(in: CGRect(x: -31, y: -31, width: 62, height: 62))
                ctx.setStrokeColor(gray: 0.1, alpha: 1)
                ctx.strokeLineSegments(between: [CGPoint(x: 0, y: 14), CGPoint(x: 0, y: -14),
                    CGPoint(x: -12, y: -2), CGPoint(x: 0, y: -14), CGPoint(x: 12, y: -2), CGPoint(x: 0, y: -14)])
            }
            return ctx.makeImage()!
        }
        var assembler = StitchAssembler()
        assembler.start(with: frame(0, button: true))
        var offset = 0
        for (shift, inset) in zip(deltas, insets) {
            offset += shift
            assert(assembler.append(frame(offset, button: true), shift: shift, detectedBottomInset: inset))
        }
        let last = frame(offset, button: false)
        assert(displacementPair(pixels(assembler.tailImage!), pixels(last), height: height, wantReverse: true,
                                bottomInset: assembler.bottomInset).forward == 0)
        assert(assembler.refreshTail(last))
        let stitched = stitchParts(assembler.allParts())!
        assert(stitched.height == fullHeight)
        assert(stitched.dataProvider!.data! as Data == clean.dataProvider!.data! as Data,
               "Residue from a full or partial button, or pixels missing at a seam")
    }
    print("PASS: 12-21 Codex arrow, partial arc and stationary fade leave no residue at either captured resolution")
}

// 轻滚先前进后撤，停在首屏、跨过起点，再向下截。逐帧对比真实导出像素。
do {
    var assembler = StitchAssembler()
    let first = document(50)
    assembler.start(with: first)
    var position = 50
    for next in [55, 71, 60, 59, 92, 265, 440, 470, 469, 277, 160, 50, 76, 35, 109] {
        let image = document(next)
        if next > position {
            assert(assembler.append(image, shift: next - position))
        } else {
            assert(assembler.rewind(to: image, shift: position - next))
        }
        position = max(50, next)
        assert(assembler.totalHeight == 300 + position - 50)
        assert(sourceBytes(stitchParts(assembler.allParts())!) == sourceBytes(document(50, height: assembler.totalHeight)))
        assert(pixels(assembler.tailImage!) == pixels(document(position)))
    }
    assert(!assembler.rewind(to: first, shift: 0))
    assert(!assembler.rewind(to: first, shift: 300))
    assert(!assembler.rewind(to: document(50, height: 299), shift: 59))
    assert(assembler.totalHeight == 359)
    print("PASS: immediate small reversals, multi-strip rewind, first-frame clamp and re-extension")
}

// 跨两个分段回滚，取回前段后再增长，每一步核对所有分段合在一起的原始像素。
do {
    var assembler = StitchAssembler()
    var sealed: [CGImage] = []
    assembler.start(with: document(0))
    var position = 0
    for next in [170, 340, 510, 680, 850, 1020, 1190, 1360, 1250, 1110, 980, 840, 680, 550, 443, 250, 50, 200] {
        let image = document(next)
        if next > position {
            assert(assembler.append(image, shift: next - position))
            if next == 510 || next == 1020 {
                sealed.append(stitchParts(assembler.sealSegment(maxSearchFromBottom: 60)!)!)
            }
        } else {
            let delta = position - next
            let restore = assembler.needsPreviousSegment(reversing: delta)
            if restore {
                let before = assembler.totalHeight
                assert(!assembler.rewind(to: image, shift: delta))
                assert(assembler.totalHeight == before)
            }
            assert(assembler.rewind(to: image, shift: delta, restoring: restore ? sealed.removeLast() : nil))
        }
        position = next
        let stitched = stitchParts(sealed + assembler.allParts())!
        assert(stitched.height == 300 + next)
        assert(assembler.totalHeight + sealed.reduce(0) { $0 + $1.height } == stitched.height)
        assert(sourceBytes(stitched) == sourceBytes(document(0, height: 300 + next)))
    }
    assert(sealed.isEmpty)
    print("PASS: rewind across two sealed segments, atomic restore failure and pixel-perfect resume")
}

// 64x64 的中心像素不落在 16x16 指纹网格上。模拟静止时按钮消失、随后立刻按 Esc。
do {
    func buffer(gray: UInt8, dot: Bool) -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &result)
        precondition(status == kCVReturnSuccess)
        let frame = result!
        CVPixelBufferLockBaseAddress(frame, [])
        let base = CVPixelBufferGetBaseAddress(frame)!
        let stride = CVPixelBufferGetBytesPerRow(frame)
        memset(base, Int32(gray), stride * 64)
        if dot { memset(base.advanced(by: 48 * stride + 32 * 4), 0, 4) }
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }
    let session = CaptureSession()
    session.receiveFrame(buffer(gray: 90, dot: false))
    session.buffersFrames = true
    let handoff = try session.nextSnapshot()!
    assert(pixels(handoff)[0] == 90)
    session.receiveFrame(buffer(gray: 150, dot: false))
    session.receiveFrame(buffer(gray: 255, dot: true))
    session.receiveFrame(buffer(gray: 255, dot: false))
    session.buffersFrames = false
    session.receiveFrame(buffer(gray: 60, dot: false))
    let scrolling = try session.nextSnapshot()!
    let beforeFade = try session.nextSnapshot()!
    let afterFade = try session.nextSnapshot()!
    let end = try session.nextSnapshot()
    assert(pixels(scrolling)[0] == 150 && end == nil)
    let i = (48 * sampleWidth + 48) * 4
    assert(pixels(beforeFade)[i] == 0 && pixels(afterFade)[i] == 255)
    print("PASS: auto handoff, manual queue drain, fingerprint-skipped fade and stop boundary")

    // 让生产者领先 192 帧。旧逻辑会只剩第 0 帧和第 129...191 帧。
    let backlog = CaptureSession()
    backlog.buffersFrames = true
    for i in 0..<192 { backlog.receiveFrame(buffer(gray: UInt8(i), dot: false)) }
    backlog.buffersFrames = false
    var kept = [Int]()
    while let frame = try backlog.nextSnapshot() { kept.append(Int(pixels(frame)[0])) }
    assert(kept.count == 64 && kept.first == 0 && kept.last == 191)
    for (a, b) in zip(kept, kept.dropFirst()) { assert((1...6).contains(b - a)) }
    print("PASS: queue pressure keeps overlapping frames throughout the backlog")
}

// 顶部标题与底部输入框在反向裁剪、再追加期间各保留一次。
do {
    let first = document(0, chrome: true)
    var assembler = StitchAssembler()
    assembler.start(with: first)
    var offset = 0
    for next in [150, 290, 250, 131, 39, 42, 174, 173] {
        let frame = document(next, chrome: true)
        if next > offset {
            assert(assembler.append(frame, shift: next - offset, detectedBottomInset: 60, detectedTopInset: 24))
        } else {
            assert(assembler.rewind(to: frame, shift: offset - next))
        }
        offset = next
        let expected = [first.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 24))!,
                        document(24, height: 216 + next),
                        first.cropping(to: CGRect(x: 0, y: 240, width: 200, height: 60))!]
        assert(assembler.allParts().flatMap(sourceBytes) == expected.flatMap(sourceBytes))
    }
    print("PASS: fixed header and composer appear once through reversals and small forward steps")
}

// 12-21 16:47 的 757px 选区。稀疏文字落在旧 FFT 未读取的奇数列，
// 其余部分为重复表格线。每一步都验证方向、高度和拼出的正文。
do {
    let h = 757, stride = sampleWidth * 4
    var doc = [UInt8](repeating: 255, count: 2400 * stride)
    for y in 0..<2400 {
        if y % 102 == 0 {
            for x in 6..<90 { doc[y * stride + x * 4] = 190 }
        }
        if y % 51 < 23 { continue }
        var bits = UInt64(y + 1) &* 6364136223846793005
        for x in Swift.stride(from: 9, to: 42, by: 2) {
            if bits & (1 << 63) != 0 {
                let i = y * stride + x * 4
                doc[i] = 30; doc[i + 1] = 30; doc[i + 2] = 30
            }
            bits <<= 1
        }
    }
    func frame(_ origin: Int) -> CGImage {
        let data = Data(doc[(origin * stride)..<((origin + h) * stride)])
        return CGImage(width: sampleWidth, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: data as CFData)!, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }
    var assembler = StitchAssembler()
    assembler.start(with: frame(0))
    var pos = 0
    let steps = [212, 360, 423, 12, -4, 6, -28, 14, -12, 22, -2, 2, -572, 572, -563, 563, -585, 587]
    for d in steps {
        let next = frame(pos + d)
        let pair = displacementPair(pixels(assembler.tailImage!), pixels(next), height: h,
                                    wantReverse: true, bottomInset: 121)
        assert(pair.forward == (d > 0 ? d : nil) && pair.reverse == (d < 0 ? -d : nil),
               "Incorrect direction or distance at \(pos), expected \(d), got \(pair)")
        if d > 0 { assert(assembler.append(next, shift: d)) }
        else { assert(assembler.rewind(to: next, shift: -d)) }
        pos += d
        assert(assembler.totalHeight == h + pos)
        assert(assembler.allParts().flatMap(sourceBytes) == Array(doc.prefix((pos + h) * stride)))
    }
    print("PASS: sparse 757px viewport, frequent reversals and genuine large jumps preserve every row")
}

do {
    let periodic = displacementPair(repeatingRows(0), repeatingRows(7), height: 300, wantReverse: true)
    assert(periodic.forward == nil && periodic.reverse == nil)
    let unrelated = displacementPair(pixels(document(0)), pixels(document(1400)), height: 300, wantReverse: true)
    assert(unrelated.forward == nil && unrelated.reverse == nil)
    print("PASS: repeated rows and unrelated frames cannot authorize a rewind")
}

// 回归测试 4（问题 1：通用悬浮箭头消除 + 停滚尾帧刷新）：
// 模拟 Codex 类白底极低对比度圆形「↓」悬浮按钮（浅灰细边框 RGB 230 + 窄箭头，位于白底输入框上方），
// 即使浮层检测完全漏检（detectedBottomInset = 0），中段迟滞拼接也能彻底避免中间帧残留完整/半弧箭头，
// 停滚后按钮淡出时通过尾帧刷新一并清除末屏箭头。
do {
    func codexLikePage(_ offset: Int, width: Int = 1200, height: Int = 1800, barH: Int = 220, showArrow: Bool) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let barTop = height - barH
        let btnCx = width / 2
        let btnCy = barTop - 56
        let btnR = 32
        for y in 0..<height {
            let docY = y + offset
            for x in 0..<width {
                let p = (y * width + x) * 4
                if y >= barTop {
                    let isBorder = (y == barTop + 20 || y == height - 20) && x >= 60 && x < width - 60
                    let v: UInt8 = isBorder ? 220 : 255
                    bytes[p] = v; bytes[p + 1] = v; bytes[p + 2] = v; bytes[p + 3] = 255
                } else {
                    let dx = x - btnCx
                    let dy = y - btnCy
                    let d2 = dx * dx + dy * dy
                    if showArrow && d2 <= btnR * btnR {
                        let isRing = d2 >= (btnR - 2) * (btnR - 2)
                        let isShaft = abs(dx) <= 1 && dy >= -10 && dy <= 10
                        let isHead = dy >= 2 && dy <= 10 && abs(abs(dx) - (10 - dy)) <= 1
                        if isShaft || isHead {
                            bytes[p] = 35; bytes[p + 1] = 35; bytes[p + 2] = 35
                        } else if isRing {
                            bytes[p] = 230; bytes[p + 1] = 230; bytes[p + 2] = 230
                        } else {
                            bytes[p] = 255; bytes[p + 1] = 255; bytes[p + 2] = 255
                        }
                        bytes[p + 3] = 255
                    } else {
                        // 白底深色文字行 + 浅灰代码块背景
                        let lineIdx = docY / 36
                        let inLine = docY % 36
                        let isCodeBlock = (lineIdx / 10) % 2 == 1
                        let bg: UInt8 = (isCodeBlock && x >= 80 && x < width - 80) ? 245 : 255
                        var r = bg, g = bg, b = bg
                        if inLine >= 8 && inLine < 24 && x >= 100 && x < width - 120 {
                            var h = UInt64(docY + 1) &* 6364136223846793005 &+ UInt64(x / 3 + 1) &* 1442695040888963407
                            h ^= h >> 23
                            if (h & 3) == 0 {
                                r = 40; g = 45; b = 55
                            }
                        }
                        bytes[p] = r; bytes[p + 1] = g; bytes[p + 2] = b; bytes[p + 3] = 255
                    }
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    // 1. 即使强制 detectedBottomInset = 0，中段迟滞拼接也绝不把白底圆钮印入正文。
    var rawAsm = StitchAssembler()
    rawAsm.start(with: codexLikePage(0, showArrow: true))
    var curOff = 0
    for step in [45, 70, 95, 130, 160, 80, 140, 210, 120, 150, 90, 180] {
        curOff += step
        assert(rawAsm.append(codexLikePage(curOff, showArrow: true), shift: step, detectedBottomInset: 0, detectedTopInset: 0))
    }
    assert(rawAsm.refreshTail(codexLikePage(curOff, showArrow: false)))
    let stitchedRaw = stitchParts(rawAsm.allParts())!
    assert(stitchedRaw.height == 1800 + curOff)
    let cleanBodyH = stitchedRaw.height - 220
    let gotBody = stitchedRaw.cropping(to: CGRect(x: 0, y: 0, width: 1200, height: cleanBodyH))!
    let expectedClean = codexLikePage(0, width: 1200, height: cleanBodyH, barH: 0, showArrow: false)
    assert(sourceBytes(gotBody) == sourceBytes(expectedClean),
           "Low-contrast white floating arrow must leave zero ghosts or partial arcs even without bottom overlay detection")
    // 确认迟滞带避免 60fps 小步滚产生过多碎片。
    assert(rawAsm.committedParts.count <= 6, "Hysteresis band should avoid thin strip fragmentation, got \(rawAsm.committedParts.count) parts")
    print("PASS: low-contrast Codex-style floating arrow eliminated generically without ghosts or partial arcs")
}


// 对称消歧、带固定栏的周期检测和 IDE 跨屏回甩。
do {
    // 6A. 同向大重叠（90%）不被极窄页边巧合（5% 重叠的相同项目符号行）否决，
    //     且反向大重叠同样能对称否决正向极窄边角误匹配。
    let h = 1800
    let shift = 180
    let bulletH = 30
    let whiteRow = [UInt8](repeating: 255, count: sampleWidth * 4)
    func bulletRow(_ yInLine: Int) -> [UInt8] {
        var row = whiteRow
        if yInLine >= 6 && yInLine < 24 {
            // 左侧项目符号与短文字（包含奇数列与偶数列）
            for x in [12, 13, 17, 21, 25] {
                row[x * 4] = 30; row[x * 4 + 1] = 30; row[x * 4 + 2] = 30
            }
        }
        return row
    }
    func uniqueTextRow(_ seed: Int) -> [UInt8] {
        var row = whiteRow
        let s = UInt64(seed + 1) &* 6364136223846793005
        let x0 = 10 + Int((s >> 16) % 20)
        let span = 20 + Int((s >> 24) % 45)
        for x in x0..<min(sampleWidth - 6, x0 + span) {
            var hh = s ^ (UInt64(x) &* 1442695040888963407)
            hh ^= hh >> 23
            if (hh & 3) != 0 {
                row[x * 4] = UInt8(30 + (hh & 80))
                row[x * 4 + 1] = UInt8(30 + ((hh >> 8) & 80))
                row[x * 4 + 2] = UInt8(30 + ((hh >> 16) & 80))
            }
        }
        return row
    }
    var docRows: [[UInt8]] = (0..<(h + shift + 200)).map { y in
        (y % 36 < 18) ? uniqueTextRow(y) : whiteRow
    }
    // 让帧 0 底部窄区间 [1700..<1730) 与帧 1 顶部窄区间 [10..<40) 为完全相同的项目符号行，制造 d≈1690 的窄边角巧合
    for i in 0..<bulletH {
        docRows[1700 + i] = bulletRow(i)
        docRows[shift + 10 + i] = bulletRow(i)
    }
    func sliceFrame(_ off: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(h * sampleWidth * 4)
        for y in 0..<h { out.append(contentsOf: docRows[off + y]) }
        return out
    }
    let pf0 = sliceFrame(0)
    let pf1 = sliceFrame(shift)
    let fwdRes = displacementPair(pf0, pf1, height: h, wantReverse: true)
    assert(fwdRes.forward == shift && fwdRes.reverse == nil,
           "Dominant 90% forward overlap must not be vetoed by 5% edge coincidence, got \(String(describing: fwdRes))")
    let revRes = displacementPair(pf1, pf0, height: h, wantReverse: true)
    assert(revRes.forward == nil && revRes.reverse == shift,
           "Dominant 90% reverse overlap must symmetrically veto narrow forward edge match, got \(String(describing: revRes))")

    // 6B. 带底部固定输入栏的页面上，shift < bottomInset 时 repeatedTailLength 必须避开底部固定栏，绝不误剥。
    let barH = 220
    var barRow = [UInt8](repeating: 250, count: sampleWidth * 4)
    for x in [8, 9, sampleWidth - 10, sampleWidth - 9] {
        barRow[x * 4] = 180; barRow[x * 4 + 1] = 180; barRow[x * 4 + 2] = 180
    }
    func frameWithBottomBar(_ off: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(h * sampleWidth * 4)
        for y in 0..<h {
            out.append(contentsOf: y >= h - barH ? barRow : docRows[off + y])
        }
        return out
    }
    let pb0 = frameWithBottomBar(0)
    let pb1 = frameWithBottomBar(120)
    assert(repeatedTailLength(pb1, pb0, height: h, shift: 120, topInset: 0, bottomInset: barH) == 0,
           "repeatedTailLength must ignore static bottom bar and never peel valid shift < bottomInset")

    // 6C. 高频上下换向（往复阅读 + 跨屏回甩 -1350px 经锚点恢复 + 继续向下），全图逐字节零缺失。
    var oscSession = StitchSession()
    let vh = 600
    let oscStart = ideCodeDocument(0, height: vh)
    oscSession.start(with: oscStart, data: pixels(oscStart))
    let oscDeltas = [
        30, 50, -20, 80, -40, 120, -90, 160, -70, 210, -150, 240,
        90, -60, 140, -110, 260, 180, -130, 290, 220, -170, 310, 250,
        -200, 340, 280, -180, 300, 260, -140, 320, 240, 200,
        // 跨 2 屏以上高速回甩（-1350 > vh=600），触发 ScrollAnchorHistory 精确恢复！
        -1350,
        120, -80, 220, -160, 300, 280, -120, 350, 260, -90, 200
    ]
    var curOff = 0
    var anchorHit = false
    for delta in oscDeltas {
        let nextOff = max(0, curOff + delta)
        let f = ideCodeDocument(nextOff, height: vh)
        let d = pixels(f)
        let analysis = StitchSession.analyze(
            reference: oscSession.previousData!,
            data: d,
            height: vh,
            wantReverse: true,
            topInset: oscSession.topInset,
            bottomInset: oscSession.bottomInset,
            anchorSnapshot: oscSession.anchors.snapshot(),
            currentOffset: oscSession.currentOffset,
            allowAnchorRecovery: true
        )
        let outcome = oscSession.apply(analysis, image: f, data: d, allowRollback: true)
        if case .rolledBack(_, _, let viaAnchor) = outcome, viaAnchor {
            anchorHit = true
        }
        assert(oscSession.totalHeight == vh + nextOff,
               "Frequent oscillation desynced at \(curOff)->\(nextOff): total=\(oscSession.totalHeight) expected=\(vh + nextOff) outcome=\(outcome)")
        curOff = nextOff
    }
    assert(anchorHit, "Multi-screen upward flick (-1350px on 600px viewport) must recover via ScrollAnchorHistory")
    let oscStitched = stitchParts(oscSession.assembler.allParts())!
    let oscExpected = ideCodeDocument(0, height: vh + curOff)
    assert(sourceBytes(oscStitched) == sourceBytes(oscExpected),
           "High-frequency up/down oscillation + multi-screen flick must reconstruct byte-for-byte cleanly")
    print("PASS: frequent up/down oscillation, edge-coincidence immunity, symmetric reverse disambiguation, and multi-screen anchor recovery verified")
}

// FFT 的乘积项和局部去均值项必须在同一个尺度。用两段亮度明显不同的文档
// 对照直接计算，窄边缘错位时也不能产生大于 1 的虚假相关峰。
do {
    let h = 757
    func signal(_ y: Int) -> Double {
        Double((y < 330 ? 90 : 220) + ((y * 71 + y * y * 17) % 31))
    }
    func samples(_ offset: Int) -> [UInt8] {
        var result = [UInt8]()
        for y in 0..<h {
            result += [UInt8](repeating: UInt8(signal(y + offset)), count: sampleWidth * 4)
        }
        return result
    }
    let old = samples(0), new = samples(52)
    for d in [12, 52, 180, 700] {
        let count = h - d
        let a = (0..<count).map { signal($0 + d) }
        let b = (0..<count).map { signal($0 + 52) }
        let ma = a.reduce(0, +) / Double(count), mb = b.reduce(0, +) / Double(count)
        var xy = 0.0, xx = 0.0, yy = 0.0
        for i in 0..<count {
            let x = a[i] - ma, y = b[i] - mb
            xy += x * y; xx += x * x; yy += y * y
        }
        let direct = xy / sqrt(xx * yy)
        let fft = Double(fftCorrelation(old, new, height: h, shift: d)!)
        assert(abs(fft - direct) < 0.002, "ZNCC at \(d): expected \(direct), got \(fft)")
    }
    print("PASS: FFT correlation matches direct local normalization at exact and spurious peaks")
}

// 两次封存后一次快速上甩。回退应恢复第一段并丢弃第二段，随后仍能继续向下。
do {
    let h = 300
    var session = StitchSession()
    var sealed = [CGImage]()
    let first = document(0)
    session.start(with: first, data: pixels(first))
    for y in [150, 300, 450, 600, 750, 900, 1050, 1200, 127, 188, 326, 421, 0, 92] {
        let image = document(y), data = pixels(image)
        let analysis = StitchSession.analyze(
            reference: session.previousData!, data: data, height: h, wantReverse: true,
            topInset: session.topInset, bottomInset: session.bottomInset,
            anchorSnapshot: session.anchors.snapshot(), currentOffset: session.currentOffset,
            allowAnchorRecovery: true
        )
        let count = analysis.rollbackDistance.map { session.assembler.segmentsToReopen(reversing: $0) } ?? 0
        if y == 127 {
            assert(count == 2 && analysis.recoveredViaAnchor)
            let before = session.previousData
            assert(session.apply(analysis, image: image, data: data, allowRollback: true) == .noMatch)
            assert(session.currentOffset == 1200 && session.previousData == before)
        }
        let restored = count == 0 ? nil : sealed[sealed.count - count]
        let outcome = session.apply(analysis, image: image, data: data, allowRollback: true, restoring: restored)
        if count > 0 { sealed.removeLast(count) }
        if y == 450 || y == 900 {
            sealed.append(stitchParts(session.sealSegment(maxSearchFromBottom: 50)!)!)
        }
        assert(session.currentOffset == y, "offset \(y) failed with \(outcome)")
        assert(sourceBytes(stitchParts(sealed + session.assembler.allParts())!) == sourceBytes(document(0, height: h + y)))
    }
    assert(sealed.isEmpty)
    print("PASS: one anchor jump reopens two sealed segments atomically and resumes without gaps")
}

// 相同历史内容对应两个不同位置，或整屏空白时，不允许误裁长图。
do {
    let sample = pixels(document(0))
    let anchors = [ScrollAnchorHistory.Entry(scrollOffset: 0, data: sample),
                   ScrollAnchorHistory.Entry(scrollOffset: 720, data: sample)]
    assert(ScrollAnchorHistory.recover(from: anchors, frame: sample, height: 300, currentOffset: 1710,
                                       topInset: 0, bottomInset: 0) == nil)
    assert(ScrollAnchorHistory.recover(from: [.init(scrollOffset: 0, data: blank)], frame: blank,
                                       height: 300, currentOffset: 720, topInset: 0, bottomInset: 0) == nil)
    print("PASS: ambiguous and blank historical anchors cannot trigger a destructive rewind")
}

do {
    var pacer = AutoScrollPacer(scrollFraction: 0.85)
    assert(pacer.nextStepFraction() == 0.45)
    pacer.lastSentFraction = pacer.nextStepFraction()
    pacer.calibrateAfterForwardStep(shift: 600, viewportHeight: 1000, topInset: 0, bottomInset: 0,
                                    topOverlay: 0, bottomOverlay: 0, userFraction: 0.85, wasRecovering: false)
    assert(pacer.calibratedGain && pacer.nextStepFraction() < 0.6)
    assert(pacer.canResolvePeriodicForward(matched: 600, reverse: 800, viewportHeight: 1000) == 600)
    assert(pacer.canResolvePeriodicForward(matched: 200, reverse: 800, viewportHeight: 1000) == nil)
    pacer.slowDownForRecovery()
    assert(pacer.minInterval == 0.30 && pacer.postScrollDelayNs(unchanged: 0) == 160_000_000)
    assert(pacer.postScrollDelayNs(unchanged: 8) == 500_000_000)
    print("PASS: automatic probe, calibration, periodic checks and recovery pacing")
}

// 两级自适应调频：3 步合格升一级（140/40），再 3 步合格升二级（120/30）；
// 稳妥档与旧节奏开关均不升档；异常步骤打断连续计数；响应变慢逐级退档并封顶防震荡。
do {
    func forward(_ pacer: inout AutoScrollPacer, userFraction: Double, shift: Int, activeMs: Double,
                 receivedNewFrame: Bool = true, unambiguous: Bool = true) {
        pacer.lastSentFraction = pacer.nextStepFraction()
        pacer.calibrateAfterForwardStep(
            shift: shift, viewportHeight: 1000, topInset: 0, bottomInset: 0,
            topOverlay: 0, bottomOverlay: 0, userFraction: userFraction, wasRecovering: false,
            receivedNewFrame: receivedNewFrame, unambiguousForward: unambiguous, activeStepMs: activeMs
        )
    }

    // 1. 标准档快响应页：3 步升一级，再 3 步升二级。
    var fast = AutoScrollPacer(scrollFraction: 0.50)
    assert(fast.tier == .initial && fast.minInterval == 0.18 && fast.postScrollWaitNs == 80_000_000)
    forward(&fast, userFraction: 0.50, shift: 450, activeMs: 143) // 校准步（第 1 步）
    assert(fast.tier == .initial && fast.tierQualifiedSteps == 1)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 143) // 第 2 步
    assert(fast.tier == .initial && fast.tierQualifiedSteps == 2)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 143) // 第 3 步 -> 一级
    assert(fast.tier == .fast1 && fast.minInterval == 0.14 && fast.postScrollWaitNs == 40_000_000)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 103) // 一级第 1 步
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 103) // 一级第 2 步
    assert(fast.tier == .fast1)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 103) // 一级第 3 步 -> 二级
    assert(fast.tier == .fast2 && fast.minInterval == 0.12 && fast.postScrollWaitNs == 30_000_000)

    // 二级遇单步抖动不退档；连续两步超时才逐级退回一级，并封顶在一级防止震荡。
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 148)
    assert(fast.tier == .fast2)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 105)
    assert(fast.tier == .fast2 && fast.slowSteps == 0)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 148)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 148)
    assert(fast.tier == .fast1 && fast.maxTier == .fast1 && fast.minInterval == 0.14 && fast.postScrollWaitNs == 40_000_000)
    for _ in 0..<5 { forward(&fast, userFraction: 0.50, shift: 500, activeMs: 100) }
    assert(fast.tier == .fast1) // 封顶一级，不再冲回二级

    // 一级再遇连续两步超时，继续退回初始档并封顶。
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 172)
    forward(&fast, userFraction: 0.50, shift: 500, activeMs: 172)
    assert(fast.tier == .initial && fast.maxTier == .initial && fast.minInterval == 0.18 && fast.postScrollWaitNs == 80_000_000)

    // 2. 慢响应页（> 185ms）不升档，稳留在 180/80。
    var slow = AutoScrollPacer(scrollFraction: 0.50)
    forward(&slow, userFraction: 0.50, shift: 450, activeMs: 192)
    for _ in 0..<6 { forward(&slow, userFraction: 0.50, shift: 500, activeMs: 192) }
    assert(slow.tier == .initial && slow.minInterval == 0.18 && slow.postScrollWaitNs == 80_000_000)

    // 3. 稳妥档（25%）与 legacyPace 开关均保留原 180/80 节奏。
    var gentle = AutoScrollPacer(scrollFraction: 0.25)
    for _ in 0..<8 { forward(&gentle, userFraction: 0.25, shift: 250, activeMs: 100) }
    assert(gentle.tier == .initial && gentle.minInterval == 0.18 && gentle.postScrollWaitNs == 80_000_000)

    var legacy = AutoScrollPacer(scrollFraction: 0.50, legacyPace: true)
    forward(&legacy, userFraction: 0.50, shift: 450, activeMs: 100)
    for _ in 0..<8 { forward(&legacy, userFraction: 0.50, shift: 500, activeMs: 100) }
    assert(legacy.tier == .initial && legacy.minInterval == 0.18 && legacy.postScrollWaitNs == 80_000_000)

    // 4. 非正向步、无新帧、周期冲突覆盖、偏离倍率预测均中断合格计数。
    var interrupted = AutoScrollPacer(scrollFraction: 0.50)
    forward(&interrupted, userFraction: 0.50, shift: 450, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    assert(interrupted.tierQualifiedSteps == 2)
    interrupted.recordNonForwardStep()
    assert(interrupted.tierQualifiedSteps == 0)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140, receivedNewFrame: false)
    assert(interrupted.tier == .initial && interrupted.tierQualifiedSteps == 0)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140, unambiguous: false)
    assert(interrupted.tier == .initial && interrupted.tierQualifiedSteps == 0)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 500, activeMs: 140)
    forward(&interrupted, userFraction: 0.50, shift: 200, activeMs: 140) // 远低于 500 预测位移
    assert(interrupted.tier == .initial && interrupted.tierQualifiedSteps == 0)

    // 5. 首次过冲后 4 步合格试探恢复至 180/80（封顶初始档）；二次过冲永久锁在 300/140；legacy 模式首次即永锁。
    var overshoot = AutoScrollPacer(scrollFraction: 0.50)
    forward(&overshoot, userFraction: 0.50, shift: 450, activeMs: 140) // gain=1.0
    forward(&overshoot, userFraction: 0.50, shift: 800, activeMs: 140) // 首次过冲 (> safeCeiling 0.72)
    assert(overshoot.accelLocked && overshoot.overshootCount == 1 && overshoot.minInterval == 0.30 && overshoot.postScrollWaitNs == 140_000_000)
    for step in 1...4 {
        let sent = overshoot.nextStepFraction()
        let predicted = Int((1000.0 * sent * overshoot.measuredGain).rounded())
        forward(&overshoot, userFraction: 0.50, shift: min(620, predicted), activeMs: 200)
        if step < 4 { assert(overshoot.accelLocked) }
    }
    assert(!overshoot.accelLocked && overshoot.minInterval == 0.18 && overshoot.postScrollWaitNs == 80_000_000 && overshoot.maxTier == .initial)
    // 恢复后再连走 5 步快响应也不再冲 140/120。
    for _ in 0..<5 {
        let sent = overshoot.nextStepFraction()
        let predicted = Int((1000.0 * sent * overshoot.measuredGain).rounded())
        forward(&overshoot, userFraction: 0.50, shift: min(620, predicted), activeMs: 120)
    }
    assert(overshoot.tier == .initial && overshoot.minInterval == 0.18)
    // 第二次过冲：本轮不再试探恢复。
    forward(&overshoot, userFraction: 0.50, shift: 800, activeMs: 140)
    assert(overshoot.accelLocked && overshoot.overshootCount == 2 && overshoot.minInterval == 0.30)
    for _ in 0..<10 {
        let sent = overshoot.nextStepFraction()
        let predicted = Int((1000.0 * sent * overshoot.measuredGain).rounded())
        forward(&overshoot, userFraction: 0.50, shift: min(620, predicted), activeMs: 200)
    }
    assert(overshoot.accelLocked && overshoot.minInterval == 0.30 && overshoot.postScrollWaitNs == 140_000_000)

    var legacyOvershoot = AutoScrollPacer(scrollFraction: 0.50, legacyPace: true)
    forward(&legacyOvershoot, userFraction: 0.50, shift: 450, activeMs: 140)
    forward(&legacyOvershoot, userFraction: 0.50, shift: 800, activeMs: 140)
    for _ in 0..<10 {
        let sent = legacyOvershoot.nextStepFraction()
        let predicted = Int((1000.0 * sent * legacyOvershoot.measuredGain).rounded())
        forward(&legacyOvershoot, userFraction: 0.50, shift: min(620, predicted), activeMs: 200)
    }
    assert(legacyOvershoot.accelLocked && legacyOvershoot.minInterval == 0.30)

    // 6. 单调时钟补齐间隔计算。
    var mono = AutoScrollPacer(scrollFraction: 0.50)
    mono.scrollSentNs = 1_000_000_000
    assert(mono.remainingIntervalNs(nowNs: 1_120_000_000) == 60_000_000)
    assert(mono.remainingIntervalNs(nowNs: 1_200_000_000) == 0)
    print("PASS: two-tier adaptive pacing, anti-oscillation step-down, interruption reset and overshoot recovery")
}

func runAsync(_ body: @escaping @Sendable () async throws -> Void) {
    let sem = DispatchSemaphore(value: 0)
    var failure: Error?
    Task {
        do { try await body() } catch { failure = error }
        sem.signal()
    }
    sem.wait()
    if let failure { fatalError("async test failed: \(failure)") }
}

// CaptureSession 异步判稳回归：发轮基准无新帧宽限、动画中断、切手动及任务取消。
do {
    @Sendable func solidBuffer(gray: UInt8) -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &result)
        precondition(status == kCVReturnSuccess)
        let frame = result!
        CVPixelBufferLockBaseAddress(frame, [])
        let base = CVPixelBufferGetBaseAddress(frame)!
        let stride = CVPixelBufferGetBytesPerRow(frame)
        memset(base, Int32(gray), stride * 64)
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }

    // 1. 延迟出帧（滚后 70ms 才到新帧，早于 120ms 发轮基准宽限）：即使仅等 15ms 进入判稳也能等来新帧并记录 renderMs。
    runAsync {
        let session = CaptureSession()
        session.receiveFrame(solidBuffer(gray: 30))
        let dispatch = session.markScrollDispatch()
        Task {
            try? await Task.sleep(nanoseconds: 70_000_000)
            session.receiveFrame(solidBuffer(gray: 180))
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        let hit = try await session.stableSnapshot(
            after: dispatch.seq,
            scrollSentNs: dispatch.sentNs,
            noFrameGraceNs: 140_000_000,
            pollIntervalNs: 10_000_000
        )
        assert(hit != nil)
        assert(hit!.data[0] == 180)
        assert(hit!.metrics.receivedNewFrame)
        assert((hit!.metrics.renderMs ?? 0) >= 55.0)
        assert((hit!.metrics.postLastFrameWaitMs ?? -1) >= 0)
    }

    // 2. 持续动画中途停稳：变化帧期间重置连续计数，停稳后返回最终静止帧。
    runAsync {
        let session = CaptureSession()
        session.receiveFrame(solidBuffer(gray: 10))
        let dispatch = session.markScrollDispatch()
        Task {
            for gray: UInt8 in [50, 90, 130, 210] {
                try? await Task.sleep(nanoseconds: 18_000_000)
                session.receiveFrame(solidBuffer(gray: gray))
            }
        }
        let hit = try await session.stableSnapshot(
            after: dispatch.seq,
            scrollSentNs: dispatch.sentNs,
            noFrameGraceNs: 80_000_000,
            pollIntervalNs: 12_000_000
        )
        assert(hit != nil && hit!.data[0] == 210 && hit!.metrics.receivedNewFrame)
    }

    // 3. 判稳期间用户切手动（buffersFrames = true）：立即返回 nil 交由手动队列接管。
    runAsync {
        let session = CaptureSession()
        session.receiveFrame(solidBuffer(gray: 40))
        let dispatch = session.markScrollDispatch()
        Task {
            try? await Task.sleep(nanoseconds: 25_000_000)
            session.buffersFrames = true
        }
        let hit = try await session.stableSnapshot(
            after: dispatch.seq,
            scrollSentNs: dispatch.sentNs,
            noFrameGraceNs: 200_000_000,
            pollIntervalNs: 10_000_000
        )
        assert(hit == nil)
    }

    // 4. 任务取消：立即抛出 CancellationError 不挂起。
    runAsync {
        let session = CaptureSession()
        session.receiveFrame(solidBuffer(gray: 40))
        let dispatch = session.markScrollDispatch()
        let task = Task {
            try await session.stableSnapshot(
                after: dispatch.seq,
                scrollSentNs: dispatch.sentNs,
                noFrameGraceNs: 500_000_000,
                pollIntervalNs: 10_000_000
            )
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        task.cancel()
        do {
            _ = try await task.value
            fatalError("expected cancellation")
        } catch is CancellationError {
            // expected
        }
    }
    print("PASS: CaptureSession scroll-based grace, animation settle, manual handoff and cancellation")
}

// 端到端自动滚动集成压测：串联真实 CaptureSession + StitchSession + AutoScrollPacer，
// 覆盖快/慢/波动/动画/延迟出帧/过冲恢复/懒加载/跨段封存/稳妥与快速档，逐像素核对长图真值。
do {
    let simWidth = 160
    let simHeight = 300

    @Sendable func makeDocPixelBuffer(offset: Int, width: Int = simWidth, height: Int = simHeight,
                                      chrome: Bool = false, floatingButton: Bool = false) -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result)
        precondition(status == kCVReturnSuccess)
        let buffer = result!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let topBar = chrome ? 28 : 0
        let bottomBar = chrome ? 48 : 0
        for y in 0..<height {
            let isFixed = y < topBar || y >= height - bottomBar
            let rowId = isFixed ? (y + 50_000) : (y + offset)
            let rowPtr = base + y * stride
            for x in 0..<width {
                var h = UInt64(rowId + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                h ^= h >> 23
                let r = UInt8(h & 0xFF)
                let g = UInt8((h >> 8) & 0xFF)
                let b = UInt8((h >> 16) & 0xFF)
                // 32BGRA 小端字节序：[B, G, R, A]
                let p = x * 4
                rowPtr[p] = b
                rowPtr[p + 1] = g
                rowPtr[p + 2] = r
                rowPtr[p + 3] = 255
            }
        }
        if floatingButton {
            // 在底栏上方 16px 处画一个 28×28 孤立高对比度圆角按钮，验证高速滚屏下同样零残留。
            let btnBottom = height - bottomBar - 16
            let btnTop = max(topBar + 4, btnBottom - 28)
            let btnLeft = width / 2 - 14
            let btnRight = btnLeft + 28
            for y in btnTop..<btnBottom {
                let rowPtr = base + y * stride
                for x in btnLeft..<btnRight {
                    let p = x * 4
                    rowPtr[p] = 240; rowPtr[p + 1] = 240; rowPtr[p + 2] = 240; rowPtr[p + 3] = 255
                }
            }
        }
        return buffer
    }

    /// 生成期望的整张无浮层正文真值字节（首屏顶栏 + 全量滚动正文 + 末屏底栏）。
    @Sendable func expectedBodyRGB(finalOffset: Int, width: Int = simWidth, height: Int = simHeight, chrome: Bool = false) -> [UInt8] {
        let topBar = chrome ? 28 : 0
        let bottomBar = chrome ? 48 : 0
        let totalH = height + finalOffset
        var out = [UInt8](repeating: 0, count: width * totalH * 3)
        for y in 0..<totalH {
            let rowId: Int
            if y < topBar {
                rowId = y + 50_000
            } else if y >= totalH - bottomBar {
                rowId = (height - (totalH - y)) + 50_000
            } else {
                rowId = y
            }
            for x in 0..<width {
                var h = UInt64(rowId + 1) &* 6364136223846793005 &+ UInt64(x + 1) &* 1442695040888963407
                h ^= h >> 23
                let dst = (y * width + x) * 3
                out[dst] = UInt8(h & 0xFF)
                out[dst + 1] = UInt8((h >> 8) & 0xFF)
                out[dst + 2] = UInt8((h >> 16) & 0xFF)
            }
        }
        return out
    }

    @Sendable func extractRGB(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buf in
            let ctx = CGContext(
                data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return rgb
    }

    // 先收到内容相同的重绘，再收到真正的半屏位移。按判稳结果依次注入帧，
    // 避免依赖两个睡眠任务恰好以特定顺序唤醒。
    runAsync {
        let session = CaptureSession()
        var stitch = StitchSession()
        let frames = [0, 150, 300].map { makeDocPixelBuffer(offset: $0) }
        session.receiveFrame(frames[0])
        let first = try await session.stableSnapshot(pollIntervalNs: 1_000_000)!
        stitch.start(with: first.image, data: first.data)

        let firstWheel = session.markScrollDispatch()
        for index in frames.indices {
            let wheel = index == 2 ? session.markScrollDispatch() : firstWheel
            session.receiveFrame(frames[index])
            let hit = try await session.stableSnapshot(
                after: wheel.seq, scrollSentNs: wheel.sentNs, pollIntervalNs: 1_000_000
            )!
            let analysis = StitchSession.analyze(
                reference: stitch.previousData!, data: hit.data, height: hit.image.height,
                wantReverse: true, topInset: stitch.topInset, bottomInset: stitch.bottomInset,
                anchorSnapshot: [], currentOffset: stitch.currentOffset, allowAnchorRecovery: false
            )
            assert(hit.metrics.receivedNewFrame)
            let recheck = hit.metrics.needsScrollRecheck(shift: analysis.peeledShift)
            assert(recheck == (index == 0))
            if recheck { continue }
            let outcome = stitch.apply(analysis, image: hit.image, data: hit.data, allowRollback: true)
            guard case .appended(150, _, _) = outcome else { fatalError("lost overlap: \(outcome)") }
        }
        assert(stitch.totalHeight == 600)
        let image = stitchParts(stitch.assembler.allParts())!
        assert(extractRGB(image) == expectedBodyRGB(finalOffset: 300))

        // 到底时即使不断重绘，宽限也只能从原发轮时间算起。
        let expired = session.markScrollDispatch(at: DispatchTime.now().uptimeNanoseconds - 300_000_000)
        session.receiveFrame(frames[2])
        let bottom = try await session.stableSnapshot(
            after: expired.seq, scrollSentNs: expired.sentNs, pollIntervalNs: 1_000_000
        )!
        assert(!bottom.metrics.needsScrollRecheck(shift: 0))
    }
    print("PASS: duplicate redraw waits for real scroll, preserves both half-screen steps and allows bottom detection")

    struct SimStepPlan {
        let gain: Double
        let renderDelayMs: UInt64
        let animationFrames: Int
        let lazyExtendOnUnchanged: Int? // 在第几次 unchanged 时扩展文档高度
    }

    struct SimResult {
        let stitched: CGImage
        let finalOffset: Int
        let steps: Int
        let elapsedMs: Double
        let endTier: PaceTier
        let maxTierReached: PaceTier
        let endMaxTierCap: PaceTier
        let overshootCount: Int
        let accelLocked: Bool
        let noMatchCount: Int
        let activeMsLog: [Double]
    }

    func runIntegratedAutoScroll(
        userFraction: Double,
        legacyPace: Bool,
        maxOffset initialMaxOffset: Int,
        maxSteps: Int = 30,
        chrome: Bool = false,
        floatingButton: Bool = false,
        sealAtStep: Int? = nil,
        planForStep: @escaping @Sendable (Int) -> SimStepPlan
    ) -> SimResult {
        let sem = DispatchSemaphore(value: 0)
        var box: SimResult?
        var failure: Error?
        Task {
            do {
                let session = CaptureSession()
                var stitch = StitchSession()
                var pacer = AutoScrollPacer(scrollFraction: userFraction, legacyPace: legacyPace)
                var sealedImages: [CGImage] = []
                var currentOffset = 0
                var maxOffset = initialMaxOffset
                var unchanged = 0
                var steps = 0
                var noMatchCount = 0
                var maxTierReached: PaceTier = .initial
                var lazyExtended = false
                var activeMsLog: [Double] = []

                session.receiveFrame(makeDocPixelBuffer(offset: 0, chrome: chrome, floatingButton: floatingButton))
                guard let first = try await session.stableSnapshot() else {
                    fatalError("first frame missing")
                }
                stitch.start(with: first.image, data: first.data)

                let loopStartNs = DispatchTime.now().uptimeNanoseconds
                while steps < maxSteps {
                    let padNs = pacer.remainingIntervalNs()
                    if padNs > 0 { try await Task.sleep(nanoseconds: padNs) }

                    let stepIndex = steps
                    let plan = planForStep(stepIndex)
                    let frac = pacer.nextStepFraction()
                    pacer.lastSentFraction = frac

                    let rawDelta = Int((Double(simHeight) * frac * plan.gain).rounded())
                    let startOffset = currentOffset
                    let targetOffset = min(maxOffset, currentOffset + max(1, rawDelta))
                    let moved = targetOffset - startOffset
                    currentOffset = targetOffset

                    let animCount = max(1, plan.animationFrames)
                    let delayMs = plan.renderDelayMs
                    // 先构造帧再锁定发轮时间，彻底隔离 -Onone 造图开销与真实渲染延迟。
                    let prebuilt: [CVPixelBuffer] = moved > 0
                        ? (1...animCount).map { f in
                            makeDocPixelBuffer(offset: startOffset + moved * f / animCount, chrome: chrome, floatingButton: floatingButton)
                        }
                        : []
                    let dispatch = session.markScrollDispatch()
                    pacer.seqBeforeScroll = dispatch.seq
                    pacer.scrollSentNs = dispatch.sentNs

                    if !prebuilt.isEmpty {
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
                    }

                    try await Task.sleep(nanoseconds: pacer.postScrollDelayNs(unchanged: unchanged))
                    guard let hit = try await session.stableSnapshot(after: pacer.seqBeforeScroll, scrollSentNs: pacer.scrollSentNs) else {
                        fatalError("stableSnapshot unexpectedly returned nil at step \(stepIndex)")
                    }
                    let analysis = StitchSession.analyze(
                        reference: stitch.previousData!, data: hit.data, height: hit.image.height,
                        wantReverse: true, topInset: stitch.topInset, bottomInset: stitch.bottomInset,
                        anchorSnapshot: [], currentOffset: stitch.currentOffset, allowAnchorRecovery: false
                    )
                    let outcome = stitch.apply(analysis, image: hit.image, data: hit.data, allowRollback: true)
                    // test.sh 使用 -Onone 编译，未优化像素循环比 -O 慢 ~20×；此处按真实判稳耗时 + 1.5ms（-O 实测拼接中位数）输入调速器，
                    // 真实 -O 端到端含分析耗时由 benchmark-pace.sh 验证。
                    let activeMs = pacer.scrollSentNs.map {
                        (hit.metrics.settledAtNs >= $0 ? Double(hit.metrics.settledAtNs - $0) / 1_000_000.0 : 0) + 1.5
                    }
                    if let activeMs { activeMsLog.append(activeMs) }

                    switch outcome {
                    case .appended(let d, let top, let bottom):
                        steps += 1
                        unchanged = 0
                        pacer.calibrateAfterForwardStep(
                            shift: d, viewportHeight: hit.image.height,
                            topInset: stitch.topInset, bottomInset: stitch.bottomInset,
                            topOverlay: top, bottomOverlay: bottom,
                            userFraction: userFraction, wasRecovering: false,
                            receivedNewFrame: hit.metrics.receivedNewFrame,
                            unambiguousForward: true,
                            activeStepMs: activeMs,
                            pollAttempts: hit.metrics.pollAttempts
                        )
                        if pacer.tier > maxTierReached { maxTierReached = pacer.tier }
                        if let sealStep = sealAtStep, steps == sealStep {
                            let parts = stitch.sealSegment(maxSearchFromBottom: 40)!
                            sealedImages.append(stitchParts(parts)!)
                        }
                    case .refreshedTail:
                        pacer.recordNonForwardStep()
                        unchanged += 1
                        if !lazyExtended, let trigger = plan.lazyExtendOnUnchanged, unchanged == trigger {
                            lazyExtended = true
                            maxOffset += simHeight
                        }
                        if unchanged >= 5 {
                            steps = maxSteps // 触底结束
                        }
                    case .noMatch, .periodicConflict:
                        noMatchCount += 1
                        pacer.recordNonForwardStep()
                        // 模拟过冲失配回退半步恢复
                        currentOffset = max(startOffset, currentOffset - moved / 2)
                        session.receiveFrame(makeDocPixelBuffer(offset: currentOffset, chrome: chrome, floatingButton: floatingButton))
                        pacer.slowDownForRecovery()
                    default:
                        fatalError("unexpected outcome \(outcome) at step \(stepIndex)")
                    }
                }
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- loopStartNs) / 1_000_000.0
                let stitched = stitchParts(sealedImages + stitch.assembler.allParts())!
                box = SimResult(
                    stitched: stitched, finalOffset: currentOffset, steps: steps, elapsedMs: elapsedMs,
                    endTier: pacer.tier, maxTierReached: maxTierReached, endMaxTierCap: pacer.maxTier,
                    overshootCount: pacer.overshootCount, accelLocked: pacer.accelLocked, noMatchCount: noMatchCount,
                    activeMsLog: activeMsLog
                )
            } catch {
                failure = error
            }
            sem.signal()
        }
        sem.wait()
        if let failure { fatalError("integrated auto-scroll test failed: \(failure)") }
        return box!
    }

    // 场景 1：快响应长文（15ms 出帧，12 步，标准档）—— 新版升到 tier2、逐像素一致、且明显快于 legacyPace。
    let fastNew = runIntegratedAutoScroll(userFraction: 0.50, legacyPace: false, maxOffset: 5000, maxSteps: 12) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
    }
    let fastOld = runIntegratedAutoScroll(userFraction: 0.50, legacyPace: true, maxOffset: 5000, maxSteps: 12) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
    }
    assert(fastNew.endTier == .fast2 && fastOld.endTier == .initial,
           "fastNew end=\(fastNew.endTier.label) max=\(fastNew.maxTierReached.label) cap=\(fastNew.endMaxTierCap.label) noMatch=\(fastNew.noMatchCount) activeMs=\(fastNew.activeMsLog.map { Int($0.rounded()) })")
    assert(fastNew.noMatchCount == 0 && fastOld.noMatchCount == 0)
    assert(fastNew.stitched.height == simHeight + fastNew.finalOffset)
    assert(extractRGB(fastNew.stitched) == expectedBodyRGB(finalOffset: fastNew.finalOffset))
    assert(extractRGB(fastOld.stitched) == expectedBodyRGB(finalOffset: fastOld.finalOffset))
    assert(fastNew.elapsedMs < fastOld.elapsedMs * 0.88,
           "new pace (\(fastNew.elapsedMs)ms) should beat legacy (\(fastOld.elapsedMs)ms)")
    print(String(format: "PASS: integrated fast page A/B (new=%.0fms tier=%@ vs legacy=%.0fms, pixel-exact)",
                 fastNew.elapsedMs, fastNew.endTier.label, fastOld.elapsedMs))

    // 场景 2：慢响应页（85ms 出帧）—— 稳留 initial 不盲目升档，零回退，逐像素一致。
    let slowNew = runIntegratedAutoScroll(userFraction: 0.50, legacyPace: false, maxOffset: 5000, maxSteps: 6) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 85, animationFrames: 1, lazyExtendOnUnchanged: nil)
    }
    assert(slowNew.maxTierReached == .initial && slowNew.endTier == .initial && slowNew.noMatchCount == 0)
    assert(extractRGB(slowNew.stitched) == expectedBodyRGB(finalOffset: slowNew.finalOffset))
    print("PASS: integrated slow page (85ms render) stays at initial without oscillation")

    // 场景 3：中途卡顿（前 9 步 15ms 升至 tier2，第 10 步 170ms 极端延迟 + 后续 85ms 慢渲染）——
    // 发轮基准 230ms 宽限接住延迟帧，不误判触底，随后逐级退档并封顶防震荡，逐像素一致。
    let slowdown = runIntegratedAutoScroll(userFraction: 0.50, legacyPace: false, maxOffset: 6000, maxSteps: 14) { idx in
        if idx < 9 {
            return SimStepPlan(gain: 1.0, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
        } else if idx == 9 {
            return SimStepPlan(gain: 1.0, renderDelayMs: 170, animationFrames: 1, lazyExtendOnUnchanged: nil)
        } else {
            return SimStepPlan(gain: 1.0, renderDelayMs: 85, animationFrames: 1, lazyExtendOnUnchanged: nil)
        }
    }
    assert(slowdown.maxTierReached == .fast2,
           "slowdown max=\(slowdown.maxTierReached.label) activeMs=\(slowdown.activeMsLog.map { Int($0.rounded()) })")
    assert(slowdown.endTier < .fast2 && slowdown.endMaxTierCap < .fast2,
           "slowdown end=\(slowdown.endTier.label) cap=\(slowdown.endMaxTierCap.label)")
    assert(slowdown.noMatchCount == 0)
    assert(extractRGB(slowdown.stitched) == expectedBodyRGB(finalOffset: slowdown.finalOffset))
    print("PASS: integrated mid-capture slowdown + 170ms delayed frame handled cleanly without false bottom")

    // 场景 4：顶底固定栏 + 底部悬浮按钮 + 3 帧平滑动画（共 45ms）—— 动画停稳后浮层零残留、正文逐像素一致。
    let animatedChrome = runIntegratedAutoScroll(
        userFraction: 0.50, legacyPace: false, maxOffset: 5000, maxSteps: 8, chrome: true, floatingButton: true
    ) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 45, animationFrames: 3, lazyExtendOnUnchanged: nil)
    }
    assert(animatedChrome.noMatchCount == 0)
    // 校验除末屏底栏上方悬浮按钮所在最后一段之外的所有正文行（末屏保留窗口实际画面）完全无按钮残影。
    let stitchedRGB = extractRGB(animatedChrome.stitched)
    let truthRGB = expectedBodyRGB(finalOffset: animatedChrome.finalOffset, chrome: true)
    let safeCheckRows = animatedChrome.stitched.height - simHeight // 全部已提交滚动正文区
    assert(safeCheckRows > 450)
    assert(Array(stitchedRGB.prefix(safeCheckRows * simWidth * 3)) == Array(truthRGB.prefix(safeCheckRows * simWidth * 3)))
    print("PASS: integrated fixed chrome + floating button + 3-frame smooth scroll animation leaves zero ghosts")

    // 场景 5：过冲（1.75× 倍率突增）→ 保持 1.75× 稳走 4 步触发 180/80 试探恢复 → 2.4× 二次过冲永久锁 300/140，全图逐像素一致。
    let overshootSim = runIntegratedAutoScroll(userFraction: 0.50, legacyPace: false, maxOffset: 8000, maxSteps: 13) { idx in
        if idx == 0 {
            return SimStepPlan(gain: 1.0, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
        } else if idx <= 5 {
            return SimStepPlan(gain: 1.75, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
        } else {
            return SimStepPlan(gain: 2.40, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: nil)
        }
    }
    assert(overshootSim.overshootCount >= 2 && overshootSim.accelLocked && overshootSim.endMaxTierCap == .initial,
           "overshoot count=\(overshootSim.overshootCount) locked=\(overshootSim.accelLocked) cap=\(overshootSim.endMaxTierCap.label)")
    assert(extractRGB(overshootSim.stitched) == expectedBodyRGB(finalOffset: overshootSim.finalOffset))
    print("PASS: integrated overshoot recovery probe and second-overshoot conservative lock")

    // 场景 6：跨段封存 + 快速档（85%）+ 底部懒加载（第 2 次无变化后延迟追加一屏再真正触底）。
    let sealedLazy = runIntegratedAutoScroll(
        userFraction: 0.85, legacyPace: false, maxOffset: 1500, maxSteps: 20, sealAtStep: 5
    ) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 15, animationFrames: 1, lazyExtendOnUnchanged: 2)
    }
    assert(sealedLazy.maxTierReached >= .fast1)
    assert(sealedLazy.finalOffset == 1500 + simHeight) // 确认接住了懒加载新增的一整屏
    assert(extractRGB(sealedLazy.stitched) == expectedBodyRGB(finalOffset: sealedLazy.finalOffset))
    print("PASS: integrated fast preset (85%) + mid-capture segment seal + lazy-load bottom continuation")

    // 场景 7：稳妥档（25%）全程不升档且逐像素一致。
    let gentleSim = runIntegratedAutoScroll(userFraction: 0.25, legacyPace: false, maxOffset: 5000, maxSteps: 7) { _ in
        SimStepPlan(gain: 1.0, renderDelayMs: 10, animationFrames: 1, lazyExtendOnUnchanged: nil)
    }
    assert(gentleSim.maxTierReached == .initial && gentleSim.endTier == .initial)
    assert(extractRGB(gentleSim.stitched) == expectedBodyRGB(finalOffset: gentleSim.finalOffset))
    print("PASS: integrated gentle preset (25%) stays at initial pace with pixel-exact output")
}

// Codex 实录回归测试（对应 2026-12-22 17:01/17:10 日志）：
// 1. 稀疏对话页在半屏位移（> bodyH/4）时，重叠区内新出现临时吸顶条 + 居中 hover 操作条，
//    行级截尾 edgesAgree 仍精准命中真实位移，同时不相关帧仍被严格拒绝；
// 2. StitchAssembler 的 topInset 不再被单步瞬时高值永久锁死，持续顶部栏第 2 步起生效并在消失后回落；
// 3. AutoScrollPacer.nextBacktrackStep() 三次回退累计 > 1.0× 步长，且 slowDownForRecovery 逐级收紧 maxTier；
// 4. 自动回退期间启用锚点恢复时，即便上一帧局部失效也能跨回历史锚点无缝续接。
do {
    // 1) edgesAgree 行级截尾抗局部浮层/吸顶条干扰
    let h = 1880
    let bottomInset = 220
    let bodyH = h - bottomInset
    let shift = 940 // 50% 视口，远超 bodyH/4（~415px），必经 edgesAgree 复核
    let blankRow = [UInt8](repeating: 250, count: sampleWidth * 4)

    func chatTextRow(_ seed: Int) -> [UInt8] {
        var row = [UInt8](repeating: 250, count: sampleWidth * 4)
        let block = UInt64(seed / 5 + 1) &* 6364136223846793005
        let startCol = 14 + Int((block >> 12) % 20)
        let spanCols = 18 + Int((block >> 24) % 44)
        let endCol = min(sampleWidth - 8, startCol + spanCols)
        for x in startCol..<endCol {
            var hash = UInt64(seed + 7) &* 6364136223846793005 &+ UInt64(x + 3) &* 1442695040888963407
            hash ^= hash >> 21
            if (hash & 3) != 0 {
                row[x * 4] = UInt8(35 + (hash & 55))
                row[x * 4 + 1] = UInt8(45 + ((hash >> 8) & 55))
                row[x * 4 + 2] = UInt8(55 + ((hash >> 16) & 55))
            }
            row[x * 4 + 3] = 255
        }
        return row
    }

    // 稀疏留白 + 文本行（模拟 Codex 对话气泡与留白）
    let docRows: [[UInt8]] = (0..<(h + shift + 3000)).map { y in
        ((y / 28) % 2 == 0) ? chatTextRow(y) : blankRow
    }
    let barRow = chatTextRow(99001)
    let stickyRow = chatTextRow(99002)
    let hoverRow = chatTextRow(99003)

    func codexFrame(_ offset: Int, stickyTop: Int = 0, midHoverRange: Range<Int>? = nil) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(h * sampleWidth * 4)
        for y in 0..<h {
            if y >= bodyH {
                out.append(contentsOf: barRow)
            } else if y < stickyTop {
                out.append(contentsOf: stickyRow)
            } else if let midHoverRange, midHoverRange.contains(y) {
                out.append(contentsOf: hoverRow)
            } else {
                out.append(contentsOf: docRows[offset + y])
            }
        }
        return out
    }

    // 重叠区有效高 = 1880 - 220 - 940 = 720px；注入 58px 临时吸顶条 + 居中 36px hover 操作栏（双边边缘计入约占总边缘 25–35%）
    let f0 = codexFrame(0)
    let f1 = codexFrame(shift, stickyTop: 58, midHoverRange: 340..<376)
    let hit = displacementPair(f0, f1, height: h, wantReverse: true, topInset: 0, bottomInset: bottomInset)
    assert(hit.forward == shift && hit.reverse == nil,
           "Codex sticky header + mid hover icons must still match shift=\(shift), got \(String(describing: hit))")

    let far = codexFrame(2800, stickyTop: 58, midHoverRange: 340..<376)
    let miss = displacementPair(f0, far, height: h, wantReverse: true, topInset: 0, bottomInset: bottomInset)
    assert(miss.forward == nil && miss.reverse == nil,
           "Unrelated sparse Codex frames must still be rejected, got \(String(describing: miss))")
    print("PASS: Codex sparse chat with sudden sticky header + mid hover bar matches half-screen shift and rejects unrelated frames")

    // 2) topInset 瞬时尖峰不锁死，持续吸顶栏生效并在消失后自然回落
    var topAsm = StitchAssembler()
    topAsm.start(with: document(0, height: 600))
    assert(topAsm.append(document(200, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 0))
    assert(topAsm.append(document(400, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 103))
    assert(topAsm.topInset == 0, "Single transient 103px top spike must not latch topInset, got \(topAsm.topInset)")
    assert(topAsm.append(document(600, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 0))
    assert(topAsm.topInset == 0)

    assert(topAsm.append(document(800, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 59))
    assert(topAsm.append(document(1000, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 59))
    assert(topAsm.topInset == 59, "Persistent 59px sticky header must confirm on 2nd consecutive step, got \(topAsm.topInset)")
    assert(topAsm.append(document(1200, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 0))
    assert(topAsm.append(document(1400, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 0))
    assert(topAsm.append(document(1600, height: 600), shift: 200, detectedBottomInset: 100, detectedTopInset: 0))
    assert(topAsm.topInset == 0, "Cleared sticky header must decay topInset back to 0, got \(topAsm.topInset)")
    print("PASS: topInset ignores transient spikes, confirms persistent headers, and decays cleanly")

    // 3) AutoScrollPacer 三次回退累计 > 1.0× 步长 + slowDownForRecovery 逐级收紧 maxTier
    var pStd = AutoScrollPacer(scrollFraction: 0.50)
    pStd.lastSentFraction = 0.50
    pStd.tier = .fast2
    let b1 = pStd.nextBacktrackStep()!
    pStd.slowDownForRecovery(capMaxTier: pStd.recovery.attempts == 1)
    assert(pStd.maxTier == .fast1 && pStd.tier == .initial)
    let b2 = pStd.nextBacktrackStep()!
    pStd.slowDownForRecovery(capMaxTier: pStd.recovery.attempts == 1)
    assert(pStd.maxTier == .fast1, "Repeated backtracks within one failure episode must not double-drop maxTier")
    let b3 = pStd.nextBacktrackStep()!
    assert(pStd.nextBacktrackStep() == nil, "Must stop after 3 backtrack attempts")
    assert(b1 + b2 + b3 > 0.50 * 1.15, "Three backtracks must exceed 1 full step (0.50), got \(b1 + b2 + b3)")

    // 恢复后再发第二次失配，应进一步封顶回 initial
    pStd.recovery.recovered()
    pStd.tier = .fast1
    assert(pStd.nextBacktrackStep() != nil)
    pStd.slowDownForRecovery(capMaxTier: pStd.recovery.attempts == 1)
    assert(pStd.maxTier == .initial, "Second recovery episode must cap maxTier at initial")

    var pFast = AutoScrollPacer(scrollFraction: 0.85)
    pFast.lastSentFraction = 0.65
    let fb1 = pFast.nextBacktrackStep()!
    let fb2 = pFast.nextBacktrackStep()!
    let fb3 = pFast.nextBacktrackStep()!
    assert(fb1 + fb2 + fb3 > 0.65 * 1.15, "Fast preset 3 backtracks must exceed 1 full step (0.65), got \(fb1 + fb2 + fb3)")
    print("PASS: auto backtrack spans >1 full step across 3 attempts and caps maxTier one tier per failure episode")

    // 4) 自动回退启用锚点恢复：上一帧局部失配时，跨回历史锚点位置仍可自动重对齐并无损续拼
    var anchorSession = StitchSession()
    let af0 = document(0, height: 600)
    let af1 = document(280, height: 600)
    let af2 = document(560, height: 600)
    anchorSession.start(with: af0, data: pixels(af0))
    for frame in [af1, af2] {
        let d = pixels(frame)
        let a = StitchSession.analyze(reference: anchorSession.previousData!, data: d, height: 600,
                                      wantReverse: true, topInset: anchorSession.topInset, bottomInset: anchorSession.bottomInset,
                                      anchorSnapshot: [], currentOffset: anchorSession.currentOffset, allowAnchorRecovery: false)
        let out = anchorSession.apply(a, image: frame, data: d, allowRollback: true)
        if case .appended = out {} else { fatalError("Expected append in anchor setup, got \(out)") }
    }
    // 模拟回退跨到偏移 220（距离上一帧 560 为 340px，但故意把 reference 换成不匹配噪声以模拟 Codex 上一帧重绘失效）
    let backFrame = document(220, height: 600)
    let backData = pixels(backFrame)
    let corruptedRef = [UInt8](repeating: 120, count: 600 * sampleWidth * 4)
    let recovered = StitchSession.analyze(
        reference: corruptedRef, data: backData, height: 600, wantReverse: true,
        topInset: anchorSession.topInset, bottomInset: anchorSession.bottomInset,
        anchorSnapshot: anchorSession.anchors.snapshot(), currentOffset: anchorSession.currentOffset,
        allowAnchorRecovery: true
    )
    assert(recovered.recoveredViaAnchor && recovered.rollbackDistance == 340,
           "Backtrack with anchor recovery must resolve rollback=340 via anchor, got \(recovered)")
    let rbOut = anchorSession.apply(recovered, image: backFrame, data: backData, allowRollback: true)
    assert(rbOut == .rolledBack(applied: 340, reachedStart: false, recoveredViaAnchor: true))
    assert(anchorSession.currentOffset == 220)
    print("PASS: automatic recovery mode leverages anchor history when previous frame cannot match")
}

// MARK: - P0 回归测试：停止超时不挂死与停止后忽略迟到帧
do {
    let sem = DispatchSemaphore(value: 0)
    Task {
        // 1) 未超时的清理应立刻返回 true
        let fastOK = await awaitWithTimeout(timeoutNs: 1_000_000_000) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(fastOK, "awaitWithTimeout should return true when operation finishes in time")

        // 2) 忽略取消的挂起操作必须在超时后返回 false，不得阻塞调用方
        let startNs = DispatchTime.now().uptimeNanoseconds
        final class HoldBox: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, Never>?
            func store(_ c: CheckedContinuation<Void, Never>) { lock.withLock { cont = c } }
            func resumePending() {
                let c: CheckedContinuation<Void, Never>? = lock.withLock {
                    let cur = cont; cont = nil; return cur
                }
                c?.resume()
            }
        }
        let hold = HoldBox()
        let hungOK = await awaitWithTimeout(timeoutNs: 120_000_000) {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                hold.store(c)
            }
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        hold.resumePending()
        assert(!hungOK, "awaitWithTimeout must return false on hanging operation")
        assert(elapsedMs < 800, "awaitWithTimeout took too long (\(elapsedMs) ms), likely waited on child task")

        // 3) clearBuffersAndStopReceiving() 后，后续到达的帧不再进入手动缓冲队列
        let session = CaptureSession()
        session.buffersFrames = true
        session.clearBuffersAndStopReceiving()
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb)
        assert(status == kCVReturnSuccess && pb != nil)
        session.receiveFrame(pb!)
        let snap = try? session.nextSnapshot()
        assert(snap == nil, "Stopped CaptureSession must ignore late frames")

        print("PASS: awaitWithTimeout unblocks hanging stop and stopped CaptureSession drops late frames")
        sem.signal()
    }
    assert(sem.wait(timeout: .now() + 5) == .success, "Timeout test deadlocked")
}

// MARK: - P1-1 回归测试：windowCrop 贴边容差收敛与越界拒绝
do {
    let win = CGRect(x: 100, y: 200, width: 800, height: 600)
    // 2.0pt 越界在 2.5pt 容差内应被收敛到窗口内部，且默认容差 0 仍严格拒绝
    let slightOvershoot = CGRect(x: 98, y: 198, width: 804, height: 604)
    assert(windowCrop(selection: slightOvershoot, window: win) == nil, "Default zero tolerance must reject overshoot")
    assert(windowCrop(selection: slightOvershoot, window: win, edgeTolerance: 2.5) == CGRect(x: 0, y: 0, width: 800, height: 600),
           "2.0pt overshoot within 2.5pt tolerance must clamp cleanly into window")

    // 刚好 2.5pt 贴边容差边界应被接受并收敛
    let exactBoundary = CGRect(x: 97.5, y: 210, width: 400, height: 300)
    assert(windowCrop(selection: exactBoundary, window: win, edgeTolerance: 2.5) == CGRect(x: 0, y: 10, width: 397.5, height: 300))

    // 超过 2.5pt 越界必须拒绝
    let overLimit = CGRect(x: 97.4, y: 210, width: 400, height: 300)
    assert(windowCrop(selection: overLimit, window: win, edgeTolerance: 2.5) == nil, "Overshoot beyond 2.5pt must be rejected")
    print("PASS: windowCrop edgeTolerance clamps within 2.5pt and rejects beyond tolerance")
}

// MARK: - P1-3 回归测试：屏幕录制权限错误识别
do {
    let declined = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue, userInfo: nil)
    assert(isScreenCapturePermissionError(declined), "SCStreamError.userDeclined must be recognized as permission error")

    let localizedPerm = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen recording permission denied"])
    assert(isScreenCapturePermissionError(localizedPerm), "Localized permission description must be recognized")

    let unrelated = NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display disconnected"])
    assert(!isScreenCapturePermissionError(unrelated), "Non-permission error must not be misclassified")
    print("PASS: isScreenCapturePermissionError classifies permission vs non-permission errors")
}

// MARK: - P1-4 回归测试：停止热键持有条件（防止 targetApp 为空或切应用时全局劫持 Esc）
do {
    assert(shouldHoldStopHotkeys(capturing: true, targetPID: 100, frontmostPID: 100),
           "Must hold stop hotkeys when capturing and target app is frontmost")
    assert(!shouldHoldStopHotkeys(capturing: true, targetPID: nil, frontmostPID: 100),
           "Must NOT hold global stop hotkeys when targetApp is unknown")
    assert(!shouldHoldStopHotkeys(capturing: true, targetPID: 100, frontmostPID: 200),
           "Must NOT hold stop hotkeys when another app is frontmost")
    assert(!shouldHoldStopHotkeys(capturing: true, targetPID: 100, frontmostPID: nil),
           "Must NOT hold stop hotkeys when frontmost app is unknown")
    assert(!shouldHoldStopHotkeys(capturing: false, targetPID: 100, frontmostPID: 100),
           "Must NOT hold stop hotkeys outside capturing phase")
    print("PASS: shouldHoldStopHotkeys prevents global Esc hijack when target is nil or inactive")
}

// MARK: - P1-5 回归测试：.stopping 收尾期间禁止放弃操作
do {
    assert(canDiscardCapture(capturing: true, stopping: false, hasCapture: false))
    assert(canDiscardCapture(capturing: false, stopping: false, hasCapture: true))
    assert(!canDiscardCapture(capturing: false, stopping: false, hasCapture: false))
    assert(!canDiscardCapture(capturing: false, stopping: true, hasCapture: true),
           "Must reject discard while stopping to prevent racing pending segment seals")
    assert(!canDiscardCapture(capturing: true, stopping: true, hasCapture: true))
    print("PASS: canDiscardCapture blocks discard during stopping phase")
}

// MARK: - P1-6 回归测试：多段导出冲突检测与保存代次校验
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("longshot-p16-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = dir.appendingPathComponent("demo.jpg")
    let urls = segmentedExportURLs(baseURL: base, count: 3, fileExtension: "jpg")
    assert(urls.map(\.lastPathComponent) == ["demo_01.jpg", "demo_02.jpg", "demo_03.jpg"])
    assert(existingFileConflicts(for: urls).isEmpty, "Empty directory must report zero conflicts")

    try! Data([0xFF]).write(to: urls[1])
    let conflicts = existingFileConflicts(for: urls)
    assert(conflicts.map(\.lastPathComponent) == ["demo_02.jpg"], "Existing segment file must be detected before overwrite")

    assert(shouldMarkSaved(saveToken: 7, currentToken: 7), "Matching token may mark capture saved")
    assert(!shouldMarkSaved(saveToken: 7, currentToken: 8), "Stale background save callback must not pollute new capture")
    print("PASS: segmentedExportURLs/existingFileConflicts and shouldMarkSaved verified")
}

// MARK: - 回归测试：自动回退归位/回滚零净推进熔断（防止全屏失配无限“下滑→回退”死循环）
do {
    // 1) 复现日志场景：起点下滚失配 → 3 次回退退回原点命中 unchanged → 允许缩步长再试 1 轮 → 仍归位则立即熔断
    var p = AutoScrollPacer(scrollFraction: 0.50)
    p.recordHeightProgress(2000)
    let firstSent = p.nextStepFraction() // 0.45
    p.lastSentFraction = firstSent
    assert(p.nextBacktrackStep() != nil)
    assert(p.nextBacktrackStep() != nil)
    assert(p.nextBacktrackStep() != nil)
    // 第 1 轮回退归位（未突破高水位 2000）
    assert(!p.recordRecoveryStall(currentHeight: 2000),
           "First zero-progress recovery cycle should allow one reduced-step retry")
    assert(p.stalledRecoveryCycles == 1 && p.recovery.attempts == 0)
    assert(p.recovery.fraction < firstSent && p.recovery.fraction >= 0.25,
           "Step fraction must shrink below actual sent step \(firstSent), got \(p.recovery.fraction)")
    // 第 2 轮缩小步长下滚后依然失配并回退归位 → 必须熔断
    p.lastSentFraction = p.nextStepFraction()
    assert(p.nextBacktrackStep() != nil)
    assert(p.nextBacktrackStep() != nil)
    assert(p.nextBacktrackStep() != nil)
    assert(p.recordRecoveryStall(currentHeight: 2000),
           "Second zero-progress recovery cycle at same high-water mark must abort auto scroll")
    assert(p.stalledRecoveryCycles == AutoScrollPacer.maxStalledRecoveryCycles)

    // 2) 合法高增益过冲自救：第 1 轮回退归位后缩步长成功突破高水位，停滞计数清零，可正常继续
    var pRecover = AutoScrollPacer(scrollFraction: 0.50)
    pRecover.recordHeightProgress(2000)
    pRecover.lastSentFraction = 0.45
    assert(pRecover.nextBacktrackStep() != nil)
    assert(!pRecover.recordRecoveryStall(currentHeight: 2000))
    assert(pRecover.stalledRecoveryCycles == 1)
    pRecover.recordHeightProgress(3200)
    assert(pRecover.stalledRecoveryCycles == 0 && pRecover.highWaterMarkHeight == 3200)

    // 3) 中途障碍区来回横跳：在 H=10000 失配回退到 9800（stalled=1），补回 10000 不清零计数，再次回退到 9800 立刻熔断
    var pMid = AutoScrollPacer(scrollFraction: 0.50)
    pMid.recordHeightProgress(10000)
    pMid.lastSentFraction = 0.50
    assert(pMid.nextBacktrackStep() != nil)
    assert(!pMid.recordRecoveryStall(currentHeight: 9800))
    assert(pMid.stalledRecoveryCycles == 1)
    // 重新前进补回原高水位 10000（未突破 >10000），停滞计数必须保留
    pMid.recordHeightProgress(10000)
    assert(pMid.stalledRecoveryCycles == 1)
    assert(pMid.nextBacktrackStep() != nil)
    assert(pMid.recordRecoveryStall(currentHeight: 9800),
           "Repeated rewind oscillation below same high-water mark must abort auto scroll")
    print("PASS: AutoScrollPacer high-water stall circuit breaker prevents infinite scroll-backtrack loops")
}

// MARK: - 回归测试：默认全屏多栏静态侧边栏隔离匹配、浮层防误报与无关帧拒绝
do {
    func makeMultiPaneImage(
        width: Int = 960,
        height: Int = 600,
        scrollOffset: Int,
        leftSidebarFraction: Double,
        rightSidebarFraction: Double,
        paneTopBar: Int = 0,
        paneBottomBar: Int = 0,
        bodySeed: Int = 0
    ) -> CGImage {
        let bytesPerRow = width * 4
        var buf = [UInt8](repeating: 250, count: bytesPerRow * height)
        let leftEnd = Int((Double(width) * leftSidebarFraction).rounded())
        let rightStart = width - Int((Double(width) * rightSidebarFraction).rounded())

        func paintRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            let cx0 = max(0, x0), cx1 = min(width, x1)
            let cy0 = max(0, y0), cy1 = min(height, y1)
            guard cx0 < cx1, cy0 < cy1 else { return }
            for y in cy0..<cy1 {
                let rowOff = y * bytesPerRow
                for x in cx0..<cx1 {
                    let p = rowOff + x * 4
                    buf[p] = r; buf[p + 1] = g; buf[p + 2] = b; buf[p + 3] = 255
                }
            }
        }

        // 1) 左侧静态侧边栏（带密集菜单项文字条和图标，模拟 IDE 文件树 / 聊天列表）
        if leftEnd > 0 {
            paintRect(0, 0, leftEnd, height, 236, 238, 242)
            paintRect(leftEnd - 2, 0, leftEnd, height, 200, 204, 212)
            var y = 14
            var item = 0
            while y + 12 < height {
                let barW = max(24, min(leftEnd - 30, 40 + ((item * 37 + 19) % max(20, leftEnd - 60))))
                paintRect(16, y, 16 + barW, y + 7, 45, 52, 66)
                paintRect(16, y + 10, 16 + barW * 2 / 3, y + 13, 130, 136, 150)
                y += 28
                item += 1
            }
        }

        // 2) 右侧静态辅助栏（带不同节奏的固定卡片/属性项）
        if rightStart < width {
            paintRect(rightStart, 0, width, height, 240, 242, 246)
            paintRect(rightStart, 0, rightStart + 2, height, 200, 204, 212)
            var y = 18
            var item = 0
            while y + 16 < height {
                let rw = width - rightStart
                let barW = max(20, min(rw - 28, 35 + ((item * 53 + 11) % max(20, rw - 52))))
                paintRect(rightStart + 14, y, rightStart + 14 + barW, y + 8, 50, 58, 74)
                paintRect(rightStart + 14, y + 12, rightStart + 14 + barW / 2, y + 15, 118, 126, 142)
                y += 34
                item += 1
            }
        }

        // 3) 中间/主滚动正文栏（每行高度与横坐标非周期唯一，可精确验证位移与逐像素拼接）
        let paneW = max(1, rightStart - leftEnd)
        paintRect(leftEnd, 0, rightStart, height, 255, 255, 255)
        for y in 0..<height {
            let docY = y + scrollOffset
            let lineIdx = docY / 24
            let inLine = docY % 24
            if inLine >= 4 && inLine < 14 {
                let h1 = (lineIdx &* 1103515245 &+ 12345 &+ bodySeed &* 7919) & 0x7fff_ffff
                let h2 = (lineIdx &* 2246822519 &+ 3266489917 &+ bodySeed &* 104729) & 0x7fff_ffff
                let segCount = 2 + (h1 % 3)
                for s in 0..<segCount {
                    let sHash = (h1 ^ (h2 &* (s + 1))) & 0x7fff_ffff
                    let segStart = leftEnd + 16 + (s * (paneW - 32) / segCount) + (sHash % 14)
                    let segLen = max(16, min((paneW - 40) / segCount - 10, 22 + ((sHash >> 5) % max(18, paneW / 4))))
                    let shade = UInt8(30 + ((sHash >> 11) % 85))
                    let accent = UInt8(35 + ((sHash >> 17) % 110))
                    paintRect(segStart, y, min(rightStart - 12, segStart + segLen), y + 1, shade, accent, UInt8(255 - Int(shade) / 2))
                }
            }
        }

        // 4) 滚动主栏内部的真实顶/底固定栏（可选）
        if paneTopBar > 0 {
            paintRect(leftEnd, 0, rightStart, paneTopBar, 246, 247, 250)
            paintRect(leftEnd + 20, paneTopBar / 2 - 5, min(rightStart - 20, leftEnd + 160), paneTopBar / 2 + 5, 32, 36, 44)
            paintRect(leftEnd, paneTopBar - 2, rightStart, paneTopBar, 210, 214, 222)
        }
        if paneBottomBar > 0 {
            let by = height - paneBottomBar
            paintRect(leftEnd, by, rightStart, height, 246, 247, 250)
            paintRect(leftEnd, by, rightStart, by + 2, 210, 214, 222)
            paintRect(leftEnd + 24, by + 16, rightStart - 24, height - 14, 255, 255, 255)
            paintRect(leftEnd + 36, by + paneBottomBar / 2 - 4, min(rightStart - 36, leftEnd + 180), by + paneBottomBar / 2 + 4, 90, 96, 110)
        }

        let provider = CGDataProvider(data: Data(buf) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    // 1) 双栏窗口：左 32% 静止侧栏 + 右 68% 滚动正文（正向多步 + 反向回退 + 零虚报浮层）
    let dual0 = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.32, rightSidebarFraction: 0)
    let dual1 = makeMultiPaneImage(scrollOffset: 260, leftSidebarFraction: 0.32, rightSidebarFraction: 0)
    let dualSmall = makeMultiPaneImage(scrollOffset: 48, leftSidebarFraction: 0.32, rightSidebarFraction: 0)
    let d0Data = pixels(dual0), d1Data = pixels(dual1), dSmallData = pixels(dualSmall)
    let pDualFwd = displacementPairDetailed(d0Data, d1Data, height: 600, wantReverse: true)
    assert(pDualFwd.forward == 260 && pDualFwd.reverse == nil,
           "Dual-pane forward 260px must match cleanly, got \(pDualFwd)")
    let pDualSmall = displacementPairDetailed(d0Data, dSmallData, height: 600, wantReverse: true)
    assert(pDualSmall.forward == 48 && pDualSmall.reverse == nil,
           "Dual-pane small 48px forward must match cleanly, got \(pDualSmall)")
    let pDualRev = displacementPairDetailed(d1Data, d0Data, height: 600, wantReverse: true)
    assert(pDualRev.forward == nil && pDualRev.reverse == 260,
           "Dual-pane reverse 260px must match cleanly, got \(pDualRev)")
    let dualCols = pDualFwd.activeColumns ?? defaultSampleColumns
    assert(detectTopOverlay(d0Data, d1Data, height: 600, shift: 260, cols: dualCols) == 0,
           "Static left sidebar must not inflate top overlay")
    assert(detectBottomOverlay(d0Data, d1Data, height: 600, shift: 260, cols: dualCols) == 0,
           "Static left sidebar must not inflate bottom overlay")

    // 2) 三栏全屏 IDE：左 24% 目录 + 中 44% 滚动正文 + 右 32% 辅助栏（56% 面积静止！）连续拼接 + 触底
    var triSession = StitchSession()
    let triOffsets = [0, 220, 440, 660, 800, 800]
    for (idx, off) in triOffsets.enumerated() {
        let img = makeMultiPaneImage(scrollOffset: off, leftSidebarFraction: 0.24, rightSidebarFraction: 0.32)
        let data = pixels(img)
        if idx == 0 {
            triSession.start(with: img, data: data)
            continue
        }
        let analysis = StitchSession.analyze(
            reference: triSession.previousData!, data: data, height: 600, wantReverse: true,
            topInset: triSession.topInset, bottomInset: triSession.bottomInset,
            anchorSnapshot: triSession.anchors.snapshot(), currentOffset: triSession.currentOffset,
            allowAnchorRecovery: false
        )
        let out = triSession.apply(analysis, image: img, data: data, allowRollback: true)
        let expectedShift = off - triOffsets[idx - 1]
        if expectedShift > 0 {
            guard case .appended(let d, let topOv, let botOv) = out else {
                fatalError("Tri-pane step \(idx) expected append(\(expectedShift)), got \(out)")
            }
            assert(d == expectedShift, "Tri-pane step \(idx) expected shift \(expectedShift), got \(d)")
            assert(topOv == 0 && botOv == 0, "Tri-pane static sidebars must not trigger false top/bottom overlays (\(topOv), \(botOv))")
        } else {
            assert(out == .refreshedTail, "Tri-pane stationary bottom must resolve as refreshedTail, got \(out)")
        }
    }
    assert(triSession.totalHeight == 600 + 800, "Tri-pane stitched height must equal 1400, got \(triSession.totalHeight)")

    // 3) 三栏全屏 + 中间滚动栏内部真实顶/底固定栏：仍准确匹配位移并仅检出中间栏内真实固定栏
    let triChrome0 = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.24, rightSidebarFraction: 0.26, paneTopBar: 44, paneBottomBar: 72)
    let triChrome1 = makeMultiPaneImage(scrollOffset: 200, leftSidebarFraction: 0.24, rightSidebarFraction: 0.26, paneTopBar: 44, paneBottomBar: 72)
    let tc0 = pixels(triChrome0), tc1 = pixels(triChrome1)
    let tcAnalysis = StitchSession.analyze(
        reference: tc0, data: tc1, height: 600, wantReverse: true,
        topInset: 0, bottomInset: 0, anchorSnapshot: [], currentOffset: 0, allowAnchorRecovery: false
    )
    assert(tcAnalysis.peeledShift == 200, "Tri-pane with inner top/bottom chrome must match shift=200, got \(tcAnalysis)")
    assert(tcAnalysis.detectedTopOverlay >= 32 && tcAnalysis.detectedTopOverlay <= 65,
           "Inner top bar (~44px) must be detected accurately without sidebar inflation (240px), got \(tcAnalysis.detectedTopOverlay)")
    assert(tcAnalysis.detectedBottomOverlay >= 60 && tcAnalysis.detectedBottomOverlay <= 96,
           "Inner bottom bar (~72px) must be detected accurately without sidebar inflation (440px), got \(tcAnalysis.detectedBottomOverlay)")

    // 4) 左滚动正文 + 右 36% 静态侧栏（GitHub/文档目录布局）
    let rightBar0 = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0, rightSidebarFraction: 0.36)
    let rightBar1 = makeMultiPaneImage(scrollOffset: 240, leftSidebarFraction: 0, rightSidebarFraction: 0.36)
    let pRightBar = displacementPairDetailed(pixels(rightBar0), pixels(rightBar1), height: 600, wantReverse: true)
    assert(pRightBar.forward == 240 && pRightBar.reverse == nil,
           "Right-sidebar layout forward 240px must match cleanly, got \(pRightBar)")

    // 5) 极端三栏：左 34% + 中 32% 滚动 + 右 34%（整整 68% 面积静止）+ 中途回退与锚点恢复
    var extremeSession = StitchSession()
    let exOffsets = [0, 210, 420, 630, 840]
    for (idx, off) in exOffsets.enumerated() {
        let img = makeMultiPaneImage(scrollOffset: off, leftSidebarFraction: 0.34, rightSidebarFraction: 0.34)
        let data = pixels(img)
        if idx == 0 {
            extremeSession.start(with: img, data: data)
            continue
        }
        let a = StitchSession.analyze(
            reference: extremeSession.previousData!, data: data, height: 600, wantReverse: true,
            topInset: extremeSession.topInset, bottomInset: extremeSession.bottomInset,
            anchorSnapshot: extremeSession.anchors.snapshot(), currentOffset: extremeSession.currentOffset,
            allowAnchorRecovery: false
        )
        let out = extremeSession.apply(a, image: img, data: data, allowRollback: true)
        guard case .appended(let d, _, _) = out, d == 210 else {
            fatalError("Extreme 68%-static tri-pane step \(idx) expected append(210), got \(out)")
        }
    }
    // 跨屏锚点恢复（上一帧破坏，回退到 offset=300，距离当前 840 为 540px）
    let exBackImg = makeMultiPaneImage(scrollOffset: 300, leftSidebarFraction: 0.34, rightSidebarFraction: 0.34)
    let exBackData = pixels(exBackImg)
    let brokenRef = [UInt8](repeating: 120, count: 600 * sampleWidth * 4)
    let exRecover = StitchSession.analyze(
        reference: brokenRef, data: exBackData, height: 600, wantReverse: true,
        topInset: extremeSession.topInset, bottomInset: extremeSession.bottomInset,
        anchorSnapshot: extremeSession.anchors.snapshot(), currentOffset: extremeSession.currentOffset,
        allowAnchorRecovery: true
    )
    assert(exRecover.recoveredViaAnchor && exRecover.rollbackDistance == 540,
           "Multi-pane anchor recovery must resolve rollback=540 across static sidebars, got \(exRecover)")

    // 6) 安全防线：左静态侧栏 + 右栏换成完全无关内容，绝不可误匹配
    let unrelatedRight = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.35, rightSidebarFraction: 0, bodySeed: 999)
    let baseRight = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.35, rightSidebarFraction: 0, bodySeed: 1)
    let badDual = displacementPairDetailed(pixels(baseRight), pixels(unrelatedRight), height: 600, wantReverse: true)
    assert(badDual.forward == nil && badDual.reverse == nil,
           "Unrelated pane content next to static sidebar must remain noMatch, got \(badDual)")

    // 7) 安全防线：仅 14% 极窄区域滚动（< 18 列门槛），不误判为整页有效滚动
    let narrow0 = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.43, rightSidebarFraction: 0.43)
    let narrow1 = makeMultiPaneImage(scrollOffset: 160, leftSidebarFraction: 0.43, rightSidebarFraction: 0.43)
    let badNarrow = displacementPairDetailed(pixels(narrow0), pixels(narrow1), height: 600, wantReverse: true)
    assert(badNarrow.forward == nil && badNarrow.reverse == nil,
           "Too-narrow 14% moving strip must not trigger multi-pane fallback, got \(badNarrow)")

    // 8) 端到端自动主循环熔断模拟：页面每次下滚都无法匹配，连退 3 次回到原点命中 refreshedTail，
    // 验证在 <= 2 轮内自动转手动，彻底杜绝无限卡死。
    var loopSession = StitchSession()
    let startImg = makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.35, rightSidebarFraction: 0, bodySeed: 1)
    let startData = pixels(startImg)
    loopSession.start(with: startImg, data: startData)
    var loopPacer = AutoScrollPacer(scrollFraction: 0.50)
    loopPacer.recordHeightProgress(loopSession.totalHeight)
    var loopAutomatic = true
    var loopFailures = 0
    var scrollPos = 0.0
    var iterations = 0
    var downDispatches = 0
    while loopAutomatic && iterations < 40 {
        iterations += 1
        // 首步或非恢复完成态后发下滚
        if downDispatches == 0 {
            let step = loopPacer.nextStepFraction()
            loopPacer.lastSentFraction = step
            scrollPos += step
            downDispatches += 1
        }
        let wasRecovering = loopPacer.recovery.attempts > 0
        // 模拟不可追踪页：只要离开原点（scrollPos > 0.01）就呈现无关画面触发 noMatch，退回原点（<= 0.01）呈现首帧触发 refreshedTail
        let curImg = scrollPos <= 0.01
            ? startImg
            : makeMultiPaneImage(scrollOffset: 0, leftSidebarFraction: 0.35, rightSidebarFraction: 0, bodySeed: 500 + iterations)
        let curData = pixels(curImg)
        let analysis = StitchSession.analyze(
            reference: loopSession.previousData!, data: curData, height: 600, wantReverse: true,
            topInset: loopSession.topInset, bottomInset: loopSession.bottomInset,
            anchorSnapshot: loopSession.anchors.snapshot(), currentOffset: loopSession.currentOffset,
            allowAnchorRecovery: wasRecovering
        )
        let out = loopSession.apply(analysis, image: curImg, data: curData, allowRollback: true)
        switch out {
        case .noMatch, .periodicConflict:
            loopFailures += 1
            if loopFailures >= 2 {
                if let back = loopPacer.nextBacktrackStep() {
                    loopPacer.slowDownForRecovery(capMaxTier: loopPacer.recovery.attempts == 1)
                    scrollPos = max(0, scrollPos - back)
                    loopFailures = 0
                } else {
                    loopAutomatic = false
                }
            }
        case .refreshedTail:
            if wasRecovering {
                if loopPacer.recordRecoveryStall(currentHeight: loopSession.totalHeight) {
                    loopAutomatic = false
                    break
                }
            }
            loopFailures = 0
            let step = loopPacer.nextStepFraction()
            loopPacer.lastSentFraction = step
            scrollPos += step
            downDispatches += 1
        default:
            fatalError("Unexpected outcome \(out) in unmatchable loop simulation")
        }
    }
    assert(!loopAutomatic, "Unmatchable page must abort auto scroll instead of looping forever")
    assert(downDispatches == 2 && loopPacer.stalledRecoveryCycles == 2,
           "Expected exactly 2 stalled cycles before circuit break, got dispatches=\(downDispatches) stalled=\(loopPacer.stalledRecoveryCycles)")

    print("PASS: multi-pane static sidebar isolation (dual/tri/right/68%-static/anchor) & end-to-end stall circuit break verified")
}
