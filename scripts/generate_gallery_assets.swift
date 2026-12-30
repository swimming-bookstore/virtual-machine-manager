import AppKit
import CoreGraphics
import Darwin
import Foundation
import SwiftUI

// Deterministic 2x Retina screenshot generator for the Virtual Machine Manager website (`site/static/assets/gallery/`).
// Renders the REAL SwiftUI views from `Sources/` in both macOS Light (`.aqua`) and Dark (`.darkAqua`) appearances
// inside a strictly isolated `/tmp` `VMM_DIR` (never touching `~/Library/Application Support/virtual-machine-manager`).

private func log(_ msg: String) {
    print("[GALLERY] \(msg)")
    fflush(stdout)
}

private struct GalleryFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func pumpRunLoop(_ seconds: TimeInterval = 0.06) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

// MARK: - Minimal Synthetic Partitioned + Ext4 Disk Builder (OfflineFs-Compatible, < 1 ms)

/// Builds a sparse partitioned `disk.img` of `gib` GiB whose MBR partition 1 at sector 2048 holds a valid
/// read-only ext4 filesystem containing `/etc/borgmatic/config.yaml`, so `OfflineFs` and `BackupChannelStore`
/// parse genuine Borgmatic backup configuration without booting a VM or touching real data.
private func writeExt4DiskWithBorgmatic(at url: URL, gib: UInt64, borgmaticYAML: String) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }

    let totalBytes = gib * 1024 * 1024 * 1024
    try handle.truncate(atOffset: totalBytes)

    let partStartSector: UInt32 = 2048
    let partOffset = UInt64(partStartSector) * 512
    let partSectors = UInt32(min(UInt64(UInt32.max), (totalBytes / 512) - UInt64(partStartSector)))

    var mbr = Data(count: 512)
    mbr[446 + 4] = 0x83
    withUnsafeBytes(of: partStartSector.littleEndian) { mbr.replaceSubrange((446 + 8)..<(446 + 12), with: $0) }
    withUnsafeBytes(of: partSectors.littleEndian) { mbr.replaceSubrange((446 + 12)..<(446 + 16), with: $0) }
    mbr[510] = 0x55
    mbr[511] = 0xAA
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: mbr)

    // Minimal 24-block (96 KB) ext4 filesystem image inside partition 1
    let bs = 4096
    let totalBlocks = 24
    var img = [UInt8](repeating: 0, count: totalBlocks * bs)

    func putU16(_ base: Int, _ val: UInt16) {
        let le = val.littleEndian
        withUnsafeBytes(of: le) { raw in
            for i in 0..<2 { img[base + i] = raw[i] }
        }
    }
    func putU32(_ base: Int, _ val: UInt32) {
        let le = val.littleEndian
        withUnsafeBytes(of: le) { raw in
            for i in 0..<4 { img[base + i] = raw[i] }
        }
    }

    // Superblock at +1024
    let sb = 1024
    putU32(sb + 0x00, 32)                     // s_inodes_count
    putU32(sb + 0x04, UInt32(totalBlocks))    // s_blocks_count_lo
    putU32(sb + 0x18, 2)                      // s_log_block_size (4096)
    putU32(sb + 0x20, UInt32(totalBlocks))    // s_blocks_per_group
    putU32(sb + 0x28, 32)                     // s_inodes_per_group
    putU16(sb + 0x38, 0xEF53)                 // EXT4_SUPER_MAGIC
    putU32(sb + 0x4C, 1)                      // s_rev_level
    putU16(sb + 0x58, 256)                    // s_inode_size
    putU32(sb + 0x60, 0x0002 | 0x0080)        // FILETYPE | 64BIT
    putU16(sb + 0xFE, 64)                     // s_desc_size

    // Group descriptor table at block 1 (+4096) -> inode table at block 2
    putU32(bs + 8, 2)

    func makeSingleExtent(physBlock: UInt32, len: UInt16) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 60)
        func set16(_ o: Int, _ v: UInt16) {
            let le = v.littleEndian
            withUnsafeBytes(of: le) { r in b[o] = r[0]; b[o + 1] = r[1] }
        }
        func set32(_ o: Int, _ v: UInt32) {
            let le = v.littleEndian
            withUnsafeBytes(of: le) { r in for i in 0..<4 { b[o + i] = r[i] } }
        }
        set16(0, 0xF30A) // EXT4_EXTENT_MAGIC
        set16(2, 1)      // eh_entries
        set16(4, 4)      // eh_max
        set16(6, 0)      // eh_depth
        set32(12, 0)     // ee_block
        set16(16, len)   // ee_len
        set16(18, 0)     // ee_start_hi
        set32(20, physBlock)
        return b
    }

    func writeInode(ino: UInt32, mode: UInt16, size: Int, physBlock: UInt32) {
        let off = 2 * bs + Int(ino - 1) * 256
        putU16(off + 0x00, mode)
        putU32(off + 0x04, UInt32(size & 0xFFFF_FFFF))
        putU32(off + 0x10, 1_765_800_000)
        putU32(off + 0x1C, 8)
        putU32(off + 0x20, 0x0008_0000) // EXT4_EXTENTS_FL
        let ext = makeSingleExtent(physBlock: physBlock, len: 1)
        for i in 0..<60 { img[off + 0x28 + i] = ext[i] }
        putU16(off + 0x80, 32)
    }

    func writeDirBlock(blk: Int, entries: [(UInt32, UInt8, String)]) {
        var off = blk * bs
        let end = (blk + 1) * bs
        for (idx, entry) in entries.enumerated() {
            let nbytes = Array(entry.2.utf8)
            let minLen = ((8 + nbytes.count + 3) / 4) * 4
            let recLen = (idx + 1 == entries.count) ? (end - off) : minLen
            putU32(off + 0, entry.0)
            putU16(off + 4, UInt16(recLen))
            img[off + 6] = UInt8(nbytes.count)
            img[off + 7] = entry.1
            for i in 0..<nbytes.count { img[off + 8 + i] = nbytes[i] }
            off += recLen
        }
    }

    let sIFDIR: UInt16 = 0x4000 | 0o755
    let sIFREG: UInt16 = 0x8000 | 0o644

    // Inode 2: `/` -> block 10
    writeInode(ino: 2, mode: sIFDIR, size: bs, physBlock: 10)
    writeDirBlock(blk: 10, entries: [(2, 2, "."), (2, 2, ".."), (11, 2, "etc")])

    // Inode 11: `/etc` -> block 11
    writeInode(ino: 11, mode: sIFDIR, size: bs, physBlock: 11)
    writeDirBlock(blk: 11, entries: [(11, 2, "."), (2, 2, ".."), (12, 2, "borgmatic")])

    // Inode 12: `/etc/borgmatic` -> block 12
    writeInode(ino: 12, mode: sIFDIR, size: bs, physBlock: 12)
    writeDirBlock(blk: 12, entries: [(12, 2, "."), (11, 2, ".."), (13, 1, "config.yaml")])

    // Inode 13: `/etc/borgmatic/config.yaml` -> block 13
    let yamlBytes = Array(borgmaticYAML.utf8)
    writeInode(ino: 13, mode: sIFREG, size: yamlBytes.count, physBlock: 13)
    for i in 0..<min(bs, yamlBytes.count) {
        img[13 * bs + i] = yamlBytes[i]
    }

    try handle.seek(toOffset: partOffset)
    try handle.write(contentsOf: Data(img))
}

