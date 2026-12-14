import AppKit
import CoreGraphics
import Foundation

/// Wraps a 1024x1024 squircle PNG exported by Apple Icon Composer (`ictool`)
/// into the standard macOS 824/1024 padded icon canvas with native drop shadow and zero borders.
private func wrapIconComposerSquircle(_ ictoolPNGURL: URL) throws -> CGImage {
    let data = try Data(contentsOf: ictoolPNGURL)
    guard let rep = NSBitmapImageRep(data: data),
          let srcCG = rep.cgImage,
          let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil, width: 1024, height: 1024,
              bitsPerComponent: 8, bytesPerRow: 1024 * 4,
              space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load Icon Composer PNG at \(ictoolPNGURL.path)"])
    }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let bodySize: CGFloat = 824.0
    let inset: CGFloat = (1024.0 - bodySize) * 0.5
    let destRect = CGRect(x: inset, y: inset, width: bodySize, height: bodySize)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12),
        blur: 24,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.20)
    )
    ctx.draw(srcCG, in: destRect)
    ctx.restoreGState()

    guard let outCG = ctx.makeImage() else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to wrap Icon Composer CGImage"])
    }
    return outCG
}

private func renderViaIconComposer(iconBundleURL: URL) throws -> CGImage {
    let ictoolBin = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
    guard FileManager.default.isExecutableFile(atPath: ictoolBin) else {
        throw NSError(domain: "IconGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "Icon Composer ictool not found at \(ictoolBin)"])
    }
    let tmpPNG = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("vmm_ictool_\(ProcessInfo.processInfo.processIdentifier).png")
    defer { try? FileManager.default.removeItem(at: tmpPNG) }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: ictoolBin)
    proc.arguments = [
        iconBundleURL.path,
        "--export-image",
        "--output-file", tmpPNG.path,
        "--platform", "macOS",
        "--rendition", "Default",
        "--width", "512",
        "--height", "512",
        "--scale", "2",
    ]
    proc.standardOutput = Pipe()
    let errPipe = Pipe()
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw NSError(domain: "IconGen", code: 4, userInfo: [NSLocalizedDescriptionKey: "ictool failed (\(proc.terminationStatus)): \(errText)"])
    }
    return try wrapIconComposerSquircle(tmpPNG)
}

private func scaleCGImage(_ master: CGImage, to pixelSize: Int) throws -> CGImage {
    if pixelSize == master.width && pixelSize == master.height {
        return master
    }
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil, width: pixelSize, height: pixelSize,
              bitsPerComponent: 8, bytesPerRow: pixelSize * 4,
              space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        throw NSError(domain: "IconGen", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to scale icon to \(pixelSize)"])
    }
    ctx.interpolationQuality = .high
    ctx.draw(master, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    guard let scaled = ctx.makeImage() else {
        throw NSError(domain: "IconGen", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed to extract scaled CGImage"])
    }
    return scaled
}

private func encodePNG(cgImage: CGImage, pointSize: Int) throws -> Data {
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pointSize, height: pointSize)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 7, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    return png
}

private func buildICNS(chunks: [(fourCC: String, png: Data)]) -> Data {
    let bodySize = chunks.reduce(0) { $0 + 8 + $1.png.count }
    let totalSize = UInt32(8 + bodySize)
    var out = Data(capacity: Int(totalSize))
    out.append(contentsOf: "icns".utf8)
    withUnsafeBytes(of: totalSize.bigEndian) { out.append(contentsOf: $0) }
    for chunk in chunks {
        precondition(chunk.fourCC.utf8.count == 4, "OSType must be 4 ASCII bytes")
        out.append(contentsOf: chunk.fourCC.utf8)
        let chunkLen = UInt32(8 + chunk.png.count)
        withUnsafeBytes(of: chunkLen.bigEndian) { out.append(contentsOf: $0) }
        out.append(chunk.png)
    }
    return out
}

@main
enum GenerateIconMain {
    static func main() throws {
        let args = CommandLine.arguments
        let outIcns = args.count > 1 ? args[1] : "Resources/AppIcon.icns"
        let preRenderedPNG = args.count > 2 ? args[2] : nil

        let outURL = URL(fileURLWithPath: outIcns)
        let iconBundleURL = outURL.deletingPathExtension().appendingPathExtension("icon")
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let master1024: CGImage
        if let preRenderedPNG {
            master1024 = try wrapIconComposerSquircle(URL(fileURLWithPath: preRenderedPNG))
        } else {
            master1024 = try renderViaIconComposer(iconBundleURL: iconBundleURL)
        }

        let specs: [(fourCC: String, px: Int, pt: Int)] = [
            ("icp4", 16, 16),
            ("ic11", 32, 16),
            ("icp5", 32, 32),
            ("ic12", 64, 32),
            ("ic07", 128, 128),
            ("ic13", 256, 128),
            ("ic08", 256, 256),
            ("ic14", 512, 256),
            ("ic09", 512, 512),
            ("ic10", 1024, 512),
        ]

        var cgCache: [Int: CGImage] = [1024: master1024]
        var pngCache: [String: Data] = [:]
        var chunks: [(fourCC: String, png: Data)] = []

        for spec in specs {
            let key = "\(spec.px)x\(spec.pt)"
            if let existing = pngCache[key] {
                chunks.append((spec.fourCC, existing))
                continue
            }
            let cg: CGImage
            if let cachedCG = cgCache[spec.px] {
                cg = cachedCG
            } else {
                cg = try scaleCGImage(master1024, to: spec.px)
                cgCache[spec.px] = cg
            }
            let png = try encodePNG(cgImage: cg, pointSize: spec.pt)
            pngCache[key] = png
            chunks.append((spec.fourCC, png))
        }

        let icnsData = buildICNS(chunks: chunks)
        try icnsData.write(to: outURL, options: .atomic)

        let pngURL = outURL.deletingPathExtension().appendingPathExtension("png")
        let readmePNG = try encodePNG(cgImage: master1024, pointSize: 1024)
        try readmePNG.write(to: pngURL, options: .atomic)

        guard let loaded = NSImage(contentsOf: outURL), loaded.representations.count >= 6 else {
            throw NSError(domain: "IconGen", code: 8, userInfo: [NSLocalizedDescriptionKey: "AppKit failed to validate generated .icns"])
        }
    }
}
