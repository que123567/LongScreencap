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
