import Cocoa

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
