import AppKit
import CoreGraphics
import Foundation
import SwiftUI

private func cubicPoint(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
    let u = 1 - t
    return CGPoint(
        x: u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
        y: u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y
    )
}

private func cubicTangent(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
    let u = 1 - t
    return CGPoint(
        x: 3 * u * u * (p1.x - p0.x) + 6 * u * t * (p2.x - p1.x) + 3 * t * t * (p3.x - p2.x),
        y: 3 * u * u * (p1.y - p0.y) + 6 * u * t * (p2.y - p1.y) + 3 * t * t * (p3.y - p2.y)
    )
}

/// Builds a smooth tapered dry-brush streak or bristle split following a cubic Bezier spine.
private func taperedStreak(
    p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint,
    tStart: CGFloat = 0.0,
    tEnd: CGFloat = 1.0,
    steps: Int = 64,
    lateral: (CGFloat) -> CGFloat = { _ in 0 },
    halfWidth: (CGFloat) -> CGFloat
) -> CGPath {
    var leftPts: [CGPoint] = []
    var rightPts: [CGPoint] = []
    leftPts.reserveCapacity(steps + 1)
    rightPts.reserveCapacity(steps + 1)

    for i in 0...steps {
        let u = CGFloat(i) / CGFloat(steps)
        let t = tStart + u * (tEnd - tStart)
        let c = cubicPoint(p0, p1, p2, p3, t)
        let tg = cubicTangent(p0, p1, p2, p3, t)
        let tl = max(1e-6, hypot(tg.x, tg.y))
        let nx = -tg.y / tl
        let ny = tg.x / tl
        let off = lateral(u)
        let hw = max(0, halfWidth(u))
        let cx = c.x + nx * off
        let cy = c.y + ny * off
        leftPts.append(CGPoint(x: cx + nx * hw, y: cy + ny * hw))
        rightPts.append(CGPoint(x: cx - nx * hw, y: cy - ny * hw))
    }

    let path = CGMutablePath()
    guard let firstL = leftPts.first else { return path }
    path.move(to: firstL)
    for pt in leftPts.dropFirst() { path.addLine(to: pt) }
    for pt in rightPts.reversed() { path.addLine(to: pt) }
    path.closeSubpath()
    return path
}

/// Hand-painted brush 'V' inspired by the Debian Open Use Logo's crimson brush stroke.
struct DebianPaintV: View {
    let size: CGFloat

    private var isTiny: Bool { size <= 36 }

    var body: some View {
        Canvas { ctx, sz in
            let w = min(sz.width, sz.height)
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: (x + 0.008) * w, y: (y - 0.012) * w)
            }

            let body = CGMutablePath()

            // 1. Angled calligraphic brush touch at top-left
            body.move(to: p(0.168, 0.268))
            body.addCurve(
                to: p(0.244, 0.188),
                control1: p(0.158, 0.228),
                control2: p(0.198, 0.194)
            )
            body.addCurve(
                to: p(0.312, 0.232),
                control1: p(0.276, 0.184),
                control2: p(0.296, 0.200)
            )

            // 2. Loaded solid downstroke sweeping into the inner V valley
            body.addCurve(
                to: p(0.474, 0.620),
                control1: p(0.356, 0.318),
                control2: p(0.430, 0.502)
            )

            // 3. Crisp painted inner valley pivot
            body.addQuadCurve(
                to: p(0.492, 0.618),
                control: p(0.483, 0.642)
            )

