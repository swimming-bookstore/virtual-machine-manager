import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit
import SwiftUI

// Launches the REAL `virtual-machine-manager.app` executable in an isolated `/tmp` `VMM_DIR`,
// creates & boots `"My Debian Anki"`, installs Anki 26.09.5 + Kaishi 1.5k Japanese deck inside Debian 13,
// reveals the first Japanese vocabulary card (`わたし / 私 — I (polite, general)`), and captures
// real edge-to-edge 2x Retina window screenshots via Apple's ScreenCaptureKit.

private func log(_ msg: String) {
    print("[ANKI-SHOT] \(msg)")
    fflush(stdout)
}

@discardableResult
private func mcpCall(
    workerPath: String,
    vmmDir: String,
    tool: String,
    args: [String: Any]
) throws -> [String: Any] {
    let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": [
            "name": tool,
            "arguments": args,
        ],
    ]
    var line = try JSONSerialization.data(withJSONObject: payload)
    line.append(0x0A)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: workerPath)
    p.arguments = ["mcp"]
    var env = ProcessInfo.processInfo.environment
    env["VMM_DIR"] = vmmDir
    p.environment = env

    let inPipe = Pipe()
    let outPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = FileHandle.nullDevice
    try p.run()
    inPipe.fileHandleForWriting.write(line)
    inPipe.fileHandleForWriting.closeFile()
    p.waitUntilExit()

    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    let rawText = String(decoding: data, as: UTF8.self)
    for jsonLine in rawText.split(separator: "\n") {
        if let obj = (try? JSONSerialization.jsonObject(with: Data(jsonLine.utf8))) as? [String: Any] {
            return obj
        }
    }
    return [:]
}

@discardableResult
private func mcpGui(workerPath: String, vmmDir: String, args: [String: Any]) throws -> [String: Any] {
    var full = args
    full["vm"] = "My Debian Anki"
    return try mcpCall(workerPath: workerPath, vmmDir: vmmDir, tool: "virtual_machine_gui", args: full)
}

private func axAttr(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var val: AnyObject?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success ? val : nil
}

private func axString(_ el: AXUIElement, _ attr: String) -> String {
    axAttr(el, attr) as? String ?? ""
}

private func findAllAX(
    in root: AXUIElement,
    depth: Int = 0,
    maxDepth: Int = 12,
    matching: (AXUIElement) -> Bool,
    into out: inout [AXUIElement]
) {
    if depth > maxDepth { return }
    if matching(root) { out.append(root) }
    if let children = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children {
            findAllAX(in: child, depth: depth + 1, maxDepth: maxDepth, matching: matching, into: &out)
        }
    }
}

private func mainAXWindow(pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    guard let windows = axAttr(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    return windows.first
}

@discardableResult
private func pressWindowButton(pid: pid_t, exactOrContains needleRaw: String) -> Bool {
    guard let win = mainAXWindow(pid: pid) else { return false }
    var hits: [AXUIElement] = []
    let needle = needleRaw.lowercased()
    findAllAX(in: win, maxDepth: 12, matching: { el in
        let role = axString(el, kAXRoleAttribute)
        guard role == (kAXButtonRole as String) || role == "AXRadioButton" else { return false }
        let help = axString(el, kAXHelpAttribute).lowercased()
        let desc = axString(el, kAXDescriptionAttribute).lowercased()
        let title = axString(el, kAXTitleAttribute).lowercased()
        // Exclude "Close My Debian Anki" close button when clicking the tab itself!
        if desc.hasPrefix("close ") || help == "close tab" { return false }
        return help == needle || desc == needle || title == needle
            || help.contains(needle) || desc.contains(needle) || title.contains(needle)
    }, into: &hits)

    for el in hits {
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
            log("Pressed button matching '\(needleRaw)'")
            return true
        }
    }
    log("Button matching '\(needleRaw)' not found")
    return false
}

private func resizeMainWindow(pid: pid_t, width: CGFloat, height: CGFloat) {
    guard let win = mainAXWindow(pid: pid) else { return }
    var pos = CGPoint(x: 80, y: 70)
    if let pVal = AXValueCreate(.cgPoint, &pos) {
        _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pVal)
    }
    var sz = CGSize(width: width, height: height)
    if let val = AXValueCreate(.cgSize, &sz) {
        _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, val)
    }
}

