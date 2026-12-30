import AppKit
import Foundation
import SwiftUI

/// Renders a SwiftUI view deterministically to a 1x sRGB RGBA bitmap using AppKit's `cacheDisplay`,
/// which preserves SwiftUI Text and controls off-screen.
@MainActor
private func renderSnapshot<V: View>(_ view: V, size: CGSize) throws -> NSBitmapImageRep {
    let wrapped = view
        .frame(width: size.width, height: size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, .light)
        .transaction { $0.animation = nil }

    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.appearance = NSAppearance(named: .aqua)
    window.backgroundColor = .windowBackgroundColor
    let host = NSHostingView(rootView: wrapped)
    host.appearance = NSAppearance(named: .aqua)
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    host.layoutSubtreeIfNeeded()

    guard let cached = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        throw SnapshotError("Could not allocate bitmapImageRepForCachingDisplay")
    }
    host.cacheDisplay(in: host.bounds, to: cached)

    let width = Int(size.width.rounded())
    let height = Int(size.height.rounded())
    guard let normalized = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: width * 4,
        bitsPerPixel: 32
    ) else {
        throw SnapshotError("Could not allocate normalized bitmap")
    }
    normalized.size = NSSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let ctx = NSGraphicsContext(bitmapImageRep: normalized) else {
        throw SnapshotError("Could not create NSGraphicsContext")
    }
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    let sourceImage = NSImage(size: size)
    sourceImage.addRepresentation(cached)
    sourceImage.draw(
        in: NSRect(x: 0, y: 0, width: width, height: height),
        from: .zero,
        operation: .copy,
        fraction: 1.0
    )
    window.orderOut(nil)
    return normalized
}

private struct SnapshotError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func pngBytes(for bitmap: NSBitmapImageRep) throws -> Data {
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw SnapshotError("Could not encode PNG")
    }
    return data
}

private func decodePNG(at url: URL) throws -> NSBitmapImageRep {
    let data = try Data(contentsOf: url)
    guard let image = NSImage(data: data),
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        throw SnapshotError("Could not decode PNG at \(url.path)")
    }
    let width = cg.width
    let height = cg.height
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: width * 4,
        bitsPerPixel: 32
    ) else {
        throw SnapshotError("Could not allocate reference bitmap")
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw SnapshotError("Could not create reference context")
    }
    NSGraphicsContext.current = ctx
    ctx.cgContext.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
    return rep
}

private struct DiffResult {
    let matched: Bool
    let mismatchedPixels: Int
    let totalPixels: Int
    let diffBitmap: NSBitmapImageRep?
}

private func compare(_ actual: NSBitmapImageRep, against expected: NSBitmapImageRep) -> DiffResult {
    guard actual.pixelsWide == expected.pixelsWide,
          actual.pixelsHigh == expected.pixelsHigh,
          let aData = actual.bitmapData,
          let eData = expected.bitmapData else {
        return DiffResult(matched: false, mismatchedPixels: -1, totalPixels: actual.pixelsWide * actual.pixelsHigh, diffBitmap: nil)
    }

    let width = actual.pixelsWide
    let height = actual.pixelsHigh
    let total = width * height
    let channelTolerance = 3
    var mismatched = 0

    let diffRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: width * 4,
        bitsPerPixel: 32
    )
    let dData = diffRep?.bitmapData

    for y in 0..<height {
        let aRow = y * actual.bytesPerRow
        let eRow = y * expected.bytesPerRow
        let dRow = y * (diffRep?.bytesPerRow ?? 0)
        for x in 0..<width {
            let aOff = aRow + x * 4
            let eOff = eRow + x * 4
            let dr = abs(Int(aData[aOff]) - Int(eData[eOff]))
            let dg = abs(Int(aData[aOff + 1]) - Int(eData[eOff + 1]))
            let db = abs(Int(aData[aOff + 2]) - Int(eData[eOff + 2]))
            let da = abs(Int(aData[aOff + 3]) - Int(eData[eOff + 3]))
            let differs = max(max(dr, dg), max(db, da)) > channelTolerance
            if differs {
                mismatched += 1
                if let dData {
                    let dOff = dRow + x * 4
                    dData[dOff] = 255
                    dData[dOff + 1] = 0
                    dData[dOff + 2] = 90
                    dData[dOff + 3] = 255
                }
            } else if let dData {
                let dOff = dRow + x * 4
                dData[dOff] = UInt8(Int(aData[aOff]) / 3)
                dData[dOff + 1] = UInt8(Int(aData[aOff + 1]) / 3)
                dData[dOff + 2] = UInt8(Int(aData[aOff + 2]) / 3)
                dData[dOff + 3] = 255
            }
        }
    }

    let ratio = Double(mismatched) / Double(max(1, total))
    return DiffResult(matched: ratio <= 0.001, mismatchedPixels: mismatched, totalPixels: total, diffBitmap: diffRep)
}