            // 4. Sweeping Debian-swirl-style curved right upstroke
            if isTiny {
                body.addCurve(
                    to: p(0.812, 0.178),
                    control1: p(0.586, 0.472),
                    control2: p(0.728, 0.286)
                )
                body.addQuadCurve(
                    to: p(0.836, 0.202),
                    control: p(0.832, 0.175)
                )
                body.addCurve(
                    to: p(0.478, 0.832),
                    control1: p(0.764, 0.392),
                    control2: p(0.592, 0.832)
                )
            } else {
                // Inner-right edge rising to the leading bristle tongue
                body.addCurve(
                    to: p(0.794, 0.178),
                    control1: p(0.582, 0.476),
                    control2: p(0.720, 0.282)
                )
                // Deep natural dry-brush cleft between leading and center bristle tongues
                body.addCurve(
                    to: p(0.752, 0.282),
                    control1: p(0.798, 0.174),
                    control2: p(0.778, 0.228)
                )
                // Center primary paint flick
                body.addCurve(
                    to: p(0.832, 0.160),
                    control1: p(0.782, 0.228),
                    control2: p(0.816, 0.172)
                )
                // Second dry-brush cleft separating outer bristle tongue
                body.addCurve(
                    to: p(0.778, 0.296),
                    control1: p(0.836, 0.168),
                    control2: p(0.808, 0.238)
                )
                // Outer trailing bristle flick
                body.addCurve(
                    to: p(0.840, 0.198),
                    control1: p(0.804, 0.248),
                    control2: p(0.832, 0.204)
                )

                // 5. Continuous curved outer-right edge into horizontal-tangent bottom turn
                body.addCurve(
                    to: p(0.476, 0.830),
                    control1: p(0.782, 0.398),
                    control2: p(0.590, 0.830)
                )
            }

            // 6. Smooth outer-left edge returning from bottom turn to angled brush heel
            body.addCurve(
                to: p(0.168, 0.268),
                control1: p(0.378, 0.830),
                control2: p(0.218, 0.440)
            )
            body.closeSubpath()

            // Spine along outer-right sweep for Debian-style dry-brush rim texture
            let rightSpine0 = p(0.494, 0.752)
            let rightSpine1 = p(0.626, 0.624)
            let rightSpine2 = p(0.744, 0.398)
            let rightSpine3 = p(0.826, 0.188)

            if !isTiny {
                // Outer trailing bristle wisp hugging the right curve (echoing Debian's outer swirl wisp)
                body.addPath(taperedStreak(
                    p0: rightSpine0, p1: rightSpine1, p2: rightSpine2, p3: rightSpine3,
                    tStart: 0.26, tEnd: 0.86,
                    lateral: { u in -w * (0.032 - 0.011 * u) }
                ) { u in
                    w * 0.0078 * sin(pow(u, 0.65) * .pi)
                })
            }

            var finalShape = Path(body)

            if !isTiny {
                // Subtle dry-brush bristle splits near the upper-right brush lift-off
                var splits = Path()

                // Extending seamlessly out through the bristle cleft
                splits.addPath(Path(taperedStreak(
                    p0: rightSpine0, p1: rightSpine1, p2: rightSpine2, p3: rightSpine3,
                    tStart: 0.48, tEnd: 0.93,
                    lateral: { u in -w * (0.005 * (1.0 - u)) }
                ) { u in
                    w * 0.0036 * sin(pow(u, 0.65) * .pi)
                }))

                // Delicate lower-outer dry-brush streak along the trailing belly
                splits.addPath(Path(taperedStreak(
                    p0: rightSpine0, p1: rightSpine1, p2: rightSpine2, p3: rightSpine3,
                    tStart: 0.34, tEnd: 0.70,
                    lateral: { _ in -w * 0.018 }
                ) { u in
                    w * 0.0034 * sin(u * .pi)
                }))

                finalShape = finalShape.subtracting(splits)
            }

            // Debian Crimson Paint Gradient (#E00D57 -> #A60030)
            let paintGradient = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [
                    .init(color: Color(red: 0.88, green: 0.05, blue: 0.34), location: 0.0),
                    .init(color: Color(red: 0.79, green: 0.02, blue: 0.26), location: 0.50),
                    .init(color: Color(red: 0.65, green: 0.00, blue: 0.19), location: 1.0),
                ]),
                startPoint: CGPoint(x: w * 0.20, y: w * 0.16),
                endPoint: CGPoint(x: w * 0.76, y: w * 0.84)
            )
            ctx.fill(finalShape, with: paintGradient)
        }
        .frame(width: size, height: size)
    }
}

