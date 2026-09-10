import Cocoa

// Deterministic textured image, generated outside the timed section. This is a
// CPU microbenchmark, not a measurement of ScreenCaptureKit or a real app.
func frame(width: Int, height: Int, offset: Int) -> CGImage {
    var bytes = [UInt8](repeating:255,count:width*height*4)
    for y in 0..<height { for x in 0..<width {
        var hash = UInt64(y+offset+1) &* 6364136223846793005 &+ UInt64(x+1) &* 1442695040888963407
        hash ^= hash >> 23
        for c in 0..<3 { bytes[(y*width+x)*4+c] = UInt8((hash >> (c*8)) & 255) }
    } }
    return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,
                   space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}
func measure(_ operation: () -> Void) -> (Double,Double) {
    for _ in 0..<3 { operation() }
    var times: [Double] = []
    for _ in 0..<25 {
        let start = DispatchTime.now().uptimeNanoseconds
        operation()
        times.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000)
    }
    times.sort()
    return (times[times.count/2],times[Int(Double(times.count-1)*0.95)])
}
print("Physical processors: \(ProcessInfo.processInfo.processorCount)")
print("width,height,shift,match_median_ms,match_p95_ms,sample_match_append_median_ms,sample_match_append_p95_ms")
for (width,height) in [(1000,600),(1600,1200),(2400,1800)] {
    let first = frame(width:width,height:height,offset:0)
    let old = pixels(first)
    for shift in [20,height/2,height*9/10] {
        let next = frame(width:width,height:height,offset:shift)
        let data = pixels(next)
        let match = measure {
            precondition(displacement(old,data,height:height) == shift)
        }
        let pipeline = measure {
            let sampled = pixels(next)
            guard let delta = displacement(old,sampled,height:height), delta == shift else { fatalError("Wrong displacement") }
            var parts = [first]
            precondition(appendFrame(next,shift:delta,parts:&parts))
        }
        print(String(format:"%d,%d,%d,%.3f,%.3f,%.3f,%.3f",width,height,shift,match.0,match.1,pipeline.0,pipeline.1))
    }
}
