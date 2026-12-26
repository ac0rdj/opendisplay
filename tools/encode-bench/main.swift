// Quality and time of the video path while a drawing is panned, zoomed and
// turned, per bitrate and encoder setting. Real hardware encoder, no window.
//   xcrun swiftc -O -swift-version 5 tools/encode-bench/main.swift -o build/encode-bench && build/encode-bench
import AppKit
import CoreVideo
import VideoToolbox

let W = 2360, H = 1640, frames = 90

/// A page like a drawing app's: line art, flat colour, soft shading, grain, text.
func artwork() -> CGImage {
    let side = 3400
    let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.setFillColor(CGColor(gray: 0.97, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: side, height: side))
    var seed: UInt64 = 7
    func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 40) / Double(1 << 24) }
    for _ in 0..<60 {
        let p = CGPoint(x: rnd() * 3400, y: rnd() * 3400), colour = CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 1)
        let fade = CGGradient(colorsSpace: nil, colors: [colour, colour.copy(alpha: 0)!] as CFArray, locations: [0, 1])!
        c.drawRadialGradient(fade, startCenter: p, startRadius: 0, endCenter: p, endRadius: 100 + rnd() * 300, options: [])
    }
    c.setFillColor(CGColor(gray: 0.2, alpha: 0.12))
    for _ in 0..<400_000 { c.fill(CGRect(x: rnd() * 1700, y: rnd() * 3400, width: 2, height: 2)) }
    for i in 0..<700 {
        c.setStrokeColor(i % 5 == 0 ? CGColor(red: 0.8, green: 0.1, blue: 0.15, alpha: 1) : CGColor(gray: 0.08, alpha: 1))
        c.setLineWidth(1 + rnd() * 7); c.setLineCap(.round)
        let a = CGPoint(x: rnd() * 3400, y: rnd() * 3400)
        c.move(to: a)
        c.addCurve(to: CGPoint(x: a.x + rnd() * 500 - 250, y: a.y + rnd() * 500 - 250),
                   control1: CGPoint(x: a.x + rnd() * 300, y: a.y), control2: CGPoint(x: a.x, y: a.y + rnd() * 300))
        c.strokePath()
    }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    for i in 0..<60 { ("Layer \(i) brush size 24 opacity 80%" as NSString).draw(at: CGPoint(x: 1900, y: 40 + i * 55), withAttributes: [.font: NSFont.systemFont(ofSize: 24)]) }
    return c.makeImage()!
}

func buffer(_ format: OSType) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
    return b!
}

/// The frames, as ScreenCaptureKit would hand them over.
func makeFrames(_ art: CGImage) -> [CVPixelBuffer] {
    var transfer: VTPixelTransferSession?
    VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    return (0..<frames).map { i in
        let rgb = buffer(kCVPixelFormatType_32BGRA), yuv = buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(rgb, [])
        let c = CGContext(data: CVPixelBufferGetBaseAddress(rgb), width: W, height: H, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(rgb),
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let t = Double(i)
        c.translateBy(x: 1180, y: 820)
        if i >= 30 { let z = 1 + 0.012 * min(t - 30, 30); c.scaleBy(x: z, y: z) }
        if i >= 60 { c.rotate(by: (t - 60) * 0.012) }
        c.draw(art, in: CGRect(x: -1700 + min(t, 30) * 14, y: -1700 + min(t, 30) * 9, width: 3400, height: 3400))
        CVPixelBufferUnlockBaseAddress(rgb, [])
        VTPixelTransferSessionTransferImage(transfer!, from: rgb, to: yuv)
        return yuv
    }
}

func psnr(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let p = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self), q = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let ps = CVPixelBufferGetBytesPerRowOfPlane(a, 0), qs = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sum = 0
    for y in stride(from: 0, to: H, by: 2) { for x in 0..<W { let d = Int(p[y * ps + x]) - Int(q[y * qs + x]); sum += d * d } }
    return sum == 0 ? 99 : 10 * log10(255 * 255 / (Double(sum) / Double(W * H / 2)))
}

