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

            HStack(alignment: .center, spacing: 30) {
                // ================= LEFT HAND SIDE =================
                VStack(alignment: .leading, spacing: 0) {
                    // Brand Lockup Row
                    HStack(spacing: 14) {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 52, height: 52)
                            .shadow(color: .black.opacity(0.30), radius: 10, x: 0, y: 5)

                        Text("Virtual Machine Manager")
                            .font(.system(size: 16.5, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(.white.opacity(0.95))
                    }
                    .padding(.bottom, 22)

                    // Bold Two-Line Headline (AI Agent Sandbox & Computer-Use Hook)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Give AI agents")
                            .font(.system(size: 48, weight: .bold))
                            .tracking(-1.5)
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.20), radius: 10, x: 0, y: 3)

                        Text("a real desktop.")
                            .font(.system(size: 48, weight: .bold))
                            .tracking(-1.5)
                            .foregroundStyle(.white.opacity(0.84))
                            .shadow(color: .black.opacity(0.16), radius: 10, x: 0, y: 3)
                    }
                    .padding(.bottom, 16)

                    // Crisp Use-Case Subtitle
                    Text("Spin up isolated Debian VMs via MCP — let agents install apps, run untrusted code, and control any GUI safely.")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineSpacing(4.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 454, alignment: .leading)
                        .padding(.bottom, 26)

                    // Larger, High-Impact 2x2 Frosted Glass Use-Case Tiles
                    VStack(alignment: .leading, spacing: 11) {
                        HStack(spacing: 11) {
                            featureTile(
                                icon: "shield.lefthalf.filled",
                                iconTint: Color(red: 0.45, green: 0.92, blue: 0.65),
                                title: "Agent Sandbox",
                                subtitle: "Isolated VMs for AI code"
                            )
                            featureTile(
                                icon: "sparkles",
                                iconTint: Color(red: 0.56, green: 0.86, blue: 1.0),
                                title: "MCP App Setup",
                                subtitle: "Agents install & run apps"
                            )
                        }
                        HStack(spacing: 11) {
                            featureTile(
                                icon: "cursorarrow.click.2",
                                iconTint: Color(red: 1.0, green: 0.68, blue: 0.46),
                                title: "Computer Use",
                                subtitle: "Click, type & control UI"
                            )
                            featureTile(
                                icon: "arrow.triangle.branch",
                                iconTint: Color(red: 1.0, green: 0.56, blue: 0.72),
                                title: "Fork & Back Up",
                                subtitle: "VM forks & Borg backup"
                            )
                        }
                    }
                }
                .frame(width: 472, alignment: .leading)
                .padding(.leading, 48)

                // ================= RIGHT HAND SIDE (REAL LIVE APP WINDOW) =================
                let winAspect = windowShot.size.width / max(1, windowShot.size.height)
                let targetH: CGFloat = 450
                let targetW: CGFloat = targetH * winAspect

                ZStack {
                    Image(nsImage: windowShot)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: targetW, height: targetH)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .padding(7)
                .background(
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.55), Color.white.opacity(0.16)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.2
                        )
                )
                .shadow(color: .black.opacity(0.42), radius: 34, x: 0, y: 20)
                .shadow(color: .black.opacity(0.20), radius: 6, x: 0, y: 3)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 1280, height: 640)
        .clipped()
    }

    private func featureTile(icon: String, iconTint: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.16))
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iconTint)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 222)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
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
