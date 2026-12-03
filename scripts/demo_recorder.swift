import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import AVFoundation
import ApplicationServices

// MARK: - Timeline Metadata (shared with polish_video.swift)

struct PixelRect: Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

struct DemoTimeline: Codable {
    var quickStartClicked: Double = 0
    var quickStartSettled: Double = 0
    var installerClicked: Double = 0
    var installerSettled: Double = 0
    var installerClosed: Double = 0
    var snapshotSettled: Double = 0
    var mainAppeared: Double = 0
    var mainSettled: Double = 0
    var stagePixelRect: PixelRect? = nil
    var quickStartPixelRect: PixelRect? = nil
    var installerPixelRect: PixelRect? = nil
    var snapshotPixelRect: PixelRect? = nil
    var mainPixelRect: PixelRect? = nil
}

// MARK: - Accessibility Helpers

func axAttr(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var val: AnyObject?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success ? val : nil
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    axAttr(el, attr) as? String ?? ""
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let pVal = axAttr(el, kAXPositionAttribute),
          let sVal = axAttr(el, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
    AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

func toPixelRect(_ win: AXUIElement, in canvas: CGRect, fallback: PixelRect) -> PixelRect {
    guard let f = axFrame(win), f.width > 200, f.height > 200 else { return fallback }
    var w = Int(round(f.width * 2));  if w % 2 != 0 { w -= 1 }
    var h = Int(round(f.height * 2)); if h % 2 != 0 { h -= 1 }
    return PixelRect(
        x: Double(max(0, round((f.minX - canvas.minX) * 2))),
        y: Double(max(0, round((f.minY - canvas.minY) * 2))),
        width: Double(w),
        height: Double(h)
    )
}

func axWindows(pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    return axAttr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func findAX(in root: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > 12 { return nil }
    if matching(root) { return root }
    if let children = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children {
            if let found = findAX(in: c, depth: depth + 1, matching: matching) {
                return found
            }
        }
    }
    if let sheets = axAttr(root, "AXSheets") as? [AXUIElement] {
        for s in sheets {
            if let found = findAX(in: s, depth: depth + 1, matching: matching) {
                return found
            }
        }
    }
    return nil
}

func findAllAX(in root: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool, into out: inout [AXUIElement]) {
    if depth > 12 { return }
    if matching(root) { out.append(root) }
    if let children = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children {
            findAllAX(in: c, depth: depth + 1, matching: matching, into: &out)
        }
    }
}

func sidebarOutline(in win: AXUIElement) -> AXUIElement? {
    findAX(in: win) { el in
        let role = axString(el, kAXRoleAttribute)
        return role == "AXOutline" || role == "AXTable"
    }
}

func ensureSidebarOpen(in win: AXUIElement) async {
    if let outline = sidebarOutline(in: win),
       let ofr = axFrame(outline),
       let wfr = axFrame(win),
       ofr.width >= 150 && ofr.maxX > wfr.minX + 150 {
        return
    }
    if let toggleBtn = findAX(in: win, matching: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let desc = axString(el, kAXDescriptionAttribute).lowercased()
        let help = axString(el, kAXHelpAttribute).lowercased()
        let title = axString(el, kAXTitleAttribute).lowercased()
        return desc.contains("sidebar") || help.contains("sidebar") || title.contains("sidebar")
    }), let tf = axFrame(toggleBtn) {
        log("Sidebar was collapsed; toggling sidebar open at (\(Int(tf.midX)), \(Int(tf.midY)))")
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: tf.midX, y: tf.midY), mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: tf.midX, y: tf.midY), mouseButton: .left)?
            .post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 350_000_000)
    }
}

// MARK: - Smooth Mouse & Keyboard Helpers

func currentMouseLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)
}

func smoothMove(to target: CGPoint, duration: Double = 0.45) {
    let start = currentMouseLocation()
    let steps = max(Int(duration * 60), 12)
    let stepUs = UInt32((duration / Double(steps)) * 1_000_000)
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        let pt = CGPoint(
            x: start.x + (target.x - start.x) * e,
            y: start.y + (target.y - start.y) * e
        )
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(stepUs)
    }
}