// MARK: - Guest Desktop Framebuffers (16:10 Retina)

/// Crops the real Debian 13 XFCE + Anki 26.09.5 Kaishi 1.5k Japanese card framebuffer (`1968x1228`, 16:10)
/// from `docs/assets/app-window-anki.png` so there are zero outer window borders or black bars.
private func loadRealAnkiFramebuffer(root: URL) throws -> (full: NSImage, topPanel: CGImage) {
    let srcURL = root.appendingPathComponent("docs/assets/app-window-anki.png")
    guard let srcImg = NSImage(contentsOf: srcURL) else {
        throw GalleryFailure("Missing \(srcURL.path)")
    }
    var rect = NSRect(origin: .zero, size: srcImg.size)
    guard let cg = srcImg.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
        throw GalleryFailure("Could not decode \(srcURL.path)")
    }
    let cropRect: CGRect
    if cg.width == 1968 && cg.height == 1328 {
        cropRect = CGRect(x: 0, y: 100, width: 1968, height: 1228)
    } else {
        cropRect = CGRect(x: 40, y: 104, width: 1968, height: 1228)
    }
    guard let cropped = cg.cropping(to: cropRect) else {
        throw GalleryFailure("Could not crop guest desktop")
    }
    // Top 50px of `cropped` is the authentic Debian 13 XFCE panel (`Applications`, workspace pager, clock, `debian`)
    let panelRect = CGRect(x: 0, y: 0, width: 1968, height: 50)
    guard let panelCG = cropped.cropping(to: panelRect) else {
        throw GalleryFailure("Could not crop XFCE top panel")
    }
    let out = NSImage(cgImage: cropped, size: NSSize(width: 984, height: 614))
    return (out, panelCG)
}