private func capturePIDWindow(pid: pid_t) async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let candidates = content.windows.filter {
        $0.owningApplication?.processID == pid && $0.frame.width > 400 && $0.frame.height > 300
    }
    guard let scWin = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
        throw NSError(domain: "AnkiShot", code: 10, userInfo: [NSLocalizedDescriptionKey: "No visible SCWindow for pid \(pid)"])
    }
    let filter = SCContentFilter(desktopIndependentWindow: scWin)
    let cfg = SCStreamConfiguration()
    cfg.width = Int((scWin.frame.width * 2.0).rounded())
    cfg.height = Int((scWin.frame.height * 2.0).rounded())
    cfg.scalesToFit = true
    cfg.showsCursor = false
    if #available(macOS 14.2, *) {
        cfg.includeChildWindows = true
    }
    cfg.ignoreShadowsSingleWindow = true
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}

@MainActor
private func renderOffscreenViewToPNG<V: View>(
    _ view: V,
    pointSize: CGSize,
    scale: CGFloat,
    dark: Bool,
    to url: URL
) throws {
    let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
    let wrapped = view
        .frame(width: pointSize.width, height: pointSize.height)
        .environment(\.colorScheme, dark ? .dark : .light)
        .transaction { $0.animation = nil }

    let win = NSWindow(
        contentRect: NSRect(origin: .zero, size: pointSize),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.appearance = NSAppearance(named: appearanceName)
    let host = NSHostingView(rootView: wrapped)
    host.appearance = NSAppearance(named: appearanceName)
    host.frame = NSRect(origin: .zero, size: pointSize)
    win.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        throw NSError(domain: "AnkiShot", code: 20, userInfo: nil)
    }
    rep.size = pointSize
    host.cacheDisplay(in: host.bounds, to: rep)
    win.orderOut(nil)

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "AnkiShot", code: 21, userInfo: nil)
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: url)
    log("Wrote \(url.path) (\(pixelW)x\(pixelH))")
}

@MainActor
private func saveStagedWindowPNG(rawWindow: CGImage, isDark: Bool, to url: URL) throws {
    let winPtW = CGFloat(rawWindow.width) / 2.0
    let winPtH = CGFloat(rawWindow.height) / 2.0
    let winImg = NSImage(cgImage: rawWindow, size: NSSize(width: winPtW, height: winPtH))
    let pad: CGFloat = 32
    let stageSize = CGSize(width: winPtW + pad * 2, height: winPtH + pad * 2)

    let stagedView = ZStack {
        LinearGradient(
            colors: isDark
                ? [Color(red: 0.07, green: 0.08, blue: 0.11), Color(red: 0.10, green: 0.11, blue: 0.15)]
                : [Color(red: 0.93, green: 0.95, blue: 0.98), Color(red: 0.96, green: 0.96, blue: 0.98)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        Image(nsImage: winImg)
            .resizable()
            .interpolation(.high)
            .frame(width: winPtW, height: winPtH)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(isDark ? 0.14 : 0.55), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(isDark ? 0.55 : 0.18), radius: 24, x: 0, y: 14)
            .shadow(color: .black.opacity(isDark ? 0.28 : 0.06), radius: 3, x: 0, y: 1)
    }
    .frame(width: stageSize.width, height: stageSize.height)

    try renderOffscreenViewToPNG(stagedView, pointSize: stageSize, scale: 2.0, dark: isDark, to: url)
}

@MainActor
private func saveSocialPreviewPNG(realWindow: CGImage, appIcon: NSImage, to url: URL) throws {
    let winImg = NSImage(cgImage: realWindow, size: NSSize(width: CGFloat(realWindow.width) / 2.0, height: CGFloat(realWindow.height) / 2.0))
    let aspect = CGFloat(realWindow.width) / CGFloat(max(1, realWindow.height))
    let previewH: CGFloat = 430
    let previewW: CGFloat = previewH * aspect

    let card = ZStack {
        LinearGradient(
            colors: [
                Color(red: 0.06, green: 0.07, blue: 0.10),
                Color(red: 0.10, green: 0.11, blue: 0.16),
                Color(red: 0.07, green: 0.08, blue: 0.11)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        RadialGradient(
            colors: [Color(red: 0.80, green: 0.11, blue: 0.27).opacity(0.24), .clear],
            center: UnitPoint(x: 0.18, y: 0.22),
            startRadius: 10,
            endRadius: 420
        )
        RadialGradient(
            colors: [Color(red: 0.14, green: 0.48, blue: 0.98).opacity(0.20), .clear],
            center: UnitPoint(x: 0.84, y: 0.78),
            startRadius: 10,
            endRadius: 440
        )

        HStack(spacing: 34) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 76, height: 76)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("macOS 14+   APPLE SILICON & INTEL")
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 0.92, green: 0.32, blue: 0.46))
                        Text("Virtual Machine\nManager")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.white)
                            .lineSpacing(1)
                    }
                }

                Text("Instant ~10ms Debian 13 desktop VMs on Virtualization.framework — with built-in MCP tools, semantic GUI automation, and encrypted Borg app backups.")
                    .font(.system(size: 17.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.82))
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        socialPill(icon: "bolt.fill", text: "~10ms APFS Clones & Forks")
                        socialPill(icon: "cpu.fill", text: "10 MCP Tools + AT-SPI2 GUI")
                    }
                    HStack(spacing: 10) {
                        socialPill(icon: "lock.shield.fill", text: "SQLite-Safe Borg Backups")
                        socialPill(icon: "swift", text: "Pure SwiftUI + Rust")
                    }
                }
            }
            .frame(width: 500, alignment: .leading)

            Image(nsImage: winImg)
                .resizable()
                .interpolation(.high)
                .frame(width: previewW, height: previewH)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.60), radius: 26, x: 0, y: 14)
                .frame(width: 640, height: 450, alignment: .leading)
        }
        .padding(.horizontal, 54)
    }
    .frame(width: 1280, height: 640)
    .clipped()

    try renderOffscreenViewToPNG(card, pointSize: CGSize(width: 1280, height: 640), scale: 1.0, dark: true, to: url)
}

