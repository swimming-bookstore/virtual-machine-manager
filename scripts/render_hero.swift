import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// Renders ONE unified, vibrant macOS-keynote hero banner (`docs/assets/hero.png` @ 2x Retina 2560x1280)
// and matching 1280x640 GitHub Social Preview (`docs/assets/social-preview.png` < 1 MB) showcasing the
// 3-pane native macOS Dark Mode workspace (`site/static/assets/gallery/02-ssh-terminal-dark.png`) with
// live Running & Paused VM sidebar previews, Debian 13 XFCE + Chromium MCP docs, and built-in Rust SSH terminal.

struct ColorfulHeroView: View {
    let appIcon: NSImage
    let windowShot: NSImage

    var body: some View {
        ZStack {
            // 1. Rich Vibrant macOS-Inspired Mesh Gradient Backdrop
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.11, blue: 0.28),
                    Color(red: 0.14, green: 0.10, blue: 0.32),
                    Color(red: 0.06, green: 0.18, blue: 0.36)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    Color(red: 0.88, green: 0.18, blue: 0.40).opacity(0.62),
                    Color(red: 0.72, green: 0.14, blue: 0.44).opacity(0.24),
                    .clear
                ],
                center: UnitPoint(x: 0.07, y: 0.94),
                startRadius: 20,
                endRadius: 520
            )

            RadialGradient(
                colors: [
                    Color(red: 0.18, green: 0.46, blue: 0.98).opacity(0.60),
                    Color(red: 0.25, green: 0.36, blue: 0.92).opacity(0.22),
                    .clear
                ],
                center: UnitPoint(x: 0.14, y: 0.08),
                startRadius: 15,
                endRadius: 480
            )

            RadialGradient(
                colors: [
                    Color(red: 0.54, green: 0.26, blue: 0.96).opacity(0.46),
                    .clear
                ],
                center: UnitPoint(x: 0.52, y: 0.12),
                startRadius: 10,
                endRadius: 430
            )

            RadialGradient(
                colors: [
                    Color(red: 0.08, green: 0.68, blue: 0.96).opacity(0.56),
                    Color(red: 0.12, green: 0.48, blue: 0.94).opacity(0.22),
                    .clear
                ],
                center: UnitPoint(x: 0.90, y: 0.84),
                startRadius: 20,
                endRadius: 500
            )

            VStack(spacing: 18) {
                // ================= TOP HEADER BAND =================
                HStack(alignment: .center, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 11) {
                            Image(nsImage: appIcon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 44, height: 44)
                                .shadow(color: .black.opacity(0.32), radius: 8, x: 0, y: 4)

                            Text("Virtual Machine Manager")
                                .font(.system(size: 20, weight: .bold))
                                .tracking(-0.35)
                                .foregroundStyle(.white.opacity(0.95))

                            Text("macOS 14+ · SwiftUI + Rust")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color(red: 0.64, green: 0.88, blue: 1.0))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.white.opacity(0.11))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                                )
                        }

                        HStack(spacing: 10) {
                            Text("Give AI agents a real Linux desktop.")
                                .font(.system(size: 38, weight: .bold))
                                .tracking(-1.2)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .shadow(color: .black.opacity(0.24), radius: 10, x: 0, y: 3)
                        }

                        Text("Clone OpenPGP-verified Debian 13 VMs in ~10ms — built-in MCP server, AT-SPI2 GUI & Rust SSH.")
                            .font(.system(size: 14.5, weight: .medium))
                            .tracking(-0.15)
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 12)

                    // Right-hand 2x2 proof pills
                    VStack(alignment: .trailing, spacing: 9) {
                        HStack(spacing: 9) {
                            featurePill(
                                icon: "bolt.fill",
                                tint: Color(red: 0.42, green: 0.94, blue: 0.66),
                                title: "~10ms APFS Fork"
                            )
                            featurePill(
                                icon: "server.rack",
                                tint: Color(red: 0.52, green: 0.86, blue: 1.0),
                                title: "13 MCP Tools"
                            )
                        }
                        HStack(spacing: 9) {
                            featurePill(
                                icon: "macwindow.and.cursorarrow",
                                tint: Color(red: 1.0, green: 0.72, blue: 0.44),
                                title: "AT-SPI2 GUI"
                            )
                            featurePill(
                                icon: "lock.shield.fill",
                                tint: Color(red: 1.0, green: 0.58, blue: 0.76),
                                title: "Encrypted Borg"
                            )
                        }
                    }
                }
                .frame(width: 1055)
                .padding(.top, 24)

                // ================= 3-PANE WIDESCREEN NATIVE MACOS WORKSPACE =================
                let winAspect = windowShot.size.width / max(1, windowShot.size.height)
                let targetH: CGFloat = 446
                let targetW: CGFloat = min(1192, targetH * winAspect)

                // Normalized bounds around "Forwarded :1111 -> Mac" badge inside Chromium in 02-ssh-terminal-dark.png (3080x1302)
                let badgeCenterX: CGFloat = (1606.0 / 3080.0) * targetW
                let badgeCenterY: CGFloat = (762.0 / 1302.0) * targetH

                ZStack(alignment: .bottom) {
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: windowShot)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: targetW, height: targetH)
                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 15, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1.1)
                            )
                            .shadow(color: .black.opacity(0.52), radius: 28, x: 0, y: 14)

                        // AI Agent multiplayer cursor + badge inside the live Debian Chromium window
                        HStack(alignment: .top, spacing: 4) {
                            AgentPointerCursor()
                                .frame(width: 22, height: 26)
                                .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 2)

                            Text("AI Agent")
                                .font(.system(size: 13.5, weight: .bold))
                                .tracking(-0.1)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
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
                                        .strokeBorder(Color.white.opacity(0.48), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.36), radius: 6, x: 0, y: 3)
                                .offset(y: 7)
                        }
                        .offset(x: badgeCenterX, y: badgeCenterY)
                    }
                    .frame(width: targetW, height: targetH)

                    // Floating Live MCP Call Bar anchored cleanly at bottom center
                    mcpCallBar
                        .offset(y: -12)
                }

                Spacer(minLength: 0)
            }
        }
        .frame(width: 1280, height: 640)
        .clipped()
    }

    private func featurePill(icon: String, tint: Color, title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tint.opacity(0.18))
                )

            Text(title)
                .font(.system(size: 13.5, weight: .bold))
                .tracking(-0.2)
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(width: 192)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.28))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
        )
    }

    private var mcpCallBar: some View {
        HStack(spacing: 11) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(red: 0.30, green: 0.92, blue: 0.60))
                    .frame(width: 8, height: 8)
                    .shadow(color: Color(red: 0.30, green: 0.92, blue: 0.60).opacity(0.85), radius: 4)
                Text("MCP")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(0.4)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(red: 0.46, green: 0.30, blue: 0.95))
            )

            HStack(spacing: 10) {
                Text("virtual_machine_gui")
                    .foregroundStyle(Color(red: 0.50, green: 0.88, blue: 1.0))

                HStack(spacing: 0) {
                    Text("snapshot(")
                        .foregroundStyle(.white.opacity(0.95))
                    Text("\"research-sandbox\"")
                        .foregroundStyle(Color(red: 0.52, green: 0.95, blue: 0.70))
                    Text(")")
                        .foregroundStyle(.white.opacity(0.95))
                }
            }
            .font(.system(size: 14.5, weight: .semibold, design: .monospaced))

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Color(red: 0.34, green: 0.92, blue: 0.62))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8.5)
        .background(
            Capsule(style: .continuous)
                .fill(Color(red: 0.05, green: 0.07, blue: 0.14).opacity(0.94))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.40), Color.white.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 14, x: 0, y: 6)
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
        let shotURL = root.appendingPathComponent("site/static/assets/gallery/02-ssh-terminal-dark.png")
        guard let icon = NSImage(contentsOf: root.appendingPathComponent("Resources/AppIcon.png")),
              let winShot = NSImage(contentsOf: shotURL) else {
            throw NSError(domain: "ViralHero", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing AppIcon.png or 02-ssh-terminal-dark.png"])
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