/// Renders a realistic 16:10 Debian 13 XFCE developer desktop (`research-sandbox`) using the authentic XFCE top panel
/// plus an XFCE Terminal running Zola/Pytest and a local browser preview on `:1111`.
@MainActor
private func renderDevDesktopFramebuffer(xfceTopPanel: CGImage) throws -> NSImage {
    let panelImg = NSImage(cgImage: xfceTopPanel, size: NSSize(width: 984, height: 25))
    let size = CGSize(width: 984, height: 615)

    let desktop = ZStack(alignment: .topLeading) {
        // Debian 13 Trixie deep sapphire-cerulean wallpaper gradient
        LinearGradient(
            colors: [
                Color(red: 0.08, green: 0.23, blue: 0.38),
                Color(red: 0.11, green: 0.34, blue: 0.49),
                Color(red: 0.07, green: 0.19, blue: 0.33),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        RadialGradient(
            colors: [Color(red: 0.20, green: 0.62, blue: 0.74).opacity(0.32), .clear],
            center: UnitPoint(x: 0.72, y: 0.28),
            startRadius: 20,
            endRadius: 460
        )

        // Authentic XFCE top panel with updated window chip
        ZStack(alignment: .leading) {
            Image(nsImage: panelImg)
                .resizable()
                .frame(width: 984, height: 25)
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(red: 0.78, green: 0.77, blue: 0.75))
                    .frame(width: 148, height: 21)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 5) {
                            Image(systemName: "terminal.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.black.opacity(0.75))
                            Text("debian@sandbox: ~/site")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.black.opacity(0.85))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                    }
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(red: 0.85, green: 0.84, blue: 0.83))
                    .frame(width: 142, height: 21)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 5) {
                            Image(systemName: "globe")
                                .font(.system(size: 10))
                                .foregroundStyle(Color(red: 0.18, green: 0.48, blue: 0.82))
                            Text("127.0.0.1:1111 — Docs")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color.black.opacity(0.82))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                    }
            }
            .offset(x: 84, y: 0)
        }

        // Left XFCE Window: XFCE4-Terminal
        VStack(spacing: 0) {
            HStack {
                Text("debian@research-sandbox: ~/site")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.88))
                Spacer()
                HStack(spacing: 7) {
                    Text("—").font(.system(size: 10, weight: .bold))
                    Text("□").font(.system(size: 10, weight: .bold))
                    Text("×").font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(Color.white.opacity(0.65))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(red: 0.16, green: 0.18, blue: 0.22))

            VStack(alignment: .leading, spacing: 5) {
                Group {
                    HStack(spacing: 0) {
                        Text("debian@research-sandbox").foregroundStyle(Color(red: 0.34, green: 0.86, blue: 0.56)).bold()
                        Text(":").foregroundStyle(.white)
                        Text("~/site").foregroundStyle(Color(red: 0.44, green: 0.72, blue: 0.98)).bold()
                        Text("$ zola serve --port 1111").foregroundStyle(.white)
                    }
                    Text("Building site…").foregroundStyle(Color.white.opacity(0.72))
                    Text("Checking all internal links…").foregroundStyle(Color.white.opacity(0.72))
                    Text("-> Successfully checked 11 internal link(s)").foregroundStyle(Color(red: 0.34, green: 0.86, blue: 0.56))
                    Text("-> Creating 11 pages (0 orphan) and 1 sections").foregroundStyle(Color.white.opacity(0.85))
                    Text("Done in 48ms.").foregroundStyle(Color(red: 0.34, green: 0.86, blue: 0.56)).bold()
                    Text("")
                    Text("Web server is available at http://127.0.0.1:1111")
                        .foregroundStyle(Color(red: 0.52, green: 0.82, blue: 1.0))
                    Text("Listening for changes in /mnt/site/{content,static,templates}")
                        .foregroundStyle(Color.white.opacity(0.65))
                    Text("Press Ctrl+C to stop")
                        .foregroundStyle(Color.white.opacity(0.50))
                }
                Spacer()
                HStack(spacing: 0) {
                    Text("[2026-12-18 11:58:04] ").foregroundStyle(Color.white.opacity(0.45))
                    Text("GET /gallery/ ").foregroundStyle(Color(red: 0.34, green: 0.86, blue: 0.56))
                    Text("200 OK · 2.1ms").foregroundStyle(Color.white.opacity(0.82))
                }
            }
            .font(.system(size: 11.2, design: .monospaced))
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(red: 0.07, green: 0.08, blue: 0.11))
        }
        .frame(width: 448, height: 516)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.black.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
        .offset(x: 24, y: 52)

        // Right XFCE Window: Chromium Browser on Debian 13
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Chromium — localhost:1111")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.80))
                Spacer()
                HStack(spacing: 7) {
                    Text("—").font(.system(size: 10, weight: .bold))
                    Text("□").font(.system(size: 10, weight: .bold))
                    Text("×").font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(Color.black.opacity(0.55))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(red: 0.88, green: 0.89, blue: 0.91))

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    Text("http://127.0.0.1:1111/docs/mcp-quickstart/")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.75))
                    Spacer()
                }
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 11).fill(Color.white))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Color(red: 0.94, green: 0.95, blue: 0.96))

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 7) {
                    Circle().fill(Color(red: 0.26, green: 0.58, blue: 0.84)).frame(width: 8, height: 8)
                    Text("Virtual Machine Manager · Local Preview")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.26, green: 0.58, blue: 0.84))
                }
                Text("Connect MCP Clients")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(red: 0.16, green: 0.17, blue: 0.20))
                Text("Expose 14 native Linux desktop, APFS fork, VirtioFS share, and Borg backup tools over stdio.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 0.34, green: 0.36, blue: 0.40))
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("$ claude mcp add virtual-machine-manager -- \\")
                    Text("    /Applications/virtual-machine-manager.app/\\")
                    Text("    Contents/MacOS/virtual-machine-worker mcp")
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color(red: 0.14, green: 0.20, blue: 0.30))
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color(red: 0.96, green: 0.97, blue: 0.99)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.black.opacity(0.08), lineWidth: 1))

                HStack(spacing: 8) {
                    Label("Forwarded :1111 → Mac", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.10, green: 0.54, blue: 0.30))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color(red: 0.10, green: 0.54, blue: 0.30).opacity(0.11)))
                    Label("/mnt/site Read Only", systemImage: "folder.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(red: 0.22, green: 0.48, blue: 0.78))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color(red: 0.22, green: 0.48, blue: 0.78).opacity(0.11)))
                }
                Spacer()
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.white)
        }
        .frame(width: 468, height: 506)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.black.opacity(0.32), lineWidth: 1))
        .shadow(color: .black.opacity(0.34), radius: 14, y: 6)
        .offset(x: 492, y: 62)
    }
    .frame(width: size.width, height: size.height)

    let rep = try rasterizeView(desktop, pointSize: size, scale: 2.0, dark: false)
    let img = NSImage(size: size)
    img.addRepresentation(rep)
    return img
}

// MARK: - Deterministic 2x Retina SwiftUI Offscreen Rasterizer

private final class KeySnapshotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Retains offscreen `NSWindow` instances containing `VZVirtualMachineView` until process exit
/// so `Virtualization.framework` never traps on offscreen view teardown or window reparenting.
@MainActor private var retainedWindows: [NSWindow] = []

@MainActor
private func rasterizeView<V: View>(
    _ view: V,
    pointSize: CGSize,
    scale: CGFloat = 2.0,
    dark: Bool,
    afterMount: (@MainActor (NSView) -> Void)? = nil
) throws -> NSBitmapImageRep {
    let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
    let appearance = NSAppearance(named: appearanceName)

    let wrapped = view
        .frame(width: pointSize.width, height: pointSize.height)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.controlActiveState, .key)
        .transaction { $0.animation = nil }

    let win = KeySnapshotWindow(
        contentRect: NSRect(origin: .zero, size: pointSize),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    retainedWindows.append(win)
    win.appearance = appearance
    win.backgroundColor = .clear
    win.isOpaque = false

    let host = NSHostingView(rootView: wrapped)
    host.appearance = appearance
    host.frame = NSRect(origin: .zero, size: pointSize)
    win.contentView = host

    host.layoutSubtreeIfNeeded()
    pumpRunLoop(0.08)
    if let afterMount {
        afterMount(host)
        host.layoutSubtreeIfNeeded()
        pumpRunLoop(0.08)
    }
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
        throw GalleryFailure("Failed to allocate \(pixelW)x\(pixelH) bitmap")
    }
    rep.size = pointSize
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep
}

@MainActor
private func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw GalleryFailure("Could not encode PNG for \(url.lastPathComponent)")
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    log("Wrote \(url.lastPathComponent) (\(rep.pixelsWide)x\(rep.pixelsHigh), \(data.count / 1024) KB)")
}

// MARK: - Native macOS Window Chrome Wrapper (Exact Traffic Lights + Hairline Rim)

