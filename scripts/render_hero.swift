import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// Renders ONE unified, vibrant macOS-keynote colorful hero banner (`docs/assets/hero.png` @ 2x Retina 2560x1280)
// and matching 1280x640 GitHub Social Preview (`docs/assets/social-preview.png`) that look great on both
// GitHub Dark and Light pages — featuring larger, high-legibility 2x2 frosted-glass feature tiles for
// Native macOS, Rust, Debian 13, and MCP alongside the real `My Debian Anki` app window.

struct ColorfulHeroView: View {
    let appIcon: NSImage
    let windowShot: NSImage

    var body: some View {
        ZStack {
            // 1. Rich Vibrant macOS-Inspired Colorful Mesh Gradient Backdrop
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.15, blue: 0.36), // deep sapphire indigo
                    Color(red: 0.19, green: 0.14, blue: 0.38), // rich twilight violet
                    Color(red: 0.08, green: 0.22, blue: 0.42)  // ocean cobalt
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Warm coral-crimson glow bottom-left (echoes Debian & AppIcon crimson brushstroke)
            RadialGradient(
                colors: [
                    Color(red: 0.90, green: 0.18, blue: 0.38).opacity(0.72),
                    Color(red: 0.78, green: 0.15, blue: 0.45).opacity(0.28),
                    .clear
                ],
                center: UnitPoint(x: 0.08, y: 0.92),
                startRadius: 20,
                endRadius: 560
            )

            // Vibrant royal blue glow top-left
            RadialGradient(
                colors: [
                    Color(red: 0.18, green: 0.46, blue: 0.98).opacity(0.68),
                    Color(red: 0.25, green: 0.36, blue: 0.92).opacity(0.25),
                    .clear
                ],
                center: UnitPoint(x: 0.14, y: 0.08),
                startRadius: 15,
                endRadius: 520
            )

            // Luminous violet-magenta highlight upper-center
            RadialGradient(
                colors: [
                    Color(red: 0.56, green: 0.26, blue: 0.96).opacity(0.52),
                    .clear
                ],
                center: UnitPoint(x: 0.48, y: 0.15),
                startRadius: 10,
                endRadius: 460
            )

            // Electric cyan-sky highlight right / behind floating macOS window
            RadialGradient(
                colors: [
                    Color(red: 0.08, green: 0.68, blue: 0.96).opacity(0.65),
                    Color(red: 0.12, green: 0.48, blue: 0.94).opacity(0.26),
                    .clear
                ],
                center: UnitPoint(x: 0.88, y: 0.78),
                startRadius: 20,
                endRadius: 540
            )

            // Warm sunset amber-rose accent top-right edge
            RadialGradient(
                colors: [
                    Color(red: 0.96, green: 0.42, blue: 0.36).opacity(0.36),
                    .clear
                ],
                center: UnitPoint(x: 0.92, y: 0.10),
                startRadius: 10,
                endRadius: 380
            )

            HStack(alignment: .center, spacing: 34) {
                // ================= LEFT HAND SIDE =================
                VStack(alignment: .leading, spacing: 0) {
                    // Brand Lockup Row
                    HStack(spacing: 14) {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 82, height: 82)
                            .padding(.leading, -8)
                            .padding(.vertical, -8)
                            .padding(.trailing, -6)
                            .shadow(color: .black.opacity(0.28), radius: 10, x: 0, y: 5)

                        Text("Virtual Machine Manager")
                            .font(.system(size: 26, weight: .bold))
                            .tracking(-0.45)
                            .foregroundStyle(.white.opacity(0.96))
                    }
                    .padding(.bottom, 22)

                    // Bold Two-Line Headline (AI Agent Sandbox & Computer-Use Hook)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Give AI agents")
                            .font(.system(size: 56, weight: .bold))
                            .tracking(-1.7)
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.20), radius: 10, x: 0, y: 3)