@MainActor
private func verifySnapshot<V: View>(
    name: String,
    size: CGSize,
    record: Bool,
    snapshotDir: URL,
    diffDir: URL,
    view: () -> V
) throws {
    let actual = try renderSnapshot(view(), size: size)
    let goldenURL = snapshotDir.appendingPathComponent("\(name).png")

    if record {
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try pngBytes(for: actual).write(to: goldenURL)
        print("RECORDED \(name).png (\(actual.pixelsWide)x\(actual.pixelsHigh))")
        return
    }

    guard FileManager.default.fileExists(atPath: goldenURL.path) else {
        throw SnapshotError("Missing golden snapshot \(goldenURL.path). Run ./scripts/test-ui-snapshots.sh --record after approving the UI.")
    }

    let expected = try decodePNG(at: goldenURL)
    let result = compare(actual, against: expected)
    if !result.matched {
        try FileManager.default.createDirectory(at: diffDir, withIntermediateDirectories: true)
        let actualURL = diffDir.appendingPathComponent("\(name)_actual.png")
        try pngBytes(for: actual).write(to: actualURL)
        if let diff = result.diffBitmap {
            let diffURL = diffDir.appendingPathComponent("\(name)_diff.png")
            try pngBytes(for: diff).write(to: diffURL)
        }
        throw SnapshotError(
            "UI snapshot mismatch for \(name): \(result.mismatchedPixels)/\(result.totalPixels) pixels changed. "
            + "Inspect \(actualURL.path) or update docs/ui-spec.md and re-record if intentional."
        )
    }
    print("PASS \(name)")
}

@main
enum UISnapshotTests {
    @MainActor
    static func main() {
        // Always isolate VMM_DIR so snapshots can never touch the user's real VMs.
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vmm-ui-snapshots-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("Failed to create isolated temp dir: \(error)\n".utf8))
            Foundation.exit(1)
        }
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        setenv("VMM_DIR", tmpDir.path, 1)

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let args = Set(CommandLine.arguments.dropFirst())
        let record = args.contains("--record") || ProcessInfo.processInfo.environment["RECORD_SNAPSHOTS"] == "1"
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let snapshotDir = root.appendingPathComponent("tests/__Snapshots__", isDirectory: true)
        let diffDir = URL(fileURLWithPath: "/tmp/vmm-snapshot-diffs", isDirectory: true)

        do {
            try verifySnapshot(
                name: "machine_settings_stopped",
                size: CGSize(width: 360, height: 420),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                MachineSettings(disk: "", running: false, paused: false)
            }

            try verifySnapshot(
                name: "machine_settings_running",
                size: CGSize(width: 360, height: 420),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                MachineSettings(disk: "", running: true, paused: false)
            }

            try verifySnapshot(
                name: "side_panel_backups",
                size: CGSize(width: 360, height: 640),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                let fakeDisk = tmpDir.appendingPathComponent("snapshot-vm.img").path
                let tabs = MachineSideTabs(disk: fakeDisk, initialTool: .backups)
                let slot = SideTabsSlot(tabs)
                var panelState = MachineSidePanelState()
                panelState.isPresented = true
                return MachineSidePanel(
                    disk: fakeDisk,
                    running: false,
                    paused: false,
                    tabsSlot: slot,
                    panel: .constant(panelState)
                )
            }

            try verifySnapshot(
                name: "machine_updates_overview",
                size: CGSize(width: 360, height: 420),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                let slot = AptSlot(AptRunnerStore(disk: ""))
                return MachineUpdatesView(
                    disk: "",
                    running: false,
                    paused: false,
                    transitioning: false,
                    slot: slot
                )
            }

            try verifySnapshot(
                name: "side_panel_checkpoints",
                size: CGSize(width: 340, height: 420),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                let fakeDisk = tmpDir.appendingPathComponent("snapshot-vm.img").path
                let tabs = MachineSideTabs(disk: fakeDisk, initialTool: .checkpoints)
                let slot = SideTabsSlot(tabs)
                var panelState = MachineSidePanelState()
                panelState.isPresented = true
                return MachineSidePanel(
                    disk: fakeDisk,
                    running: false,
                    paused: false,
                    tabsSlot: slot,
                    panel: .constant(panelState)
                )
            }

            try verifySnapshot(
                name: "side_panel_ports",
                size: CGSize(width: 340, height: 420),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                let fakeDisk = tmpDir.appendingPathComponent("snapshot-vm.img").path
                let tabs = MachineSideTabs(disk: fakeDisk, initialTool: .ports)
                let slot = SideTabsSlot(tabs)
                var panelState = MachineSidePanelState()
                panelState.isPresented = true
                return MachineSidePanel(
                    disk: fakeDisk,
                    running: false,
                    paused: false,
                    tabsSlot: slot,
                    panel: .constant(panelState)
                )
            }

            try verifySnapshot(
                name: "app_settings_ports",
                size: CGSize(width: 600, height: 468),
                record: record,
                snapshotDir: snapshotDir,
                diffDir: diffDir
            ) {
                let lib = LibraryModel()
                return AppSettingsView(library: lib, initialTab: .ports)
            }

            print("UI_SNAPSHOT_TESTS_OK")
        } catch {
            FileHandle.standardError.write(Data("UI snapshot test failed: \(error)\n".utf8))
            Foundation.exit(1)
        }
    }
}