func smoothClick(at target: CGPoint, moveDuration: Double = 0.45) {
    smoothMove(to: target, duration: moveDuration)
    usleep(120_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)?
        .post(tap: .cghidEventTap)
    usleep(70_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)?
        .post(tap: .cghidEventTap)
    usleep(100_000)
}

let keyCodes: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    " ": 49,
]

func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [], delayMs: UInt32 = 90) {
    let src = CGEventSource(stateID: .privateState)
    if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) {
        down.flags = flags
        down.post(tap: .cghidEventTap)
    }
    usleep(40_000)
    if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
        up.flags = flags
        up.post(tap: .cghidEventTap)
    }
    usleep(delayMs * 1000)
}

func typeString(_ s: String, delayMs: UInt32 = 85) {
    for ch in s {
        let lower = Character(String(ch).lowercased())
        if let code = keyCodes[lower] {
            let flags: CGEventFlags = ch.isUppercase ? .maskShift : []
            sendKey(code, flags: flags, delayMs: delayMs)
        }
    }
}

// MARK: - Isolated App Window Video Recorder

final class AppWindowRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private let bgColor: CGColor
    private let queue = DispatchQueue(label: "demo.recorder.queue")
    private var started = false
    private var finished = false
    private var firstPTS: CMTime = .invalid
    private var lastPTS: CMTime = .invalid
    private var frameCount = 0

    private var targetPID: pid_t = 0
    private var savedSourceRect: CGRect = .zero
    private var savedWidth = 0
    private var savedHeight = 0

    override init() {
        self.bgColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        super.init()
    }

    var elapsedSeconds: Double {
        guard firstPTS.isValid, lastPTS.isValid else { return 0 }
        return max(0, CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS)))
    }

    func start(app: SCRunningApplication, display: SCDisplay, sourceRect: CGRect, outputURL: URL) async throws {
        try? FileManager.default.removeItem(at: outputURL)

        let scale = 2
        var width = Int(round(sourceRect.width)) * scale
        var height = Int(round(sourceRect.height)) * scale
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }

        self.targetPID = app.processID
        self.savedSourceRect = sourceRect
        self.savedWidth = width
        self.savedHeight = height

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 60,
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        writer.startWriting()

        self.writer = writer
        self.videoInput = input

        try await startStream(app: app, display: display)
        print("[REC] Recording started -> \(outputURL.path) (\(width)x\(height) @ 30fps, app-only isolated)")
        fflush(stdout)
    }

    private func startStream(app: SCRunningApplication, display: SCDisplay) async throws {
        let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = savedSourceRect
        config.width = savedWidth
        config.height = savedHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = false
        config.shouldBeOpaque = true
        config.backgroundColor = self.bgColor
        config.queueDepth = 6

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !finished else { return }
        guard sampleBuffer.isValid, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }
        if lastPTS.isValid && CMTimeCompare(pts, lastPTS) <= 0 {
            return
        }

        guard let writer, let videoInput else { return }
        if !started {
            writer.startSession(atSourceTime: pts)
            firstPTS = pts
            started = true
        }
        if videoInput.isReadyForMoreMediaData {
            if videoInput.append(sampleBuffer) {
                lastPTS = pts
                frameCount += 1
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("[REC] Stream stopped with error: \(error) — attempting recovery...")
        fflush(stdout)
        guard !finished else { return }
        Task {
            for _ in 0..<20 {
                if self.finished { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                   let display = content.displays.first,
                   let app = content.applications.first(where: { $0.processID == self.targetPID }),
                   !content.windows.filter({ $0.owningApplication?.processID == self.targetPID && $0.isOnScreen }).isEmpty {
                    if (try? await self.startStream(app: app, display: display)) != nil {
                        print("[REC] Stream recovered!")
                        fflush(stdout)
                        return
                    }
                }
            }
        }
    }

    func stop() async {
        finished = true
        if let stream { try? await stream.stopCapture() }
        stream = nil
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let writer = self.writer, let input = self.videoInput else {
                    cont.resume()
                    return
                }
                input.markAsFinished()
                writer.finishWriting {
                    print("[REC] Recording finalized. Frames written: \(self.frameCount), status: \(writer.status.rawValue)")
                    fflush(stdout)
                    cont.resume()
                }
            }
        }
    }
}

// MARK: - Main Demo Orchestrator