private func socialPill(icon: String, text: String) -> some View {
    HStack(spacing: 7) {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color(red: 0.45, green: 0.75, blue: 1.0))
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.92))
    }
    .padding(.horizontal, 13)
    .padding(.vertical, 8)
    .background(Capsule().fill(Color.white.opacity(0.09)))
    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
}

private func launchIsolatedVMM(appExe: String, vmmDir: String) throws -> Process {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: appExe)
    proc.arguments = [
        "-ApplePersistenceIgnoreState", "YES",
        "-NSQuitAlwaysKeepsWindows", "NO",
        "-browserNewTabLayout", "grid",
    ]
    var env = ProcessInfo.processInfo.environment
    env["VMM_DIR"] = vmmDir
    proc.environment = env
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    return proc
}

private func waitForControlJSON(vmmDir: String) async throws {
    let url = URL(fileURLWithPath: vmmDir).appendingPathComponent("control.json")
    for _ in 0..<40 {
        if FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(nanoseconds: 350_000_000)
            return
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }
    throw NSError(domain: "AnkiShot", code: 40, userInfo: [NSLocalizedDescriptionKey: "control.json did not appear"])
}

@main
enum CaptureMyDebianAnkiScreenshots {
    static func main() async {
        await MainActor.run {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
        }

        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let appExe = root.appendingPathComponent("virtual-machine-manager.app/Contents/MacOS/virtual-machine-manager").path
        let workerExe = root.appendingPathComponent("virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker").path
        let assetsDir = root.appendingPathComponent("docs/assets", isDirectory: true)
        let tmpDir = "/tmp/vmm-live-anki-\(getpid())"

        final class PIDBox: @unchecked Sendable { var pid: pid_t = 0 }
        let box = PIDBox()
        DispatchQueue.global().asyncAfter(deadline: .now() + 260.0) {
            FileHandle.standardError.write(Data("[ANKI-SHOT] Watchdog timeout; cleaning up.\n".utf8))
            if box.pid > 0 { kill(box.pid, SIGKILL) }
            try? FileManager.default.removeItem(atPath: tmpDir)
            Darwin._exit(2)
        }

        defer {
            if box.pid > 0 { kill(box.pid, SIGTERM) }
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        do {
            try? FileManager.default.removeItem(atPath: tmpDir)
            try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

            let realSupport = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/virtual-machine-manager")
            for sub in ["snapshots", "ssh"] {
                let src = realSupport.appendingPathComponent(sub).path
                let dst = URL(fileURLWithPath: tmpDir).appendingPathComponent(sub).path
                let cp = Process()
                cp.executableURL = URL(fileURLWithPath: "/bin/cp")
                cp.arguments = ["-cR", src, dst]
                try cp.run()
                cp.waitUntilExit()
                guard cp.terminationStatus == 0 else {
                    throw NSError(domain: "AnkiShot", code: 41, userInfo: [NSLocalizedDescriptionKey: "Failed to clone \(sub)"])
                }
            }
            log("Prepared isolated APFS CoW golden snapshot in \(tmpDir)")

            let proc = try launchIsolatedVMM(appExe: appExe, vmmDir: tmpDir)
            box.pid = proc.processIdentifier
            log("Launched real virtual-machine-manager.app pid=\(box.pid)")
            try await waitForControlJSON(vmmDir: tmpDir)

            if let runningApp = NSRunningApplication(processIdentifier: box.pid) {
                runningApp.activate(options: [.activateAllWindows])
            }

            // 1. Create & boot 'My Debian Anki' (16 GB) + a stopped sibling VM for the New Tab view
            log("Creating & booting 'My Debian Anki' (4 CPU, 4 GB, 16 GB)...")
            _ = try mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_create",
                args: [
                    "name": "My Debian Anki",
                    "cpu": 4,
                    "memoryGB": 4,
                    "diskGB": 16,
                    "start": true,
                    "waitForSsh": true,
                ]
            )
            log("'My Debian Anki' is up! Waiting for cloud-init disk expansion...")
            _ = try mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_exec",
                args: [
                    "vm": "My Debian Anki",
                    "command": "cloud-init status --wait >/dev/null 2>&1 || true",
                    "timeoutMs": 60_000,
                ]
            )

            // 2. Log into Debian 13 XFCE desktop via virtual_machine_gui (exact sequence from anki_demo_recorder.swift)
            log("Logging into Debian 13 XFCE desktop...")
            try await Task.sleep(nanoseconds: 2_000_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "click", "x": 678, "y": 376])
            try await Task.sleep(nanoseconds: 300_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "type", "text": "debian", "delayMs": 60])
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "Tab"])
            try await Task.sleep(nanoseconds: 200_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "type", "text": "debian", "delayMs": 60])
            try await Task.sleep(nanoseconds: 300_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "Return"])

            for _ in 0..<30 {
                let res = try mcpCall(
                    workerPath: workerExe,
                    vmmDir: tmpDir,
                    tool: "virtual_machine_exec",
                    args: ["vm": "My Debian Anki", "command": "pgrep -u debian -x xfce4-session >/dev/null 2>&1 && echo XFCE_OK || true"]
                )
                if String(describing: res).contains("XFCE_OK") { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            log("XFCE desktop session active!")

            // 3. Install Anki 26.09.5 + Japanese Noto CJK fonts + mpv, and download Kaishi 1.5k .apkg
            log("Installing official Anki 26.09.5 + Noto CJK fonts + downloading Kaishi 1.5k deck...")
            let setupCmd = #"""
            set -e
            sudo DEBIAN_FRONTEND=noninteractive apt-get update >/tmp/apt.log 2>&1
            sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
              curl ca-certificates zstd mpv fonts-noto-cjk \
              libnss3 libegl1 libopengl0 libxkbcommon-x11-0 libasound2t64 \
              libxcb-cursor0 libxcb-xinerama0 libxcb-icccm4 libxcb-keysyms1 \
              libxcb-shape0 libxcb-render-util0 >>/tmp/apt.log 2>&1
            ARCH="$(uname -m)"
            if [ "$ARCH" = "aarch64" ]; then
              ANKI_URL="https://github.com/ankitects/anki/releases/download/26.09.5/anki-26.09.5-linux-aarch64.tar.zst"
            else
              ANKI_URL="https://github.com/ankitects/anki/releases/download/26.09.5/anki-26.09.5-linux-x86_64.tar.zst"
            fi
            cd /tmp
            rm -rf anki-extract && mkdir -p anki-extract
            curl -fsSL -o anki.tar.zst "$ANKI_URL"
            tar --zstd -xf anki.tar.zst -C anki-extract --strip-components=1
            cd anki-extract
            sudo ./install.sh >/tmp/anki_install.log 2>&1
            mkdir -p /home/debian/Downloads
            curl -fsSL -o /home/debian/Downloads/Kaishi.1.5k.v2.4.3.apkg \
              "https://github.com/donkuri/kaishi/releases/download/v2.4.3/Kaishi.1.5k.v2.4.3.apkg"
            chown -R debian:debian /home/debian/Downloads
            echo ANKI_SETUP_DONE
            """#
            let installRes = try mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_exec",
                args: [
                    "vm": "My Debian Anki",
                    "command": setupCmd,
                    "timeoutMs": 220_000,
                ]
            )
            guard String(describing: installRes).contains("ANKI_SETUP_DONE") else {
                throw NSError(domain: "AnkiShot", code: 50, userInfo: [NSLocalizedDescriptionKey: "Anki install failed: \(installRes)"])
            }
            log("Anki 26.09.5 and Kaishi 1.5k downloaded!")

            // 4. Launch Anki, accept Language dialog, import Kaishi 1.5k, maximize Anki, and reveal the first Japanese card!
            log("Launching Anki & importing Kaishi 1.5k...")
            _ = try mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_exec",
                args: [
                    "vm": "My Debian Anki",
                    "command": "nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority anki >/tmp/anki.log 2>&1 </dev/null &",
                ]
            )
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "wait_for", "title": "Anki", "timeoutMs": 20_000])
            try await Task.sleep(nanoseconds: 1_200_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "focus", "title": "Anki"])
            try await Task.sleep(nanoseconds: 1_500_000_000)
            // Language dialog -> OK -> Yes
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "click", "x": 778, "y": 500])
            try await Task.sleep(nanoseconds: 1_600_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "click", "x": 742, "y": 400])
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "wait_for", "title": "User 1 - Anki", "timeoutMs": 20_000])
            try await Task.sleep(nanoseconds: 2_000_000_000)

            // Import Kaishi 1.5k .apkg
            _ = try mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_exec",
                args: [
                    "vm": "My Debian Anki",
                    "command": "nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority anki /home/debian/Downloads/Kaishi.1.5k.v2.4.3.apkg >/tmp/anki_import.log 2>&1 </dev/null &",
                ]
            )
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "wait_for", "title": "Import File", "timeoutMs": 20_000])
            try await Task.sleep(nanoseconds: 1_200_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "focus", "title": "Import File"])
            try await Task.sleep(nanoseconds: 1_500_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "click", "x": 725, "y": 78])
            try await Task.sleep(nanoseconds: 8_000_000_000)

            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "close", "title": "Import File"])
            try await Task.sleep(nanoseconds: 1_000_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "focus", "title": "User 1 - Anki", "maximize": true])
            try await Task.sleep(nanoseconds: 2_500_000_000)

            // Study Kaishi 1.5k -> skip welcome card -> reveal first Japanese card (`わたし / 私 — I (polite, general)`)
            log("Opening Kaishi 1.5k and revealing the first Japanese vocabulary card...")
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "click", "x": 460, "y": 214])
            try await Task.sleep(nanoseconds: 2_200_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "Return"])
            try await Task.sleep(nanoseconds: 2_800_000_000)
            // Welcome note: Space (Show Answer) -> Space (Good)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "space"])
            try await Task.sleep(nanoseconds: 1_800_000_000)
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "space"])
            try await Task.sleep(nanoseconds: 2_500_000_000)
            // First Japanese card front (`私 / 私はアンです。`) -> Space to REVEAL full answer (`わたし / 私 / I (polite, general) / I am Ann.`)!
            _ = try mcpGui(workerPath: workerExe, vmmDir: tmpDir, args: ["action": "key", "key": "space"])
            try await Task.sleep(nanoseconds: 2_500_000_000)

            // 5. Resize real virtual-machine-manager.app window to exact 1024x692 (1024 x 640 16:10 guest + 52pt toolbar => ZERO black bars!)
            resizeMainWindow(pid: box.pid, width: 1024, height: 692)
            if let runningApp = NSRunningApplication(processIdentifier: box.pid) {
                runningApp.activate(options: [.activateAllWindows])
            }
            try await Task.sleep(nanoseconds: 1_200_000_000)

            let heroRaw = try await capturePIDWindow(pid: box.pid)
            let icon = await MainActor.run { NSImage(contentsOf: root.appendingPathComponent("Resources/AppIcon.png"))! }

            try await MainActor.run {
                try saveStagedWindowPNG(rawWindow: heroRaw, isDark: false, to: assetsDir.appendingPathComponent("hero-light.png"))
                try saveStagedWindowPNG(rawWindow: heroRaw, isDark: true, to: assetsDir.appendingPathComponent("hero-dark.png"))
                try saveSocialPreviewPNG(realWindow: heroRaw, appIcon: icon, to: assetsDir.appendingPathComponent("social-preview.png"))
            }

            // Clean stop & exit
            _ = try? mcpCall(
                workerPath: workerExe,
                vmmDir: tmpDir,
                tool: "virtual_machine_control",
                args: ["vm": "My Debian Anki", "action": "stop"]
            )
            proc.terminate()
            proc.waitUntilExit()
            box.pid = 0

            log("ANKI_REAL_SCREENSHOTS_OK")
        } catch {
            FileHandle.standardError.write(Data("[ANKI-SHOT] Error: \(error)\n".utf8))
            if box.pid > 0 { kill(box.pid, SIGTERM) }
            try? FileManager.default.removeItem(atPath: tmpDir)
            Foundation.exit(1)
        }
    }
}