struct AppIconCanvas: View {
    let pixelSize: CGFloat
    var includeOuterPadding: Bool = true

    private var s: CGFloat {
        includeOuterPadding ? pixelSize : pixelSize * (1024.0 / 824.0)
    }

    private var isTiny: Bool { pixelSize <= 32 }

    var body: some View {
        let bodySize = s * (824.0 / 1024.0)
        let bodyCorner = s * (185.4 / 1024.0)
        let glyphSize = bodySize * (isTiny ? 0.82 : 0.78)

        ZStack {
            ZStack {
                // 1. Clean Apple Porcelain-White squircle canvas
                RoundedRectangle(cornerRadius: bodyCorner, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white,
                                Color(red: 0.99, green: 0.99, blue: 0.995),
                                Color(red: 0.945, green: 0.948, blue: 0.962),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                // 2. Simple Debian-inspired brush-painted 'V' directly on porcelain canvas
                DebianPaintV(size: glyphSize)

                // 3. Subtle crisp squircle border so white stays defined on light backgrounds
                RoundedRectangle(cornerRadius: bodyCorner, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.95),
                                Color(red: 0.74, green: 0.76, blue: 0.81).opacity(0.46),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: max(1.0, s * 0.0035)
                    )
            }
            .frame(width: bodySize, height: bodySize)
            .clipShape(RoundedRectangle(cornerRadius: bodyCorner, style: .continuous))
            .compositingGroup()
            .shadow(
                color: includeOuterPadding ? Color.black.opacity(0.24) : .clear,
                radius: includeOuterPadding ? s * (24.0 / 1024.0) : 0,
                x: 0,
                y: includeOuterPadding ? s * (12.0 / 1024.0) : 0
            )
        }
        .frame(width: pixelSize, height: pixelSize)
    }
}

@MainActor
func renderPNGData(pixelSize: Int, pointSize: Int) throws -> Data {
    let renderer = ImageRenderer(content: AppIconCanvas(pixelSize: CGFloat(pixelSize)))
    renderer.scale = 1.0
    renderer.isOpaque = false
    guard let cgImage = renderer.cgImage else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render \(pixelSize)x\(pixelSize) CGImage"])
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pointSize, height: pointSize)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    return png
}

func buildICNS(chunks: [(fourCC: String, png: Data)]) -> Data {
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
        let previewDir = args.count > 2 ? args[2] : nil

        let outURL = URL(fileURLWithPath: outIcns)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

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

        try MainActor.assumeIsolated {
            var cache: [String: Data] = [:]
            var chunks: [(fourCC: String, png: Data)] = []
            for spec in specs {
                let key = "\(spec.px)x\(spec.pt)"
                let data: Data
                if let existing = cache[key] {
                    data = existing
                } else {
                    data = try renderPNGData(pixelSize: spec.px, pointSize: spec.pt)
                    cache[key] = data
                }
                chunks.append((spec.fourCC, data))
            }

            let icnsData = buildICNS(chunks: chunks)
            try icnsData.write(to: outURL, options: .atomic)

            let pngURL = outURL.deletingPathExtension().appendingPathExtension("png")
            let readmePNG = try renderPNGData(pixelSize: 1024, pointSize: 1024)
            try readmePNG.write(to: pngURL, options: .atomic)

            guard let loaded = NSImage(contentsOf: outURL), loaded.representations.count >= 6 else {
                throw NSError(domain: "IconGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "AppKit failed to validate generated .icns"])
            }

            if let previewDir {
                let pDir = URL(fileURLWithPath: previewDir, isDirectory: true)
                try FileManager.default.createDirectory(at: pDir, withIntermediateDirectories: true)
                for px in [1024, 256, 64, 32, 16] {
                    let png = try renderPNGData(pixelSize: px, pointSize: px)
                    try png.write(to: pDir.appendingPathComponent("preview_\(px).png"))
                }
            }
        }
    }
}