func log(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

func findCreateButton(in win: AXUIElement) -> AXUIElement? {
    findAX(in: win) { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        (axString(el, kAXTitleAttribute) == "Create" || axString(el, kAXDescriptionAttribute) == "Create")
    }
}

func findNewVMButton(in win: AXUIElement) -> AXUIElement? {
    findAX(in: win) { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let title = axString(el, kAXTitleAttribute)
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        return title.contains("New virtual machine")
            || desc.contains("New virtual machine")
            || help.contains("New virtual machine")
    }
}

func findStartButton(in win: AXUIElement) -> AXUIElement? {
    findAX(in: win) { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let help = axString(el, kAXHelpAttribute)
        let desc = axString(el, kAXDescriptionAttribute)
        let title = axString(el, kAXTitleAttribute)
        return help == "Start" || desc == "Start" || desc == "Play" || title == "Start"
    }
}

func waitSheetDismissed(in win: AXUIElement) async throws {
    for _ in 0..<30 {
        try await Task.sleep(nanoseconds: 250_000_000)
        if findCreateButton(in: win) == nil {
            return
        }
    }
}

func findNameTextField(in win: AXUIElement) -> AXUIElement? {
    if let sheets = axAttr(win, "AXSheets") as? [AXUIElement] {
        for s in sheets {
            if let tf = findAX(in: s, matching: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
                return tf
            }
        }
    }
    if let sheet = findAX(in: win, matching: { axString($0, kAXRoleAttribute) == "AXSheet" }),
       let tf = findAX(in: sheet, matching: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
        return tf
    }
    let wfr = axFrame(win)
    return findAX(in: win) { el in
        guard axString(el, kAXRoleAttribute) == "AXTextField" else { return false }
        if let wfr, let f = axFrame(el) {
            return f.minY >= wfr.minY && f.maxY <= wfr.maxY
        }
        return true
    }
}

func enterVMName(_ name: String, in mw: AXUIElement) async throws {
    if let field = findNameTextField(in: mw), let ff = axFrame(field) {
        log("Naming VM '\(name)' in text field at (\(Int(ff.midX)), \(Int(ff.midY)))")
        smoothClick(at: CGPoint(x: ff.midX, y: ff.midY), moveDuration: 0.35)
        try await Task.sleep(nanoseconds: 120_000_000)
    } else {
        log("Naming VM '\(name)' via focused sheet field")
    }
    sendKey(0, flags: .maskCommand, delayMs: 80) // Cmd+A
    sendKey(51, delayMs: 100)                    // Backspace
    typeString(name, delayMs: 70)
    try await Task.sleep(nanoseconds: 450_000_000)
}

func addExtraVM(in mw: AXUIElement, name: String, postStartWaitSeconds: Double) async throws {
    guard let plusBtn = findNewVMButton(in: mw), let pf = axFrame(plusBtn) else {
        log("WARNING: Could not find '+' (New virtual machine) button for '\(name)'")
        return
    }
    log("Clicking '+' to add '\(name)' at (\(Int(pf.midX)), \(Int(pf.midY)))")
    smoothClick(at: CGPoint(x: pf.midX, y: pf.midY), moveDuration: 0.5)

    var createBtn: AXUIElement?
    for _ in 0..<24 {
        try await Task.sleep(nanoseconds: 250_000_000)
        if let btn = findCreateButton(in: mw) {
            createBtn = btn
            break
        }
    }
    guard createBtn != nil else {
        log("WARNING: Create sheet did not appear for '\(name)'")
        return
    }
    // Wait briefly for auto-suggested name to settle before replacing it
    try await Task.sleep(nanoseconds: 550_000_000)
    try await enterVMName(name, in: mw)

    if let freshCreate = findCreateButton(in: mw), let cf = axFrame(freshCreate) {
        log("Clicking Create for '\(name)' at (\(Int(cf.midX)), \(Int(cf.midY)))")
        smoothClick(at: CGPoint(x: cf.midX, y: cf.midY), moveDuration: 0.45)
    }
    try await waitSheetDismissed(in: mw)
    try await Task.sleep(nanoseconds: 800_000_000)

    // Press Start (Play) so the newly created VM is booting/running before we cycle through all 3 VMs
    var startBtn: AXUIElement?
    for _ in 0..<20 {
        if let btn = findStartButton(in: mw),
           (axAttr(btn, kAXEnabledAttribute) as? Bool) != false {
            startBtn = btn
            break
        }
        try await Task.sleep(nanoseconds: 150_000_000)
    }
    if let btn = startBtn, let sf = axFrame(btn) {
        log("Clicking Start (Play) for '\(name)' at (\(Int(sf.midX)), \(Int(sf.midY)))")
        smoothClick(at: CGPoint(x: sf.midX, y: sf.midY), moveDuration: 0.45)
        if postStartWaitSeconds > 0 {
            log("Waiting \(String(format: "%.1f", postStartWaitSeconds))s after starting '\(name)'...")
            try await Task.sleep(nanoseconds: UInt64(postStartWaitSeconds * 1_000_000_000))
        }
    } else {
        log("WARNING: Could not find enabled Start (Play) button for '\(name)'")
        try await Task.sleep(nanoseconds: 500_000_000)
    }
}

@main
struct DemoRecorder {
    static func main() async throws {
        guard CommandLine.arguments.count >= 4 else {
            print("Usage: demo_recorder <app-executable> <raw-output.mp4> <timeline.json>")
            exit(1)
        }
        let appExecutable = CommandLine.arguments[1]
        let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let timelineURL = URL(fileURLWithPath: CommandLine.arguments[3])
        let tmpDir = "/tmp/vmm-demo-run"

        // Terminate any running VMM instances so only our demo instance is captured
        for running in NSWorkspace.shared.runningApplications where running.bundleIdentifier == "app.virtual-machine-manager" {
            running.terminate()
        }
        try await Task.sleep(nanoseconds: 500_000_000)

        try? FileManager.default.removeItem(atPath: tmpDir)
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

        // Reuse existing cached ISO (APFS copy-on-write clone) so recording never fails on flaky mirrors
        let realCache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/virtual-machine-manager/cache")
        let demoCache = URL(fileURLWithPath: tmpDir).appendingPathComponent("cache")
        if FileManager.default.fileExists(atPath: realCache.path) {
            let cp = Process()
            cp.executableURL = URL(fileURLWithPath: "/bin/cp")
            cp.arguments = ["-cR", realCache.path, demoCache.path]
            try? cp.run()
            cp.waitUntilExit()
            if cp.terminationStatus == 0 {
                log("Cloned existing ISO cache into \(demoCache.path)")
            }
        }

        // Prevent display sleep during recording
        let caff = Process()
        caff.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        caff.arguments = ["-d", "-i", "-w", "\(ProcessInfo.processInfo.processIdentifier)"]
        try? caff.run()

        log("Launching Virtual Machine Manager with VMM_DIR=\(tmpDir)")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: appExecutable)
        proc.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        var env = ProcessInfo.processInfo.environment
        env["VMM_DIR"] = tmpDir
        proc.environment = env
        try proc.run()
        let pid = proc.processIdentifier
        log("Launched VMM pid=\(pid)")

        let recorder = AppWindowRecorder()
        var recordingStarted = false
        var timeline = DemoTimeline()

        func cleanup() async {
            if recordingStarted {
                await recorder.stop()
                recordingStarted = false
            }
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            if caff.isRunning {
                caff.terminate()
            }
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        do {
            // 1. Wait for Welcome window
            var vmmApp: SCRunningApplication?
            var mainDisplay: SCDisplay?
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 250_000_000)
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                mainDisplay = content.displays.first
                if let app = content.applications.first(where: { $0.processID == pid }) {
                    let wins = content.windows.filter { $0.owningApplication?.processID == pid && $0.isOnScreen && $0.frame.width > 100 }
                    if !wins.isEmpty {
                        vmmApp = app
                        break
                    }
                }
            }
            guard let app = vmmApp, let display = mainDisplay else {
                log("ERROR: VMM window did not appear")
                await cleanup()
                exit(1)
            }

            // Compute visible screen area in top-down CG points (excluding both menu bar and Dock)
            let displayH = CGFloat(display.height)
            let displayW = CGFloat(display.width)
            let nsVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 54, width: displayW, height: displayH - 80)
            let safeTop = max(25, displayH - nsVisible.maxY)
            let safeBounds = CGRect(x: nsVisible.minX, y: safeTop, width: nsVisible.width, height: nsVisible.height)
            let canvas = safeBounds
            let stageRect = safeBounds

            var stageW = Int(round(stageRect.width * 2));  if stageW % 2 != 0 { stageW -= 1 }
            var stageH = Int(round(stageRect.height * 2)); if stageH % 2 != 0 { stageH -= 1 }
            let defaultStagePx = PixelRect(
                x: 0,
                y: 0,
                width: Double(stageW),
                height: Double(stageH)
            )
            timeline.stagePixelRect = defaultStagePx
            log("Display \(Int(displayW))x\(Int(displayH)), visibleFrame stage=\(stageRect)")

            NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            try await Task.sleep(nanoseconds: 400_000_000)

            if let welcomeWin = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Welcome" }) ?? axWindows(pid: pid).first {
                log("Welcome natural frame=\(String(describing: axFrame(welcomeWin)))")
            }

            // Start mouse at the exact center of the stage
            smoothMove(to: CGPoint(x: round(stageRect.midX), y: round(stageRect.midY)), duration: 0.05)
            try await Task.sleep(nanoseconds: 100_000_000)

            // Start isolated app-only recording
            try await recorder.start(app: app, display: display, sourceRect: canvas, outputURL: outputURL)
            recordingStarted = true

            try await Task.sleep(nanoseconds: 1_500_000_000)

            // Click Quick start button
            guard let welcomeWin = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Welcome" }) ?? axWindows(pid: pid).first,
                  let qsBtn = findAX(in: welcomeWin, matching: { el in
                      axString(el, kAXRoleAttribute) == "AXButton" &&
                      (axString(el, kAXDescriptionAttribute).contains("Quick start") || axString(el, kAXTitleAttribute).contains("Quick start"))
                  }),
                  let qsFrame = axFrame(qsBtn) else {
                log("ERROR: Could not find Quick start button")
                await cleanup()
                exit(1)
            }

            log("Clicking Quick start button at (\(Int(qsFrame.midX)), \(Int(qsFrame.midY)))")
            smoothClick(at: CGPoint(x: qsFrame.midX, y: qsFrame.midY), moveDuration: 0.5)
            timeline.quickStartClicked = recorder.elapsedSeconds

            // 2. Wait for Quick start window (natively sized to visibleFrame)
            var qsWindow: AXUIElement?
            for _ in 0..<40 {
                try await Task.sleep(nanoseconds: 250_000_000)
                if let w = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Quick start" }) {
                    qsWindow = w
                    break
                }
            }
            guard let qsWin = qsWindow else {
                log("ERROR: Quick start window did not appear")
                await cleanup()
                exit(1)
            }
            try await Task.sleep(nanoseconds: 250_000_000)
            timeline.quickStartPixelRect = toPixelRect(qsWin, in: canvas, fallback: defaultStagePx)
            timeline.quickStartSettled = recorder.elapsedSeconds
            log("Quick start window settled at t=\(String(format: "%.2f", timeline.quickStartSettled))s, frame=\(String(describing: axFrame(qsWin)))")

            // 3. Wait for Installer thumbnail button
            var installerBtn: AXUIElement?
            for tick in 0..<1200 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard let currentQS = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Quick start" }) else {
                    break
                }
                if let btn = findAX(in: currentQS, matching: { el in
                    axString(el, kAXRoleAttribute) == "AXButton" &&
                    (axString(el, kAXDescriptionAttribute) == "Installer" ||
                     axString(el, kAXTitleAttribute) == "Installer" ||
                     axString(el, "AXLabel") == "Installer")
                }) {
                    installerBtn = btn
                    log("Installer thumbnail appeared at t=\(tick)s")
                    break
                }
                if let retryBtn = findAX(in: currentQS, matching: { el in
                    axString(el, kAXRoleAttribute) == "AXButton" &&
                    (axString(el, kAXTitleAttribute) == "Try again" || axString(el, kAXDescriptionAttribute) == "Try again")
                }), let rf = axFrame(retryBtn) {
                    log("Retrying after transient download error...")
                    smoothClick(at: CGPoint(x: rf.midX, y: rf.midY), moveDuration: 0.35)
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }

            if installerBtn != nil {
                log("Waiting 6s on Quick start thumbnail before expanding Installer preview...")
                try await Task.sleep(nanoseconds: 6_000_000_000)

                if let currentQS = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Quick start" }),
                   let freshBtn = findAX(in: currentQS, matching: { el in
                       axString(el, kAXRoleAttribute) == "AXButton" &&
                       (axString(el, kAXDescriptionAttribute) == "Installer" ||
                        axString(el, kAXTitleAttribute) == "Installer" ||
                        axString(el, "AXLabel") == "Installer")
                   }),
                   let btnFrame = axFrame(freshBtn) {
                    log("Clicking Installer thumbnail at (\(Int(btnFrame.midX)), \(Int(btnFrame.midY)))")
                    smoothClick(at: CGPoint(x: btnFrame.midX, y: btnFrame.midY), moveDuration: 0.5)
                    timeline.installerClicked = recorder.elapsedSeconds

                    var instWin: AXUIElement?
                    for _ in 0..<40 {
                        try await Task.sleep(nanoseconds: 200_000_000)
                        if let w = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Installer" }) {
                            instWin = w
                            break
                        }
                    }

                    if let instWin {
                        try await Task.sleep(nanoseconds: 200_000_000)
                        timeline.installerPixelRect = toPixelRect(instWin, in: canvas, fallback: defaultStagePx)
                        timeline.installerSettled = recorder.elapsedSeconds
                        log("Installer settled at t=\(String(format: "%.2f", timeline.installerSettled))s, frame=\(String(describing: axFrame(instWin)))")
                    }
                }
            }

            // 4. Wait for Debian install -> SSH verify -> Quick start ("Saving snapshot") -> Main window + Create popup
            log("Waiting for Debian install, SSH verify, snapshot handoff, and main library window...")
            var mainWin: AXUIElement?
            var createBtn: AXUIElement?
            for tick in 0..<1800 {
                try await Task.sleep(nanoseconds: 300_000_000)
                let wins = axWindows(pid: pid)

                // Detect when SSH verify succeeds: Installer closes and Quick start reappears for snapshot saving
                if timeline.installerClosed == 0,
                   timeline.installerSettled > 0,
                   !wins.contains(where: { axString($0, kAXTitleAttribute) == "Installer" }) {
                    timeline.installerClosed = recorder.elapsedSeconds
                    try await Task.sleep(nanoseconds: 150_000_000)
                    if let reopenedQS = wins.first(where: { axString($0, kAXTitleAttribute) == "Quick start" }) {
                        timeline.snapshotPixelRect = toPixelRect(reopenedQS, in: canvas, fallback: timeline.quickStartPixelRect ?? defaultStagePx)
                    }
                    timeline.snapshotSettled = recorder.elapsedSeconds
                    log("SSH verify succeeded -> Quick start saving snapshot at t=\(String(format: "%.2f", timeline.snapshotSettled))s")
                }

                if let mw = wins.first(where: { axString($0, kAXTitleAttribute) == "Virtual Machine Manager" }) {
                    if mainWin == nil {
                        mainWin = mw
                        timeline.mainAppeared = recorder.elapsedSeconds
                        if timeline.installerClosed == 0 {
                            timeline.installerClosed = timeline.mainAppeared
                            timeline.snapshotSettled = timeline.mainAppeared
                        }
                        log("Virtual Machine Manager appeared at t=\(String(format: "%.2f", timeline.mainAppeared))s, frame=\(String(describing: axFrame(mw)))")
                        await ensureSidebarOpen(in: mw)
                    }
                    if let btn = findCreateButton(in: mw) {
                        createBtn = btn
                        // Let sheet slide-in animation and suggested VM name settle
                        try await Task.sleep(nanoseconds: 650_000_000)
                        timeline.mainPixelRect = toPixelRect(mw, in: canvas, fallback: defaultStagePx)
                        timeline.mainSettled = recorder.elapsedSeconds
                        log("Main window + Create sheet + sidebar settled at t=\(String(format: "%.2f", timeline.mainSettled))s, frame=\(String(describing: axFrame(mw)))")
                        break
                    }
                }
                if tick > 0 && tick % 100 == 0 {
                    log("Still installing / verifying SSH / saving snapshot... (\(Int(Double(tick) * 0.3))s elapsed)")
                }
            }

            guard let mw = mainWin, createBtn != nil else {
                log("ERROR: Timed out waiting for Virtual Machine Manager + Create popup")
                await cleanup()
                exit(1)
            }

            log("Showing Create popup for first VM...")
            try await Task.sleep(nanoseconds: 800_000_000)
            try await enterVMName("My Debian 1", in: mw)

            if let freshCreate = findCreateButton(in: mw), let cf = axFrame(freshCreate) {
                log("Clicking Create at (\(Int(cf.midX)), \(Int(cf.midY)))")
                smoothClick(at: CGPoint(x: cf.midX, y: cf.midY), moveDuration: 0.5)
            }
            try await waitSheetDismissed(in: mw)
            log("First machine created!")
            try await Task.sleep(nanoseconds: 1_000_000_000)

            // 5. Click Start (Play) button, boot into Debian 13, and log in with debian / debian
            if let playBtn = findStartButton(in: mw), let pf = axFrame(playBtn) {
                log("Clicking Start (Play) at (\(Int(pf.midX)), \(Int(pf.midY)))")
                smoothClick(at: CGPoint(x: pf.midX, y: pf.midY), moveDuration: 0.5)
                log("Waiting 16s for Debian 13 graphical login screen...")
                try await Task.sleep(nanoseconds: 16_000_000_000)

                if let mfr = axFrame(mw) {
                    let sidebarW: CGFloat
                    if let outline = sidebarOutline(in: mw), let ofr = axFrame(outline), ofr.width > 100 {
                        sidebarW = max(200, ofr.maxX - mfr.minX)
                    } else {
                        sidebarW = 240
                    }
                    let detailX = mfr.minX + sidebarW
                    let detailW = mfr.width - sidebarW
                    let detailY = mfr.minY + 52
                    let detailH = min(detailW / 1.6, mfr.height - 52)
                    let vmW = min(detailW, detailH * 1.6)
                    let vmX = detailX + (detailW - vmW) / 2
                    let userFieldPt = CGPoint(
                        x: round(vmX + vmW * 0.53),
                        y: round(detailY + detailH * 0.47)
                    )
                    log("Clicking username field at (\(Int(userFieldPt.x)), \(Int(userFieldPt.y))) and logging in as debian / debian")
                    smoothClick(at: userFieldPt, moveDuration: 0.55)
                    try await Task.sleep(nanoseconds: 300_000_000)
                    typeString("debian")
                    sendKey(48, delayMs: 250) // Tab
                    typeString("debian")
                    usleep(200_000)
                    sendKey(36, delayMs: 200) // Return
                }

                log("Waiting 7s for Debian 13 XFCE desktop to load...")
                try await Task.sleep(nanoseconds: 7_000_000_000)
            }

            // 6. Create and start My Debian 2 (wait until login screen) and My Debian 3 (booting), then click all 3 top-to-bottom
            try await addExtraVM(in: mw, name: "My Debian 2", postStartWaitSeconds: 16.0)
            try await addExtraVM(in: mw, name: "My Debian 3", postStartWaitSeconds: 2.0)

            if let outline = sidebarOutline(in: mw) {
                var rows: [AXUIElement] = []
                findAllAX(in: outline, matching: { axString($0, kAXRoleAttribute) == "AXRow" }, into: &rows)
                let sortedRows = rows.compactMap { row -> (AXUIElement, CGRect)? in
                    guard let frame = axFrame(row) else { return nil }
                    return (row, frame)
                }.sorted { $0.1.minY < $1.1.minY }
                log("Clicking all \(sortedRows.count) sidebar VM rows from top to bottom")
                for (idx, (_, frame)) in sortedRows.enumerated() {
                    log("Selecting sidebar row #\(idx + 1) at (\(Int(frame.midX)), \(Int(frame.midY)))")
                    smoothClick(at: CGPoint(x: frame.midX, y: frame.midY), moveDuration: 0.45)
                    let pauseNs: UInt64 = (idx == sortedRows.count - 1) ? 10_000_000_000 : 2_000_000_000
                    try await Task.sleep(nanoseconds: pauseNs)
                }
            } else {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }

            let data = try JSONEncoder().encode(timeline)
            try data.write(to: timelineURL)
            log("Saved timeline to \(timelineURL.path)")

            await cleanup()
            log("DONE raw recording -> \(outputURL.path)")
        } catch {
            log("ERROR: \(error)")
            await cleanup()
            exit(1)
        }
    }
}