                        Text("a real desktop.")
                            .font(.system(size: 56, weight: .bold))
                            .tracking(-1.7)
                            .foregroundStyle(.white.opacity(0.84))
                            .shadow(color: .black.opacity(0.16), radius: 10, x: 0, y: 3)
                    }
                    .padding(.bottom, 16)

                    // Crisp Use-Case Subtitle (Geometric scale step: 56 -> 26 -> 22.5 -> 19 -> 16.5)
                    Text("Spin up isolated Debian Linux VMs on macOS\nvia MCP — let agents install apps, run code,\nand control any GUI.")
                        .font(.system(size: 22.5, weight: .medium))
                        .tracking(-0.3)
                        .foregroundStyle(.white.opacity(0.90))
                        .lineSpacing(4.5)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(.bottom, 22)

                    // Larger, High-Impact 2x2 Single-Line Frosted Glass Pills
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            featureTile(
                                icon: "lock.desktopcomputer",
                                iconTint: Color(red: 0.42, green: 0.94, blue: 0.66),
                                title: "Agent Sandbox"
                            )
                            featureTile(
                                icon: "server.rack",
                                iconTint: Color(red: 0.52, green: 0.86, blue: 1.0),
                                title: "MCP Server"
                            )
                        }
                        HStack(spacing: 12) {
                            featureTile(
                                icon: "macwindow.and.cursorarrow",
                                iconTint: Color(red: 1.0, green: 0.70, blue: 0.44),
                                title: "Computer Use"
                            )
                            featureTile(
                                icon: "externaldrive.badge.timemachine",
                                iconTint: Color(red: 1.0, green: 0.58, blue: 0.76),
                                title: "Fork & Backup"
                            )
                        }
                    }
                }
                .frame(width: 506, alignment: .leading)
                .padding(.leading, 43)

                // ================= RIGHT HAND SIDE (REAL LIVE APP WINDOW + LIVE MCP AGENT ACTION) =================
                let winAspect = windowShot.size.width / max(1, windowShot.size.height)
                let targetH: CGFloat = 425
                let targetW: CGFloat = targetH * winAspect
                // Exact normalized bounds of the "Good" button in docs/assets/app-window-anki.png (2048x1332)
                let goodCenterX: CGFloat = (1100.0 / 2048.0) * targetW
                let goodCenterY: CGFloat = (1286.5 / 1332.0) * targetH
                let goodW: CGFloat = (120.0 / 2048.0) * targetW + 6
                let goodH: CGFloat = (49.0 / 1332.0) * targetH + 5

                VStack(alignment: .center, spacing: 22) {
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: windowShot)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: targetW, height: targetH)
                            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                            .shadow(color: .black.opacity(0.45), radius: 32, x: 0, y: 18)
                            .shadow(color: .black.opacity(0.22), radius: 6, x: 0, y: 3)

                        // AT-SPI2 Semantic Target Highlight around Anki's "Good" button
                        ZStack {
                            Capsule(style: .continuous)
                                .stroke(Color(red: 0.48, green: 0.32, blue: 0.98).opacity(0.38), lineWidth: 6)
                                .frame(width: goodW + 6, height: goodH + 6)

                            Capsule(style: .continuous)
                                .fill(Color(red: 0.48, green: 0.32, blue: 0.98).opacity(0.14))
                                .frame(width: goodW, height: goodH)

                            Capsule(style: .continuous)
                                .strokeBorder(Color(red: 0.45, green: 0.28, blue: 0.96), lineWidth: 2.4)
                                .frame(width: goodW, height: goodH)
                        }
                        .position(x: goodCenterX, y: goodCenterY)

                        // Larger Multiplayer-style AI Agent Cursor + Badge pinned by exact pointer tip
                        HStack(alignment: .top, spacing: 4) {
                            AgentPointerCursor()
                                .frame(width: 24, height: 28)
                                .shadow(color: .black.opacity(0.40), radius: 4, x: 0, y: 2)

                            Text("AI Agent")
                                .font(.system(size: 14.5, weight: .bold))
                                .tracking(-0.15)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [
                                                    Color(red: 0.49, green: 0.31, blue: 0.98),
                                                    Color(red: 0.38, green: 0.24, blue: 0.88)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.48), lineWidth: 1.1)
                                )
                                .shadow(color: .black.opacity(0.34), radius: 7, x: 0, y: 3)
                                .offset(y: 7)
                        }
                        .offset(x: goodCenterX + 14, y: goodCenterY + 1)
                    }
                    .frame(width: targetW, height: targetH)

                    // Sleek Live MCP Tool Call Pill
                    mcpCallBar
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 1280, height: 640)
        .clipped()
    }

    private func featureTile(icon: String, iconTint: Color, title: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11.5, style: .continuous)
                    .fill(Color.black.opacity(0.20))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11.5, style: .continuous)
                            .fill(iconTint.opacity(0.20))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11.5, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [iconTint.opacity(0.55), iconTint.opacity(0.18)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                    )
                    .frame(width: 44, height: 44)

                Image(systemName: icon)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 20.5, weight: .semibold))
                    .foregroundStyle(iconTint)
            }

            Text(title)
                .font(.system(size: 19, weight: .bold))
                .tracking(-0.25)
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(width: 247)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.38), Color.white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 5)
    }

    private var mcpCallBar: some View {
        HStack(spacing: 12) {
            // Live MCP Badge
            HStack(spacing: 7) {
                Circle()
                    .fill(Color(red: 0.30, green: 0.92, blue: 0.60))
                    .frame(width: 9, height: 9)
                    .shadow(color: Color(red: 0.30, green: 0.92, blue: 0.60).opacity(0.85), radius: 4)
                Text("MCP")
                    .font(.system(size: 14.5, weight: .heavy))
                    .tracking(0.4)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(red: 0.46, green: 0.30, blue: 0.95))
            )

            // Real Monospaced MCP Tool Call
            HStack(spacing: 12) {
                Text("virtual_machine_gui")
                    .foregroundStyle(Color(red: 0.50, green: 0.88, blue: 1.0))

                HStack(spacing: 0) {
                    Text("click_element(")
                        .foregroundStyle(.white.opacity(0.95))
                    Text("\"Good\"")
                        .foregroundStyle(Color(red: 0.52, green: 0.95, blue: 0.70))
                    Text(")")
                        .foregroundStyle(.white.opacity(0.95))
                }
            }
            .font(.system(size: 16.5, weight: .semibold, design: .monospaced))

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color(red: 0.34, green: 0.92, blue: 0.62))
                .padding(.leading, 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(
            Capsule(style: .continuous)
                .fill(Color(red: 0.05, green: 0.07, blue: 0.14).opacity(0.90))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.36), Color.white.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: .black.opacity(0.38), radius: 16, x: 0, y: 8)
    }
}

