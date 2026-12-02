import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import CoreImage

struct DemoTimeline: Codable {
    var quickStartClicked: Double = 0
    var quickStartSettled: Double = 0
    var installerClicked: Double = 0
    var installerSettled: Double = 0
    var installerClosed: Double = 0
    var mainAppeared: Double = 0
    var mainSettled: Double = 0
}

struct Segment {
    let start: Double
    let end: Double
    let speed: Double // 0 means skip
}

func mapTime(_ src: Double, segments: [Segment]) -> Double? {
    var out = 0.0
    for seg in segments {
        if src < seg.start { break }
        if src >= seg.start && src < seg.end && seg.speed == 0.0 {
            return nil
        }
        let clamped = min(src, seg.end)
        if seg.speed > 0 {
            out += (clamped - seg.start) / seg.speed
        }
        if src <= seg.end { break }
    }
    return out
}

func detectEdges(_ pb: CVPixelBuffer) -> CGRect {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return .zero }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)

    func luma(_ x: Int, _ y: Int) -> Int {
        let p = ptr + y * bpr + x * 4
        return (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
    }

    var left = 0, right = w - 1, top = 0, bottom = h - 1
    for x in 1..<200 {
        let prev = luma(x - 1, h / 2), cur = luma(x, h / 2), next = luma(x + 1, h / 2)
        if cur < 235 && (next > cur + 5 || cur < prev - 8) { left = x; break }
    }
    for x in stride(from: w - 2, through: w - 200, by: -1) {
        let prev = luma(x + 1, h / 2), cur = luma(x, h / 2), next = luma(x - 1, h / 2)
        if cur < 235 && (next > cur + 5 || cur < prev - 8) { right = x; break }
    }
    for y in 1..<200 {
        let prev = luma(w / 2, y - 1), cur = luma(w / 2, y), next = luma(w / 2, y + 1)
        if cur < 235 && (next > cur + 5 || cur < prev - 8) { top = y; break }
    }
    for y in stride(from: h - 2, through: h - 200, by: -1) {
        let prev = luma(w / 2, y + 1), cur = luma(w / 2, y), next = luma(w / 2, y - 1)
        if cur < 235 && (next > cur + 5 || cur < prev - 8) { bottom = y; break }
    }
    return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
}

func detectTop(_ pb: CVPixelBuffer) -> Int {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
    let w = CVPixelBufferGetWidth(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    func luma(_ x: Int, _ y: Int) -> Int {
        let p = ptr + y * bpr + x * 4
        return (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
    }
    for y in 1..<200 {
        let prev = luma(w / 2, y - 1), cur = luma(w / 2, y), next = luma(w / 2, y + 1)
        if cur < 235 && (next > cur + 5 || cur < prev - 8) { return y }
    }
    return 200
}

func isDIInstallerBlue(_ cg: CGImage) -> Bool {
    let rep = NSBitmapImageRep(cgImage: cg)
    let w = cg.width, h = cg.height
    let probes = [(0.5, 0.2), (0.5, 0.8), (0.3, 0.2), (0.7, 0.8)]
    var hits = 0
    for (fx, fy) in probes {
        guard let c = rep.colorAt(x: Int(Double(w) * fx), y: Int(Double(h) * fy))?.usingColorSpace(.sRGB) else {
            continue
        }
        let r = c.redComponent * 255.0
        let g = c.greenComponent * 255.0
        let b = c.blueComponent * 255.0
        if b > 140 && r < 40 && (b - g) > 100 {
            hits += 1
        }
    }
    return hits >= 2
}

func findPostInstallBootStart(asset: AVURLAsset, from startSec: Double, to endSec: Double) async -> Double {
    guard endSec > startSec + 3.0 else { return endSec }
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)

    let floorSec = max(startSec, endSec - 45.0)
    var sec = endSec - 0.25
    while sec >= floorSec {
        if let (cg, actual) = try? await gen.image(at: CMTime(seconds: sec, preferredTimescale: 600)),
           isDIInstallerBlue(cg) {
            let bootStart = min(endSec, CMTimeGetSeconds(actual) + 0.15)
            print(String(format: "  SSHBoot:     %.2fs (1x normal speed for %.1fs post-install boot + SSH verify)", bootStart, endSec - bootStart))
            return bootStart
        }
        sec -= 0.25
    }
    return endSec
}

func findExactInstallerClose(asset: AVURLAsset, around approxClose: Double, floorSec: Double) async -> Double {
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.03, preferredTimescale: 600)

    let start = max(floorSec, approxClose - 1.2)
    var lastDark = start
    var sec = start
    while sec <= approxClose + 0.1 {
        if let (cg, actual) = try? await gen.image(at: CMTime(seconds: sec, preferredTimescale: 600)) {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let c = rep.colorAt(x: cg.width / 2, y: Int(Double(cg.height) * 0.72))?.usingColorSpace(.sRGB) {
                let luma = (c.redComponent + c.greenComponent + c.blueComponent) / 3.0 * 255.0
                if luma < 200 {
                    lastDark = CMTimeGetSeconds(actual)
                } else if lastDark > start {
                    break
                }
            }
        }
        sec += 1.0 / 30.0
    }
    return lastDark
}