struct Setting { var name: String; var mbps: Int; var fast = true; var lowLatency = false
    /// Seconds of stillness the timestamps claim before the motion.
    var rest = 0.0 }

func bench(_ s: Setting, _ source: [CVPixelBuffer]) {
    var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    if s.lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    var made: VTCompressionSession?
    guard VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec as CFDictionary,
                                     imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr, let e = made else { return print(s.name, "no encoder") }
    for (k, v) in [(kVTCompressionPropertyKey_RealTime, true as CFTypeRef), (kVTCompressionPropertyKey_AllowFrameReordering, false as CFTypeRef),
                   (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel), (kVTCompressionPropertyKey_MaxKeyFrameInterval, 3600 as CFTypeRef),
                   (kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFTypeRef), (kVTCompressionPropertyKey_AverageBitRate, min(s.mbps, 72) * 1_000_000 as CFTypeRef),
                   (kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFTypeRef), (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, s.fast as CFTypeRef)] { VTSessionSetProperty(e, key: k, value: v) }
    let lock = NSLock()
    var ms: [Double] = [], out: [(Int, CMSampleBuffer)] = []
    let begin = CACurrentMediaTime()
    for i in 0..<frames {
        let due = begin + Double(i) / 60; let wait = due - CACurrentMediaTime(); if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        let t = CACurrentMediaTime()
        VTCompressionSessionEncodeFrame(e, imageBuffer: source[i], presentationTimeStamp: CMTime(seconds: Double(i) / 60 + (i > 3 ? s.rest : 0), preferredTimescale: 600), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, b in
            lock.withLock { ms.append((CACurrentMediaTime() - t) * 1000); if let b { out.append((i, b)) } }
        }
    }
    VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(e)
    guard let format = out.first.flatMap({ CMSampleBufferGetFormatDescription($0.1) }) else { return print(s.name, "no output") }
    var d: VTDecompressionSession?
    VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary, outputCallback: nil, decompressionSessionOut: &d)
    var q = [[Double]](repeating: [], count: 3), kb = [Double]()
    for (i, b) in out {
        VTDecompressionSessionDecodeFrame(d!, sampleBuffer: b, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            if let image, i > 3 { q[i / 30].append(psnr(source[i], image)) }
        }
        if i > 0 { kb.append(Double(CMSampleBufferGetTotalSampleSize(b)) / 1024) }
    }
    ms.sort(); kb.sort()
    func low(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.1f/%.1f", v.sorted()[v.count / 2], v.min()!) }
    let rate = kb.reduce(0, +) * 8 / 1024 / (Double(frames) / 60)
    print(String(format: "%4.0f Mbps real ", rate), s.name.padding(toLength: 26, withPad: " ", startingAt: 0), String(format: "encode ms p50 %5.1f p95 %5.1f  frame KB p50 %4.0f max %4.0f", ms[ms.count / 2], ms[ms.count * 95 / 100], kb[kb.count / 2], kb.last!),
          " PSNR dB median/worst: pan", low(q[0]), " zoom", low(q[1]), " turn", low(q[2]))
}

let source = makeFrames(artwork())
/// The self-test's page: thin grey text everywhere, the hardest case.
func textPage() -> CGImage {
    let side = 3400
    let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.setFillColor(CGColor(gray: 0.96, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    for y in stride(from: 0, to: side, by: 40) { for x in stride(from: 0, to: side, by: 600) {
        ("The quick brown fox jumps over the lazy dog 0123456789" as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.gray])
    } }
    return c.makeImage()!
}
let text = makeFrames(textPage())
let rests = CommandLine.arguments.dropFirst().compactMap(Double.init)
for (name, frames) in [("art ", source), ("text ", text)] {
    bench(Setting(name: name + "18 (Wi-Fi)", mbps: 18), frames)
    for rest in [0] + rests { bench(Setting(name: name + "72 after \(rest) s rest", mbps: 72, rest: rest), frames) }
}