private struct AgentPointerCursor: View {
    var body: some View {
        Canvas { ctx, size in
            let sx = size.width / 19.0
            let sy = size.height / 22.0
            var path = Path()
            path.move(to: CGPoint(x: 2 * sx, y: 2 * sy))
            path.addLine(to: CGPoint(x: 2 * sx, y: 18.5 * sy))
            path.addLine(to: CGPoint(x: 6.6 * sx, y: 14.4 * sy))
            path.addLine(to: CGPoint(x: 10.2 * sx, y: 20.5 * sy))
            path.addLine(to: CGPoint(x: 13.0 * sx, y: 19.0 * sy))
            path.addLine(to: CGPoint(x: 9.4 * sx, y: 12.9 * sy))
            path.addLine(to: CGPoint(x: 15.5 * sx, y: 12.4 * sy))
            path.closeSubpath()

            ctx.fill(path, with: .color(Color(red: 0.46, green: 0.29, blue: 0.96)))
            ctx.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 2.0, lineJoin: .round))
        }
    }
}

@MainActor
private func renderPNG<V: View>(
    _ view: V,
    pointSize: CGSize,
    scale: CGFloat,
    to url: URL
) throws {
    let wrapped = view
        .frame(width: pointSize.width, height: pointSize.height)
        .environment(\.colorScheme, .dark)
        .transaction { $0.animation = nil }

    let win = NSWindow(
        contentRect: NSRect(origin: .zero, size: pointSize),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.appearance = NSAppearance(named: .darkAqua)
    let host = NSHostingView(rootView: wrapped)
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = NSRect(origin: .zero, size: pointSize)
    win.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    host.layoutSubtreeIfNeeded()

    let pixelW = Int((pointSize.width * scale).rounded())
    let pixelH = Int((pointSize.height * scale).rounded())
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelW,
        pixelsHigh: pixelH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: pixelW * 4,
        bitsPerPixel: 32
    ) else {
        throw NSError(domain: "ViralHero", code: 1, userInfo: nil)
    }
    rep.size = pointSize
    host.cacheDisplay(in: host.bounds, to: rep)
    win.orderOut(nil)

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "ViralHero", code: 2, userInfo: nil)
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: url)
    print("Wrote \(url.path) (\(pixelW)x\(pixelH), \(png.count / 1024) KB)")
}

@main
enum RenderViralHero {
    @MainActor
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let assetsDir = root.appendingPathComponent("docs/assets", isDirectory: true)
        guard let icon = NSImage(contentsOf: root.appendingPathComponent("Resources/AppIcon.png")),
              let winShot = NSImage(contentsOf: assetsDir.appendingPathComponent("app-window-anki.png")) else {
            throw NSError(domain: "ViralHero", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing AppIcon.png or docs/assets/app-window-anki.png"])
        }

        // Single unified 2x Retina Hero Banner for README.md (looks great on both Dark and Light GitHub themes)
        try renderPNG(
            ColorfulHeroView(appIcon: icon, windowShot: winShot),
            pointSize: CGSize(width: 1280, height: 640),
            scale: 2.0,
            to: assetsDir.appendingPathComponent("hero.png")
        )
        // Exact 1280x640 (< 1 MB) GitHub Social Preview Open Graph Card
        try renderPNG(
            ColorfulHeroView(appIcon: icon, windowShot: winShot),
            pointSize: CGSize(width: 1280, height: 640),
            scale: 1.0,
            to: assetsDir.appendingPathComponent("social-preview.png")
        )
    }
}