func sampleRect(asset: AVURLAsset, at sec: Double) async -> CGRect {
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
    guard let (cg, _) = try? await gen.image(at: CMTime(seconds: sec, preferredTimescale: 600)) else { return .zero }
    let w = cg.width, h = cg.height
    guard let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return .zero }
    let bpp = cg.bitsPerPixel / 8, bpr = cg.bytesPerRow
    func luma(_ x: Int, _ y: Int) -> Int {
        let p = ptr + y * bpr + x * bpp
        return (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
    }
    var left = 0, right = w - 1, top = 0, bottom = h - 1
    for x in 1..<200 { if luma(x, h/2) < 235 && (luma(x+1, h/2) > luma(x, h/2) + 5 || luma(x, h/2) < luma(x-1, h/2) - 8) { left = x; break } }
    for x in stride(from: w-2, through: w-200, by: -1) { if luma(x, h/2) < 235 && (luma(x-1, h/2) > luma(x, h/2) + 5 || luma(x, h/2) < luma(x+1, h/2) - 8) { right = x; break } }
    for y in 1..<200 { if luma(w/2, y) < 235 && (luma(w/2, y+1) > luma(w/2, y) + 5 || luma(w/2, y) < luma(w/2, y-1) - 8) { top = y; break } }
    for y in stride(from: h-2, through: h-200, by: -1) { if luma(w/2, y) < 235 && (luma(w/2, y-1) > luma(w/2, y) + 5 || luma(w/2, y) < luma(w/2, y+1) - 8) { bottom = y; break } }
    return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
}

func cropAndFill(
    _ srcPB: CVPixelBuffer,
    cropTopDown: CGRect,
    into pool: CVPixelBufferPool,
    ciContext: CIContext,
    outW: Int,
    outH: Int
) -> CVPixelBuffer? {
    var outPB: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB) == kCVReturnSuccess, let dst = outPB else {
        return nil
    }
    let srcH = CGFloat(CVPixelBufferGetHeight(srcPB))
    let ciCrop = CGRect(
        x: cropTopDown.minX,
        y: srcH - cropTopDown.maxY,
        width: cropTopDown.width,
        height: cropTopDown.height
    )
    let outRect = CGRect(x: 0, y: 0, width: CGFloat(outW), height: CGFloat(outH))
    let bg = CIImage(color: CIColor.white).cropped(to: outRect)

    let cropped = CIImage(cvPixelBuffer: srcPB)
        .cropped(to: ciCrop)
        .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))

    let sx = CGFloat(outW) / ciCrop.width
    let sy = CGFloat(outH) / ciCrop.height
    let scaled = cropped.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    let composed = scaled.composited(over: bg).cropped(to: outRect)

    ciContext.render(composed, to: dst, bounds: outRect, colorSpace: CGColorSpaceCreateDeviceRGB())
    return dst
}

