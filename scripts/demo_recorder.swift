import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import AVFoundation
import ApplicationServices

// MARK: - Timeline Metadata (shared with polish_video.swift)

struct DemoTimeline: Codable {
    var quickStartClicked: Double = 0
    var quickStartSettled: Double = 0
    var installerClicked: Double = 0
    var installerSettled: Double = 0
    var installerClosed: Double = 0
    var mainAppeared: Double = 0
    var mainSettled: Double = 0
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

func axSetPosition(_ el: AXUIElement, _ pt: CGPoint) {
    var p = pt
    if let val = AXValueCreate(.cgPoint, &p) {
        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, val)
    }
}

func axSetSize(_ el: AXUIElement, _ sz: CGSize) {
    var s = sz
    if let val = AXValueCreate(.cgSize, &s) {
        AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, val)
    }
}

func axWindows(pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    return axAttr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func findAX(in root: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > 10 { return nil }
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

func centerWindow(_ win: AXUIElement, in canvas: CGRect, maxMargin: CGFloat = 20) {
    guard var frame = axFrame(win) else { return }
    let maxW = canvas.width - maxMargin * 2
    let maxH = canvas.height - maxMargin * 2
    if frame.width > maxW || frame.height > maxH {
        axSetSize(win, CGSize(width: min(frame.width, maxW), height: min(frame.height, maxH)))
        usleep(100_000)
        if let updated = axFrame(win) { frame = updated }
    }
    let x = canvas.minX + (canvas.width - frame.width) / 2
    let y = canvas.minY + (canvas.height - frame.height) / 2
    axSetPosition(win, CGPoint(x: round(x), y: round(y)))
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
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "i": 34, "n": 45, "m": 46,
]

func sendKey(_ code: CGKeyCode, delayMs: UInt32 = 90) {
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
    usleep(40_000)
    CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
    usleep(delayMs * 1000)
}

func typeString(_ s: String) {
    for ch in s {
        if let code = keyCodes[ch] {
            sendKey(code, delayMs: 95)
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
        self.bgColor = CGColor(srgbRed: 0.91, green: 0.92, blue: 0.94, alpha: 1.0)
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
        proc.arguments = ["-ApplePersistenceIgnoreState", "YES"]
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

            let menuBarHeight: CGFloat = 25
            let canvas = CGRect(x: 0, y: menuBarHeight, width: CGFloat(display.width), height: CGFloat(display.height) - menuBarHeight)
            log("Display \(display.width)x\(display.height), capture canvas=\(canvas)")

            NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            try await Task.sleep(nanoseconds: 400_000_000)

            if let welcomeWin = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Welcome" }) ?? axWindows(pid: pid).first {
                centerWindow(welcomeWin, in: canvas)
                try await Task.sleep(nanoseconds: 300_000_000)
            }

            // Start mouse at the exact center of the recording canvas
            smoothMove(to: CGPoint(x: round(canvas.midX), y: round(canvas.midY)), duration: 0.05)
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

            // 2. Wait for Quick start window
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
            try await Task.sleep(nanoseconds: 400_000_000)
            centerWindow(qsWin, in: canvas)
            try await Task.sleep(nanoseconds: 200_000_000)
            timeline.quickStartSettled = recorder.elapsedSeconds
            log("Quick start window settled at t=\(String(format: "%.2f", timeline.quickStartSettled))s")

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
                log("Waiting 8s before expanding Installer preview...")
                try await Task.sleep(nanoseconds: 8_000_000_000)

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
                        try await Task.sleep(nanoseconds: 250_000_000)
                        if let w = axWindows(pid: pid).first(where: { axString($0, kAXTitleAttribute) == "Installer" }) {
                            instWin = w
                            break
                        }
                    }

                    if let instWin {
                        try await Task.sleep(nanoseconds: 150_000_000)
                        if let ifr = axFrame(instWin) {
                            let x = max(canvas.minX, round(canvas.minX + (canvas.width - ifr.width) / 2))
                            let y = max(canvas.minY, round(canvas.minY + (canvas.height - ifr.height) / 2))
                            axSetPosition(instWin, CGPoint(x: x, y: y))
                            try await Task.sleep(nanoseconds: 200_000_000)
                        }
                        timeline.installerSettled = recorder.elapsedSeconds
                        log("Installer expanded at full size, settled at t=\(String(format: "%.2f", timeline.installerSettled))s")
                    }
                }
            }

            // 4. Wait for Wizard to finish -> Main "Virtual Machine Manager" window + Create popup
            log("Waiting for Debian install, SSH verify (debian), and snapshot...")
            var mainWin: AXUIElement?
            var createBtn: AXUIElement?
            for tick in 0..<1800 {
                try await Task.sleep(nanoseconds: 500_000_000)
                let wins = axWindows(pid: pid)
                if timeline.installerClosed == 0,
                   timeline.installerSettled > 0,
                   !wins.contains(where: { axString($0, kAXTitleAttribute) == "Installer" }) {
                    timeline.installerClosed = recorder.elapsedSeconds
                    log("Installer window auto-closed at t=\(String(format: "%.2f", timeline.installerClosed))s")
                }
                if let mw = wins.first(where: { axString($0, kAXTitleAttribute) == "Virtual Machine Manager" }) {
                    if mainWin == nil {
                        mainWin = mw
                        timeline.mainAppeared = recorder.elapsedSeconds
                        if timeline.installerClosed == 0 {
                            timeline.installerClosed = timeline.mainAppeared
                        }
                        log("Virtual Machine Manager appeared at t=\(String(format: "%.2f", timeline.mainAppeared))s; centering...")
                        let targetW = min(CGFloat(1080), canvas.width - 36)
                        let targetH = min(CGFloat(680), canvas.height - 30)
                        axSetSize(mw, CGSize(width: targetW, height: targetH))
                        try await Task.sleep(nanoseconds: 150_000_000)
                        centerWindow(mw, in: canvas, maxMargin: 15)
                        try await Task.sleep(nanoseconds: 200_000_000)
                        timeline.mainSettled = recorder.elapsedSeconds
                    }
                    if let btn = findAX(in: mw, matching: { el in
                        axString(el, kAXRoleAttribute) == "AXButton" &&
                        (axString(el, kAXTitleAttribute) == "Create" || axString(el, kAXDescriptionAttribute) == "Create")
                    }) {
                        createBtn = btn
                        break
                    }
                }
                if tick > 0 && tick % 60 == 0 {
                    log("Still installing / verifying SSH / saving snapshot... (\(tick / 2)s elapsed)")
                }
            }

            guard let mw = mainWin, createBtn != nil else {
                log("ERROR: Timed out waiting for Virtual Machine Manager + Create popup")
                await cleanup()
                exit(1)
            }

            log("Showing Create popup for 2.5s...")
            try await Task.sleep(nanoseconds: 2_500_000_000)

            if let freshCreate = findAX(in: mw, matching: { el in
                axString(el, kAXRoleAttribute) == "AXButton" &&
                (axString(el, kAXTitleAttribute) == "Create" || axString(el, kAXDescriptionAttribute) == "Create")
            }), let cf = axFrame(freshCreate) {
                log("Clicking Create at (\(Int(cf.midX)), \(Int(cf.midY)))")
                smoothClick(at: CGPoint(x: cf.midX, y: cf.midY), moveDuration: 0.5)
            }

            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 500_000_000)
                let stillHasCreate = findAX(in: mw, matching: { el in
                    axString(el, kAXRoleAttribute) == "AXButton" &&
                    (axString(el, kAXTitleAttribute) == "Create" || axString(el, kAXDescriptionAttribute) == "Create")
                }) != nil
                if !stillHasCreate {
                    log("Create sheet dismissed — first machine created!")
                    break
                }
            }

            // 5. Click Start (Play) button, boot into Debian 13, and log in with debian / debian!
            try await Task.sleep(nanoseconds: 1_500_000_000)
            if let playBtn = findAX(in: mw, matching: { el in
                axString(el, kAXRoleAttribute) == "AXButton" &&
                (axString(el, kAXHelpAttribute) == "Start" ||
                 axString(el, kAXDescriptionAttribute) == "Start" ||
                 axString(el, kAXDescriptionAttribute) == "Play" ||
                 axString(el, kAXTitleAttribute) == "Start")
            }), let pf = axFrame(playBtn) {
                log("Clicking Start (Play) at (\(Int(pf.midX)), \(Int(pf.midY)))")
                smoothClick(at: CGPoint(x: pf.midX, y: pf.midY), moveDuration: 0.5)
                log("Waiting 16s for Debian 13 graphical login screen...")
                try await Task.sleep(nanoseconds: 16_000_000_000)

                if let mfr = axFrame(mw) {
                    let userFieldPt = CGPoint(
                        x: mfr.minX + 240 + (mfr.width - 240) * 0.57,
                        y: mfr.minY + 52 + 525 * 0.44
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

                log("Waiting 8s for Debian 13 XFCE desktop to load...")
                try await Task.sleep(nanoseconds: 8_000_000_000)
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