private struct MacTrafficLights: View {
    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(red: 1.00, green: 0.373, blue: 0.341))
                .overlay(Circle().strokeBorder(Color.black.opacity(0.14), lineWidth: 0.5))
                .frame(width: 12, height: 12)
            Circle()
                .fill(Color(red: 0.996, green: 0.737, blue: 0.180))
                .overlay(Circle().strokeBorder(Color.black.opacity(0.14), lineWidth: 0.5))
                .frame(width: 12, height: 12)
            Circle()
                .fill(Color(red: 0.157, green: 0.784, blue: 0.251))
                .overlay(Circle().strokeBorder(Color.black.opacity(0.14), lineWidth: 0.5))
                .frame(width: 12, height: 12)
        }
    }
}

/// Wraps the full-window `BrowserWindowContent` with exact macOS traffic lights centered vertically inside the `50pt` top bar,
/// clipped cleanly to macOS's `13pt` continuous window corner radius with zero outer background margin so the website's own
/// `.window-frame` / gallery card wraps it cleanly edge-to-edge.
private struct WorkspaceWindowFrame<Content: View>: View {
    let dark: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            content()
                .background(Color(nsColor: .windowBackgroundColor))

            MacTrafficLights()
                .padding(.leading, 18)
                .padding(.top, 19)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                    lineWidth: 0.75
                )
        )
    }
}

/// Wraps a utility window (`Plugins`, `Set Up Debian 13`, or Inspector panel card) in standard macOS titled window chrome.
private struct TitledUtilityWindow<Content: View>: View {
    let title: String
    let dark: Bool
    var showTitlebar: Bool = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if showTitlebar {
                ZStack {
                    HStack {
                        MacTrafficLights()
                        Spacer()
                    }
                    .padding(.horizontal, 14)

                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                }
                .frame(height: 36)
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.16) : Color.black.opacity(0.13), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(dark ? 0.42 : 0.12), radius: 18, x: 0, y: 8)
    }
}

/// Subtle theme-matched backdrop used for side-by-side dual-panel / dual-window close-up gallery cards.
private struct DualShowcaseStage<Content: View>: View {
    let dark: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            LinearGradient(
                colors: dark
                    ? [Color(red: 0.075, green: 0.085, blue: 0.110), Color(red: 0.095, green: 0.110, blue: 0.145)]
                    : [Color(red: 0.945, green: 0.960, blue: 0.982), Color(red: 0.965, green: 0.972, blue: 0.988)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [
                    Color(red: 0.26, green: 0.58, blue: 0.84).opacity(dark ? 0.16 : 0.10),
                    .clear,
                ],
                center: UnitPoint(x: 0.2, y: 0.15),
                startRadius: 20,
                endRadius: 480
            )
            content()
        }
    }
}

// MARK: - Accessibility Button Trigger Helper (for `@State private` Segmented Pickers)

@MainActor
private func pressButtonInViewHierarchy(_ root: Any, matchingTitle target: String) -> Bool {
    if let button = root as? NSButton, button.title == target {
        button.performClick(nil)
        return true
    }
    if let ax = root as? NSAccessibilityProtocol {
        let role = ax.accessibilityRole()?.rawValue ?? ""
        let label = ax.accessibilityLabel() ?? ""
        let title = ax.accessibilityTitle() ?? ""
        if (role == NSAccessibility.Role.button.rawValue || role == NSAccessibility.Role.radioButton.rawValue),
           (title == target || label == target) {
            if ax.accessibilityPerformPress() {
                return true
            }
        }
        if let kids = ax.accessibilityChildren() {
            for child in kids {
                if pressButtonInViewHierarchy(child, matchingTitle: target) {
                    return true
                }
            }
        }
    }
    if let view = root as? NSView {
        for sub in view.subviews {
            if pressButtonInViewHierarchy(sub, matchingTitle: target) {
                return true
            }
        }
    }
    return false
}

// MARK: - Main Entrypoint