@main
struct PolishVideo {
    static func main() async throws {
        guard CommandLine.arguments.count >= 4 else {
            print("Usage: polish_video <raw-input.mp4> <timeline.json> <output.mp4>")
            exit(1)
        }
        let inURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let timelineURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let outURL = URL(fileURLWithPath: CommandLine.arguments[3])
        try? FileManager.default.removeItem(at: outURL)

        let tl = try JSONDecoder().decode(DemoTimeline.self, from: Data(contentsOf: timelineURL))
        let asset = AVURLAsset(url: inURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            print("No video track")
            exit(1)
        }
        let srcSize = try await track.load(.naturalSize)
        let dur = CMTimeGetSeconds(try await asset.load(.duration))

        // Auto-measure exact settled window bounds from the recorded video
        let rectQuickStart  = await sampleRect(asset: asset, at: tl.quickStartSettled + 1.0)
        let rectInstaller   = await sampleRect(asset: asset, at: tl.installerSettled + 2.0)
        let rectMainPopup   = await sampleRect(asset: asset, at: tl.mainSettled + 1.0)
        let rectMainFirstVM = await sampleRect(asset: asset, at: min(dur - 2.0, tl.mainSettled + 10.0))

        // Match main window's natural dimensions (even integers for H.264)
        var outW = Int(rectMainPopup.width);  if outW % 2 != 0 { outW -= 1 }
        var outH = Int(rectMainPopup.height); if outH % 2 != 0 { outH -= 1 }
        if outW < 1000 || outH < 600 { outW = 2160; outH = 1330 }

        let rectWelcome = CGRect(
            x: (srcSize.width - CGFloat(outW)) / 2,
            y: (srcSize.height - CGFloat(outH)) / 2,
            width: CGFloat(outW),
            height: CGFloat(outH)
        )

        print("Measured rects:")
        print("  QuickStart:  \(rectQuickStart)")
        print("  Installer:   \(rectInstaller)")
        print("  MainPopup:   \(rectMainPopup)")
        print("  MainFirstVM: \(rectMainFirstVM)")
        print("  Output:      \(outW)x\(outH)")

        let qsCutStart = max(0, tl.quickStartClicked - 0.05)
        let qsCutEnd   = max(qsCutStart, tl.quickStartSettled)
        let instCutStart = max(qsCutEnd, tl.installerClicked - 0.05)
        let instCutEnd   = max(instCutStart, tl.installerSettled)
        let instFastStart = instCutEnd + 1.5
        let rawInstEnd = tl.installerClosed > instFastStart ? tl.installerClosed : (tl.mainAppeared - 0.8)
        let instEnd = await findExactInstallerClose(asset: asset, around: rawInstEnd, floorSec: instFastStart)
        let sshBootStart = await findPostInstallBootStart(asset: asset, from: instFastStart, to: instEnd)
        let mainCutEnd   = max(instEnd, tl.mainSettled)

        let segments: [Segment] = [
            Segment(start: 0.0,           end: qsCutStart,    speed: 1.0),  // Welcome + click Quick start
            Segment(start: qsCutStart,    end: qsCutEnd,      speed: 0.0),  // Skip Quick start spawn/center
            Segment(start: qsCutEnd,      end: instCutStart,  speed: 1.0),  // Quick start + click Installer preview
            Segment(start: instCutStart,  end: instCutEnd,    speed: 0.0),  // Skip Installer spawn/center
            Segment(start: instCutEnd,    end: instFastStart, speed: 1.0),  // Installer opens (real time)
            Segment(start: instFastStart, end: sshBootStart,  speed: 60.0), // 60x time-lapse of Debian installer
            Segment(start: sshBootStart,  end: instEnd,       speed: 1.0),  // 1x normal speed: boot for SSH verify
            Segment(start: instEnd,       end: mainCutEnd,    speed: 0.0),  // Skip post-SSH Quick start flash + main spawn
            Segment(start: mainCutEnd,    end: 99999.0,       speed: 1.0),  // 1x normal speed: Create popup + Play + login + desktop
        ]

        let reader = try AVAssetReader(asset: asset)
        let readerOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        readerOut.alwaysCopiesSampleData = false
        reader.add(readerOut)

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let writerIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 60,
            ]
        ])
        writerIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writerIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
        ])
        writer.add(writerIn)

        reader.startReading()
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let minFrameGap = 1.0 / 30.0
        var lastOutSec = -1.0
        var written = 0

        let mainTopThreshold = Int((rectMainPopup.minY + rectMainFirstVM.minY) / 2.0)

        while let sample = readerOut.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let srcSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard let outSec = mapTime(srcSec, segments: segments) else { continue }

            if lastOutSec >= 0 && (outSec - lastOutSec) < (minFrameGap * 0.85) {
                continue
            }

            while !writerIn.isReadyForMoreMediaData {
                usleep(2_000)
            }

            let cropRect: CGRect
            if srcSec < qsCutStart {
                cropRect = rectWelcome
            } else if srcSec < instCutStart {
                cropRect = rectQuickStart
            } else if srcSec <= instEnd {
                cropRect = rectInstaller
            } else {
                let top = detectTop(pb)
                if abs(rectMainPopup.minY - rectMainFirstVM.minY) > 10 {
                    cropRect = (top < mainTopThreshold) ? rectMainFirstVM : rectMainPopup
                } else {
                    cropRect = rectMainPopup
                }
            }

            guard let pool = adaptor.pixelBufferPool,
                  let rendered = cropAndFill(pb, cropTopDown: cropRect, into: pool, ciContext: ciContext, outW: outW, outH: outH) else {
                continue
            }

            let outPTS = CMTime(seconds: outSec, preferredTimescale: 600)
            if adaptor.append(rendered, withPresentationTime: outPTS) {
                lastOutSec = outSec
                written += 1
            }
        }

        writerIn.markAsFinished()
        await writer.finishWriting()
        print("Done! Written \(written) frames, final duration: \(String(format: "%.1fs", lastOutSec)), status: \(writer.status.rawValue)")
        if let err = writer.error {
            print("Writer error: \(err)")
            exit(1)
        }
    }
}