@main
enum GenerateGalleryAssets {
    @MainActor
    static func main() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vmm-site-gallery-\(getpid())-\(UUID().uuidString)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("Could not create isolated temp VMM_DIR: \(error)\n".utf8))
            Foundation.exit(1)
        }
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Strictly isolate VMM_DIR and bundled plugins BEFORE any VMM model initializes.
        setenv("VMM_DIR", tmpDir.path, 1)
        setenv("VMM_PLUGINS_DIR", root.appendingPathComponent("plugins").path, 1)

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        do {
            try generateAll(root: root, tmpDir: tmpDir)
            try? FileManager.default.removeItem(at: tmpDir)
            log("GALLERY_ASSETS_OK")
            Darwin._exit(0)
        } catch {
            try? FileManager.default.removeItem(at: tmpDir)
            FileHandle.standardError.write(Data("[GALLERY] Failed: \(error)\n".utf8))
            Darwin._exit(1)
        }
    }

    @MainActor
    private static func generateAll(root: URL, tmpDir: URL) throws {
        let outDir = root.appendingPathComponent("site/static/assets/gallery", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // 1. Mark golden snapshot ready in isolated tmpDir + create dummy SSH key
        let snapDir = tmpDir.appendingPathComponent("snapshots/debian-13", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try Data("ready".utf8).write(to: snapDir.appendingPathComponent("disk.img"))
        let sshDir = tmpDir.appendingPathComponent("ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try Data("isolated-key".utf8).write(to: sshDir.appendingPathComponent("id_ed25519"))

        // 2. Load real Debian 13 XFCE + Anki framebuffer & synthesize Dev Desktop framebuffer
        let (ankiDesktop, xfcePanel) = try loadRealAnkiFramebuffer(root: root)
        let devDesktop = try renderDevDesktopFramebuffer(xfceTopPanel: xfcePanel)

        // 3. Seed 4 isolated VMs in `tmpDir/machines/`
        let borgYAML = """
        source_directories:
          - ~/.local/share/Anki2
          - ~/.config/anki
        repositories:
          - path: /var/backups/vmm/borg
            label: local
        exclude_patterns:
          - '*.tmp'
          - '*/Cache/*'
        exclude_caches: true
        keep_daily: 10
        sqlite_databases:
          - name: anki-collection
            path: /home/debian/.local/share/Anki2/User 1/collection.anki2
        """

        let ankiDisk = tmpDir.appendingPathComponent("machines/My Debian Anki/disk.img")
        let sandboxDisk = tmpDir.appendingPathComponent("machines/research-sandbox/disk.img")
        let vaultDisk = tmpDir.appendingPathComponent("machines/vaultwarden-local/disk.img")
        let cleanDisk = tmpDir.appendingPathComponent("machines/debian-clean/disk.img")

        try writeExt4DiskWithBorgmatic(at: ankiDisk, gib: 16, borgmaticYAML: borgYAML)
        try writeExt4DiskWithBorgmatic(at: sandboxDisk, gib: 32, borgmaticYAML: borgYAML)
        try writeExt4DiskWithBorgmatic(at: vaultDisk, gib: 16, borgmaticYAML: "")
        try writeExt4DiskWithBorgmatic(at: cleanDisk, gib: 8, borgmaticYAML: "")

        // Hardware configs & Delete Protection
        _ = Worker.setDeleteProtected(disk: ankiDisk, protected: true)
        _ = GuestHardware.save(beside: ankiDisk, cpu: 4, memoryGB: 4)
        _ = GuestHardware.save(beside: sandboxDisk, cpu: 4, memoryGB: 8)

        // Seed Borg tool versions + realistic encrypted snapshots on `My Debian Anki`
        let ankiVMDir = ankiDisk.deletingLastPathComponent()
        let nowSec = UInt64(Date().timeIntervalSince1970)
        let toolVersionsJSON = """
        {"borg":"1.4.0","borgLatest":"1.4.0","borgmatic":"1.9.14","borgmaticLatest":"1.9.14"}
        """
        let pypiCacheJSON = """
        {"fetchedAtEpochSec":\(nowSec),"borg_latest":"1.4.0","borgmatic_latest":"1.9.14"}
        """
        let snapshotsCacheJSON = """
        {
          "repoBytes": 23841792,
          "snapshots": [
            {
              "id": "anki-2026-12-18T09:40:12",
              "vm": "My Debian Anki",
              "app": "Anki",
              "createdAtEpochSec": \(nowSec - 7_200),
              "paths": ["~/.local/share/Anki2", "~/.config/anki"],
              "archive": "anki-2026-12-18T09:40:12",
              "bytes": 4412928,
              "addedBytes": 4412928,
              "logicalBytes": 186420224,
              "sha256": "9f84c2e1b30a",
              "fileCount": 1842,
              "reusedFiles": 1814,
              "changedFiles": 28,
              "sqliteCount": 1,
              "durationMs": 640,
              "format": "borg-v1"
            },
            {
              "id": "anki-2026-12-17T21:15:04",
              "vm": "My Debian Anki",
              "app": "Anki",
              "createdAtEpochSec": \(nowSec - 52_000),
              "paths": ["~/.local/share/Anki2", "~/.config/anki"],
              "archive": "anki-2026-12-17T21:15:04",
              "bytes": 3891200,
              "addedBytes": 3891200,
              "logicalBytes": 184910000,
              "sha256": "4b19d802a7c1",
              "fileCount": 1820,
              "reusedFiles": 1799,
              "changedFiles": 21,
              "sqliteCount": 1,
              "durationMs": 590,
              "format": "borg-v1"
            },
            {
              "id": "anki-2026-12-15T18:30:49",
              "vm": "My Debian Anki",
              "app": "Anki",
              "createdAtEpochSec": \(nowSec - 228_000),
              "paths": ["~/.local/share/Anki2", "~/.config/anki"],
              "archive": "anki-2026-12-15T18:30:49",
              "bytes": 15537664,
              "addedBytes": 15537664,
              "logicalBytes": 181200000,
              "sha256": "7c02e51fa833",
              "fileCount": 1794,
              "reusedFiles": 0,
              "changedFiles": 1794,
              "sqliteCount": 1,
              "durationMs": 1120,
              "format": "borg-v1"
            }
          ]
        }
        """
        try Data(toolVersionsJSON.utf8).write(to: ankiVMDir.appendingPathComponent(".backup-tool-versions.json"))
        try Data(pypiCacheJSON.utf8).write(to: ankiVMDir.appendingPathComponent(".pypi-latest.json"))
        try Data(snapshotsCacheJSON.utf8).write(to: ankiVMDir.appendingPathComponent("backup-snapshots.json"))

        // Seed APFS Checkpoints on both `My Debian Anki` and `research-sandbox`
        _ = Worker.checkpoints(disk: ankiDisk, op: "create", name: "Fresh XFCE + Noto CJK fonts")
        _ = Worker.checkpoints(disk: ankiDisk, op: "create", name: "Clean Kaishi 1.5k deck import")
        _ = Worker.checkpoints(disk: ankiDisk, op: "create", name: "Before Anki 26.09.5 upgrade")

        _ = Worker.checkpoints(disk: sandboxDisk, op: "create", name: "Fresh Debian 13 baseline")
        _ = Worker.checkpoints(disk: sandboxDisk, op: "create", name: "Zola 0.23 + Python 3.13 env")
        _ = Worker.checkpoints(disk: sandboxDisk, op: "create", name: "Before apt dist-upgrade")

        // Seed Port Forwards on `My Debian Anki` and `research-sandbox`
        _ = Worker.savePorts(
            disk: ankiDisk,
            items: [
                PortForwardItem(hostPort: 8765, guestPort: 8765, label: "AnkiConnect", enabled: true),
            ],
            checkHost: false
        )
        _ = Worker.savePorts(
            disk: sandboxDisk,
            items: [
                PortForwardItem(hostPort: 1111, guestPort: 1111, label: "Zola preview", enabled: true),
                PortForwardItem(hostPort: 5173, guestPort: 5173, label: "Vite dev", enabled: true),
                PortForwardItem(hostPort: 5432, guestPort: 5432, label: "Postgres", enabled: true),
            ],
            checkHost: false
        )

        // Seed VirtioFS Shared Folders on `research-sandbox` (using real existing workspace directories so Rust validation succeeds!)
        let (savedShares, sharesErr) = Worker.saveShares(disk: sandboxDisk, items: [
            SharedFolderItem(hostPath: root.appendingPathComponent("site").path, guestPath: "/mnt/site", readOnly: true, enabled: true),
            SharedFolderItem(hostPath: root.appendingPathComponent("docs").path, guestPath: "/mnt/docs", readOnly: true, enabled: true),
            SharedFolderItem(hostPath: root.appendingPathComponent("scripts").path, guestPath: "/mnt/scripts", readOnly: false, enabled: true),
        ])
        if let sharesErr {
            throw GalleryFailure("saveShares failed: \(sharesErr)")
        }
        log("Seeded \(savedShares.count) shared folders")

        // Seed `vmm-memory` (`SOUL.md`, `MEMORY.md`, `skills/upgrade-anki.md`) on `My Debian Anki`
        let soulMarkdown = """
        # SOUL.md — My Debian Anki

        - Keep Anki's live SQLite database (`collection.anki2`) on native guest `ext4`.
        - Never move live SQLite WAL files onto a `VirtioFS` shared mount.
        - Always run `virtual_machine_backup(action: "create")` before upgrading Anki or importing `.apkg` decks.
        - Prefer `virtual_machine_gui` AT-SPI2 semantic roles (`push button`, `Decks`, `Good`) over pixel coordinates.
        """
        let memoryMarkdown = """
        # MEMORY.md — Environment Notes

        - OS: Debian GNU/Linux 13 (Trixie) · XFCE 4.20 + AT-SPI2 enabled
        - App: Official Anki 26.09.5 (`/usr/local/bin/anki`) + `mpv` + `fonts-noto-cjk`
        - Deck: Kaishi 1.5k Japanese Core Vocabulary (`User 1`)
        - Backups: Borg 1.4.0 (`repokey`) -> `/var/backups/vmm/borg` (keep 10)
        """
        _ = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: ankiDisk.path,
            args: ["write", "--vm", ankiDisk.path, "--target", "soul", "--mode", "replace"],
            stdin: soulMarkdown
        )
        _ = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: ankiDisk.path,
            args: ["write", "--vm", ankiDisk.path, "--target", "memory", "--mode", "replace"],
            stdin: memoryMarkdown
        )
        _ = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: ankiDisk.path,
            args: ["write", "--vm", ankiDisk.path, "--target", "skill", "--name", "upgrade-anki", "--mode", "replace"],
            stdin: "# Upgrade Anki Safely\n1. Create Borg backup\n2. Take APFS checkpoint\n3. Run install.sh\n"
        )

        // 4. Helper to build a fresh isolated LibraryModel per render so `VZVirtualMachineView` is never reparented across windows
        let ansiTranscript = [
            "\u{1b}[1;32mdebian@sandbox\u{1b}[0m:\u{1b}[1;34m~/site\u{1b}[0m$ uname -srm",
            "Linux 6.12.6-arm64 aarch64",
            "\u{1b}[1;32mdebian@sandbox\u{1b}[0m:\u{1b}[1;34m~/site\u{1b}[0m$ df -h / /mnt/site",
            "Filesystem     Size  Used Avail Use%",
            "/dev/vda1       32G  3.8G   27G  13%",
            "vmmshares      926G  412G  514G  45%",
            "\u{1b}[1;32mdebian@sandbox\u{1b}[0m:\u{1b}[1;34m~/site\u{1b}[0m$ pytest -q",
            "\u{1b}[32m........................         [100%]\u{1b}[0m",
            "\u{1b}[1;32m24 passed\u{1b}[0m in 0.41s",
            "\u{1b}[1;32mdebian@sandbox\u{1b}[0m:\u{1b}[1;34m~/site\u{1b}[0m$ curl -I 127.0.0.1:1111",
            "HTTP/1.1 200 OK",
            "\u{1b}[1;32mdebian@sandbox\u{1b}[0m:\u{1b}[1;34m~/site\u{1b}[0m$ \u{1b}[7m \u{1b}[0m",
        ].joined(separator: "\r\n")

        // Exact 3-pane geometry where Guest Canvas = 960 x 600 (exact 16:10, zero black bars!)
        // 216 (LeftSidebar) + 1 + 960 (GuestCanvas) + 1 + 362 (RightInspector) = 1540
        // 50 (TopBar) + 1 + 600 (GuestCanvas) = 651
        let workspaceSize = CGSize(width: 1540, height: 651)
        var retainedLibraries: [LibraryModel] = []

        func renderWorkspacePair(
            slug: String,
            ankiIsActive: Bool,
            tool: MachineSideTool,
            prepareTabs: ((MachineSideTabs) -> Void)? = nil
        ) throws {
            for isDark in [false, true] {
                let lib = LibraryModel()
                retainedLibraries.append(lib)
                lib.snapshotReady = true
                lib.refresh()

                guard let ankiM = lib.machines.first(where: { $0.name == "My Debian Anki" }),
                      let sandboxM = lib.machines.first(where: { $0.name == "research-sandbox" }) else {
                    throw GalleryFailure("Expected seeded machines in LibraryModel")
                }

                let activeM = ankiIsActive ? ankiM : sandboxM
                let ankiSess = lib.session(for: ankiM.disk)
                let sbSess = lib.session(for: sandboxM.disk)
                if ankiIsActive {
                    ankiSess.stopped = false
                    ankiSess.paused = false
                    ankiSess.pausePreview = ankiDesktop
                    sbSess.stopped = true
                    sbSess.paused = true
                    sbSess.pausePreview = devDesktop
                } else {
                    sbSess.stopped = false
                    sbSess.paused = false
                    sbSess.pausePreview = devDesktop
                    ankiSess.stopped = true
                    ankiSess.paused = true
                    ankiSess.pausePreview = ankiDesktop
                }

                let tabs = lib.sideTabs(for: activeM.disk)
                if tool == .shell {
                    let sh = tabs.ensureTerminalSession()
                    sh.terminal.resize(cols: 42, rows: 28)
                    sh.terminal.feed(ansiTranscript)
                }
                if tool == .backups {
                    tabs.backupStore.attach(disk: activeM.disk)
                    let dl = Date().addingTimeInterval(3.0)
                    while tabs.backupStore.state == nil && Date() < dl {
                        pumpRunLoop(0.03)
                    }
                }
                tabs.selectTool(tool)
                prepareTabs?(tabs)

                lib.selected = activeM.disk
                let winTabs = BrowserWindowTabs(
                    isPrimary: true,
                    initialMachineKey: activeM.key,
                    guestSlot: GuestSlot(lib.session(for: activeM.disk)),
                    sideTabsSlot: SideTabsSlot(tabs)
                )
                var panelState = MachineSidePanelState()
                panelState.isPresented = true
                panelState.width = 362

                let view = WorkspaceWindowFrame(dark: isDark) {
                    BrowserWindowContent(
                        library: lib,
                        windowTabs: winTabs,
                        panel: .constant(panelState)
                    )
                }
                let rep = try rasterizeView(view, pointSize: workspaceSize, scale: 2.0, dark: isDark)
                let suffix = isDark ? "dark" : "light"
                try writePNG(rep, to: outDir.appendingPathComponent("\(slug)-\(suffix).png"))
            }
        }

        let probeLib = LibraryModel()
        probeLib.refresh()
        guard let ankiMachine = probeLib.machines.first(where: { $0.name == "My Debian Anki" }),
              let sandboxMachine = probeLib.machines.first(where: { $0.name == "research-sandbox" }) else {
            throw GalleryFailure("Expected seeded machines in probeLib")
        }

        // --- SHOT 00: Standalone Anki Window for Interactive AT-SPI2 Playground (`docs/assets/app-window-anki.png`) ---
        do {
            let lib = LibraryModel()
            retainedLibraries.append(lib)
            lib.snapshotReady = true
            lib.refresh()
            if let ankiM = lib.machines.first(where: { $0.name == "My Debian Anki" }) {
                let ankiSess = lib.session(for: ankiM.disk)
                ankiSess.stopped = false
                ankiSess.paused = false
                ankiSess.pausePreview = ankiDesktop

                let tabs = lib.sideTabs(for: ankiM.disk)
                lib.selected = ankiM.disk
                let winTabs = BrowserWindowTabs(
                    isPrimary: true,
                    initialMachineKey: ankiM.key,
                    guestSlot: GuestSlot(ankiSess),
                    sideTabsSlot: SideTabsSlot(tabs)
                )
                var panelState = MachineSidePanelState()
                panelState.isPresented = false

                let view = WorkspaceWindowFrame(dark: false) {
                    BrowserWindowContent(
                        library: lib,
                        windowTabs: winTabs,
                        panel: .constant(panelState),
                        initialSidebarOpen: false
                    )
                }
                // Exact 984x664 @ 2x = 1968x1328 (50pt top bar + 984x614 guest framebuffer, zero pillarboxes)
                let rep = try rasterizeView(view, pointSize: CGSize(width: 984, height: 664), scale: 2.0, dark: false)
                try writePNG(rep, to: root.appendingPathComponent("docs/assets/app-window-anki.png"))
            }
        }

        // --- SHOT 01 (AND HOMEPAGE HERO): 3-Pane Liquid Glass Workspace (Anki + Checkpoints) ---
        try renderWorkspacePair(
            slug: "01-workspace-overview",
            ankiIsActive: true,
            tool: .checkpoints
        )

        // --- SHOT 02: Built-In Rust VT100 SSH Terminal (`⌥⌘1`) ---
        try renderWorkspacePair(
            slug: "02-ssh-terminal",
            ankiIsActive: false,
            tool: .shell
        )

        // --- SHOT 03: SQLite-Safe Encrypted Borg Backups (`⌥⌘2`) ---
        try renderWorkspacePair(
            slug: "03-borg-backups",
            ankiIsActive: true,
            tool: .backups
        )

        // --- SHOT 04: Dual Close-Up — Backups `History` & `Configure` (SQLite + Borgmatic Rules) ---
        let backupsDualSize = CGSize(width: 820, height: 604)
        for isDark in [false, true] {
            let leftTabs = MachineSideTabs(disk: ankiMachine.disk, initialTool: .backups)
            leftTabs.backupStore.attach(disk: ankiMachine.disk)
            let rightStore = BackupChannelStore()
            rightStore.attach(disk: ankiMachine.disk)
            let waitUntil = Date().addingTimeInterval(3.0)
            while (leftTabs.backupStore.state == nil || rightStore.state == nil) && Date() < waitUntil {
                pumpRunLoop(0.03)
            }

            var shown = MachineSidePanelState()
            shown.isPresented = true
            let leftCard = TitledUtilityWindow(title: "Backups — History", dark: isDark, showTitlebar: false) {
                MachineSidePanel(
                    disk: ankiMachine.disk,
                    running: true,
                    paused: false,
                    sshReady: true,
                    tabsSlot: SideTabsSlot(leftTabs),
                    panel: .constant(shown)
                )
            }
            .frame(width: 360, height: 548)

            rightStore.status = "__gallery_configure__"
            let rightBackupsView = MachineBackupsView(
                disk: ankiMachine.disk,
                running: true,
                paused: false,
                transitioning: false,
                sshReady: true,
                store: rightStore
            )

            let rightCard = TitledUtilityWindow(title: "Backups — Configure", dark: isDark, showTitlebar: false) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        HStack(spacing: 5) {
                            Image(systemName: "archivebox")
                                .font(.system(size: 12, weight: .medium))
                            Text("Backups")
                                .font(.system(size: 12.5, weight: .semibold))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .vmmGlassCapsule(interactive: false)
                        Spacer()
                        Toggle("", isOn: .constant(true))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    Divider()
                    rightBackupsView
                }
            }
            .frame(width: 360, height: 548)

            let dualView = DualShowcaseStage(dark: isDark) {
                HStack(spacing: 24) {
                    leftCard
                    rightCard
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            let rep = try rasterizeView(dualView, pointSize: backupsDualSize, scale: 2.0, dark: isDark)
            try writePNG(rep, to: outDir.appendingPathComponent("04-backups-configure-\(isDark ? "dark" : "light").png"))
            leftTabs.disconnectAll()
            rightStore.disconnect()
        }

        // --- SHOT 05: ~10ms Zero-Copy APFS Checkpoints (`⌥⌘3`, Row-1 `+` Composer Open) ---
        try renderWorkspacePair(
            slug: "05-apfs-checkpoints",
            ankiIsActive: false,
            tool: .checkpoints,
            prepareTabs: { $0.addingCheckpoint = true }
        )

        // --- SHOT 06: Persisted SSH Port Forwards (`⌥⌘5`) ---
        try renderWorkspacePair(
            slug: "06-port-forwards",
            ankiIsActive: false,
            tool: .ports
        )

        // --- SHOT 07: Zero-Reboot Live VirtioFS Shared Folders (`⌥⌘6`, Row-1 `+` Composer Open) ---
        try renderWorkspacePair(
            slug: "07-shared-folders",
            ankiIsActive: false,
            tool: .shares,
            prepareTabs: { $0.addingShare = true }
        )

        // --- SHOT 08: Per-VM Agent Memory (`SOUL.md` & `MEMORY.md`, `⌥⌘7`) ---
        try renderWorkspacePair(
            slug: "08-agent-memory",
            ankiIsActive: true,
            tool: .memory,
            prepareTabs: { $0.memorySelectedTab = .soul }
        )

        // --- SHOT 09: Dual Close-Up — One-Click Debian Updates (`⌥⌘4`) & Virtual Hardware (`⌥⌘8`) ---
        let hwDualSize = CGSize(width: 820, height: 548)
        for isDark in [false, true] {
            let updatesTabs = MachineSideTabs(disk: sandboxMachine.disk, initialTool: .updates)
            let settingsTabs = MachineSideTabs(disk: sandboxMachine.disk, initialTool: .settings)
            var shown = MachineSidePanelState()
            shown.isPresented = true

            let dualView = DualShowcaseStage(dark: isDark) {
                HStack(spacing: 24) {
                    TitledUtilityWindow(title: "Updates", dark: isDark, showTitlebar: false) {
                        MachineSidePanel(
                            disk: sandboxMachine.disk,
                            running: true,
                            paused: false,
                            ip: "192.168.64.4",
                            sshReady: true,
                            tabsSlot: SideTabsSlot(updatesTabs),
                            panel: .constant(shown)
                        )
                    }
                    .frame(width: 360, height: 492)

                    TitledUtilityWindow(title: "Settings", dark: isDark, showTitlebar: false) {
                        MachineSidePanel(
                            disk: sandboxMachine.disk,
                            running: false,
                            paused: false,
                            tabsSlot: SideTabsSlot(settingsTabs),
                            panel: .constant(shown)
                        )
                    }
                    .frame(width: 360, height: 492)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            let rep = try rasterizeView(dualView, pointSize: hwDualSize, scale: 2.0, dark: isDark)
            try writePNG(rep, to: outDir.appendingPathComponent("09-updates-and-hardware-\(isDark ? "dark" : "light").png"))
            updatesTabs.disconnectAll()
            settingsTabs.disconnectAll()
        }

        // --- SHOT 10: Dual Close-Up — 2-Column `Settings` Window (`⌘,`, `Port Forwards` + `Plugins`) & `Set Up Debian 13` OpenPGP Checklist ---
        let setupDualSize = CGSize(width: 1080, height: 520)
        let wizard = Wizard()
        wizard.autoBootVM = false
        let wizardEvents = [
            #"{"event":"step","step":"key","state":"done"}"#,
            #"{"event":"step","step":"sums","state":"done"}"#,
            #"{"event":"step","step":"sign","state":"done"}"#,
            #"{"event":"step","step":"check","state":"done"}"#,
            #"{"event":"step","step":"download","state":"now"}"#,
            #"{"event":"progress","step":"download","received":654311424,"total":1027604480}"#,
        ].joined(separator: "\n") + "\n"
        wizard.consume(Data(wizardEvents.utf8))
        wizard.phase = .downloading

        for isDark in [false, true] {
            let settingsLib = LibraryModel()
            retainedLibraries.append(settingsLib)
            settingsLib.snapshotReady = true
            settingsLib.refresh()
            if let ankiM = settingsLib.machines.first(where: { $0.name == "My Debian Anki" }) {
                let s = settingsLib.session(for: ankiM.disk)
                s.stopped = false
                s.paused = false
            }
            if let sbM = settingsLib.machines.first(where: { $0.name == "research-sandbox" }) {
                let s = settingsLib.session(for: sbM.disk)
                s.stopped = false
                s.paused = false
            }

            let settingsCard = ZStack(alignment: .topLeading) {
                AppSettingsView(library: settingsLib, initialTab: .ports)
                    .background(Color(nsColor: .windowBackgroundColor))

                MacTrafficLights()
                    .padding(.leading, 14)
                    .padding(.top, 16)
                    .allowsHitTesting(false)
            }
            .frame(width: 560, height: 456)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.13), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(isDark ? 0.42 : 0.12), radius: 18, x: 0, y: 8)

            let dualView = DualShowcaseStage(dark: isDark) {
                HStack(alignment: .center, spacing: 24) {
                    settingsCard

                    TitledUtilityWindow(title: "Set Up Debian 13", dark: isDark, showTitlebar: true) {
                        QuickStartChecklistView(wizard: wizard, compactWindow: true)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                    .frame(width: WindowMetrics.splashWidth, height: 326)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            let rep = try rasterizeView(dualView, pointSize: setupDualSize, scale: 2.0, dark: isDark)
            try writePNG(rep, to: outDir.appendingPathComponent("10-plugins-and-setup-\(isDark ? "dark" : "light").png"))
        }

        _ = retainedLibraries.count
    }
}
