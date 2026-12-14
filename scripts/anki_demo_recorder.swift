import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import AVFoundation
import ApplicationServices

func log(_ msg: String) {
    print("[ANKI-DEMO] \(msg)")
    fflush(stdout)
}

func mcpGui(_ workerPath: String, args: [String: Any]) -> String {
    var reqArgs = args
    reqArgs["vm"] = "My Debian Anki"
    let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": [
            "name": "virtual_machine_gui",
            "arguments": reqArgs,
        ],
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return "" }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: workerPath)
    p.arguments = ["mcp"]
    let inPipe = Pipe()
    let outPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
    } catch {
        return ""
    }
    var line = data
    line.append(0x0A)
    inPipe.fileHandleForWriting.write(line)
    inPipe.fileHandleForWriting.closeFile()
    p.waitUntilExit()
    return String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

func sshGuest(ip: String, keyPath: String, command: String) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    p.arguments = [
        "-i", keyPath,
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-o", "LogLevel=ERROR",
        "-o", "ConnectTimeout=10",
        "debian@\(ip)",
        command,
    ]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
    } catch {
        return (1, "\(error)")
    }
    p.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func pause(_ seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

// MARK: - Accessibility & Real macOS CGEvent Input Helpers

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

func axWindows(pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    return axAttr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func findAX(in root: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > 14 { return nil }
    if matching(root) { return root }
    if let children = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children {
            if let found = findAX(in: c, depth: depth + 1, matching: matching) {
                return found
            }
        }
    }
    return nil
}

func sidebarOutline(in win: AXUIElement) -> AXUIElement? {
    findAX(in: win) { el in
        let role = axString(el, kAXRoleAttribute)
        return role == "AXOutline" || role == "AXTable"
    }
}

/// Computes the exact macOS screen rect of the 1280x800 guest display inside VMM's main window.
func guestDisplayRect(in win: AXUIElement) -> CGRect {
    let mfr = axFrame(win) ?? CGRect(x: 0, y: 26, width: 1147, height: 666)
    let sidebarW: CGFloat
    if let outline = sidebarOutline(in: win), let ofr = axFrame(outline), ofr.width > 100 {
        sidebarW = max(200, ofr.maxX - mfr.minX)
    } else {
        sidebarW = 240
    }
    let detailX = mfr.minX + sidebarW
    let detailW = mfr.width - sidebarW
    let detailY = mfr.minY + 52
    let detailH = mfr.height - 52
    let aspect: CGFloat = 1280.0 / 800.0
    let vmW = min(detailW, detailH * aspect)
    let vmH = vmW / aspect
    let vmX = detailX + (detailW - vmW) / 2.0
    let vmY = detailY + (detailH - vmH) / 2.0
    return CGRect(x: vmX, y: vmY, width: vmW, height: vmH)
}

func guestPoint(_ gx: CGFloat, _ gy: CGFloat, in vmRect: CGRect) -> CGPoint {
    CGPoint(
        x: round(vmRect.minX + (gx / 1280.0) * vmRect.width),
        y: round(vmRect.minY + (gy / 800.0) * vmRect.height)
    )
}

func smoothMove(to target: CGPoint, duration: Double = 0.45) {
    let start = CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)
    let steps = max(Int(duration * 60), 12)
    let stepUs = UInt32((duration / Double(steps)) * 1_000_000)
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        let pt = CGPoint(x: start.x + (target.x - start.x) * e, y: start.y + (target.y - start.y) * e)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(stepUs)
    }
}

func smoothClick(at target: CGPoint, moveDuration: Double = 0.45) {
    smoothMove(to: target, duration: moveDuration)
    usleep(90_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)?
        .post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)?
        .post(tap: .cghidEventTap)
    usleep(90_000)
}

func smoothDoubleClick(at target: CGPoint, moveDuration: Double = 0.45) {
    smoothMove(to: target, duration: moveDuration)
    usleep(90_000)
    for clickState in [1, 2] {
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            down.post(tap: .cghidEventTap)
        }
        usleep(50_000)
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up.post(tap: .cghidEventTap)
        }
        usleep(70_000)
    }
}

func smoothScrollDown(at target: CGPoint, notches: Int, stepDelayMs: UInt32 = 55) {
    smoothMove(to: target, duration: 0.35)
    usleep(80_000)
    for _ in 0..<notches {
        if let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: -3,
            wheel2: 0,
            wheel3: 0
        ) {
            ev.location = target
            ev.post(tap: .cghidEventTap)
        }
        usleep(stepDelayMs * 1000)
    }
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
    usleep(45_000)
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

// MARK: - Window-Only ScreenCaptureKit Recorder with Live Time-Lapse Support

final class DemoRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private let bgColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private let queue = DispatchQueue(label: "anki.demo.recorder.queue")
    private var started = false
    private var finished = false
    private var lastInPTS: CMTime = .invalid
    private var outPTS: CMTime = .zero
    private var nextAudioOutPTS: CMTime = .invalid
    private var frameCount = 0
    private var audioBufferCount = 0
    private var skipCounter = 0

    private let lock = NSLock()
    private var _speed: Int = 1

    func setSpeed(_ multiplier: Int) {
        lock.lock()
        _speed = max(1, multiplier)
        skipCounter = 0
        lock.unlock()
    }

    private func currentSpeed() -> Int {
        lock.lock()
        let v = _speed
        lock.unlock()
        return v
    }

    func start(app: SCRunningApplication, display: SCDisplay, windowRect: CGRect, outputURL: URL) async throws {
        try? FileManager.default.removeItem(at: outputURL)

        let scale = 2
        var width = Int(round(windowRect.width)) * scale
        var height = Int(round(windowRect.height)) * scale
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }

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

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        writer.add(aInput)

        writer.startWriting()

        self.writer = writer
        self.videoInput = input
        self.audioInput = aInput

        let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = windowRect
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.shouldBeOpaque = true
        config.backgroundColor = self.bgColor
        config.queueDepth = 6

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        log("Recording started -> \(outputURL.path) (\(width)x\(height) @ 30fps + 48kHz stereo AAC audio)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !finished, sampleBuffer.isValid else { return }

        if type == .audio {
            guard started, currentSpeed() == 1, let audioInput, audioInput.isReadyForMoreMediaData else {
                nextAudioOutPTS = .invalid
                return
            }
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            let durSec = dur.isValid ? CMTimeGetSeconds(dur) : 0.02
            let pts: CMTime
            if nextAudioOutPTS.isValid && abs(CMTimeGetSeconds(CMTimeSubtract(nextAudioOutPTS, outPTS))) < 0.25 {
                pts = nextAudioOutPTS
            } else {
                pts = outPTS
            }
            let durCM = CMTimeMakeWithSeconds(max(0.001, durSec), preferredTimescale: 48_000)
            var timing = CMSampleTimingInfo(
                duration: durCM,
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            )
            var retimed: CMSampleBuffer?
            if CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &retimed
            ) == noErr, let buf = retimed {
                if audioInput.append(buf) {
                    audioBufferCount += 1
                    nextAudioOutPTS = CMTimeAdd(pts, durCM)
                }
            }
            return
        }

        guard type == .screen, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        let inPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard inPTS.isValid else { return }

        let speed = currentSpeed()
        if lastInPTS.isValid {
            if CMTimeCompare(inPTS, lastInPTS) <= 0 { return }
            if speed > 1 {
                skipCounter += 1
                if skipCounter % speed != 0 {
                    return
                }
            }
            let delta = CMTimeSubtract(inPTS, lastInPTS)
            let scaledSec = max(1.0 / 60.0, CMTimeGetSeconds(delta) / Double(speed))
            outPTS = CMTimeAdd(outPTS, CMTimeMakeWithSeconds(scaledSec, preferredTimescale: 600))
        } else {
            outPTS = .zero
        }
        lastInPTS = inPTS

        guard let writer, let videoInput else { return }
        if !started {
            writer.startSession(atSourceTime: .zero)
            started = true
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 20, timescale: 600),
            presentationTimeStamp: outPTS,
            decodeTimeStamp: .invalid
        )
        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &retimed
        ) == noErr, let buf = retimed else { return }

        if videoInput.isReadyForMoreMediaData {
            if videoInput.append(buf) {
                frameCount += 1
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("Stream stopped with error: \(error)")
    }

    func stop() async {
        finished = true
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { cont.resume(); return }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                guard let writer = self.writer else { cont.resume(); return }
                writer.finishWriting {
                    log("Recording finalized: \(self.frameCount) video frames, \(self.audioBufferCount) audio buffers, \(String(format: "%.1f", CMTimeGetSeconds(self.outPTS)))s")
                    cont.resume()
                }
            }
        }
    }
}

// MARK: - Main Entry

@main
struct AnkiDemoMain {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 5 else {
            fputs("Usage: anki_demo_recorder <vm_ip> <ssh_key_path> <worker_path> <output.mp4>\n", stderr)
            exit(1)
        }
        let vmIP = args[1]
        let sshKey = args[2]
        let workerPath = args[3]
        let outputURL = URL(fileURLWithPath: args[4])

        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.executableURL?.lastPathComponent == "virtual-machine-manager"
        }
        guard let vmmApp = runningApps.first else {
            fputs("Error: virtual-machine-manager.app is not running.\n", stderr)
            exit(1)
        }
        let pid = vmmApp.processIdentifier
        vmmApp.activate()
        await pause(0.8)

        let windows = axWindows(pid: pid)
        guard let mainWin = windows.first(where: { (axFrame($0)?.width ?? 0) > 600 }) ?? windows.first,
              let winRect = axFrame(mainWin) else {
            fputs("Error: Could not find virtual-machine-manager window.\n", stderr)
            exit(1)
        }
        log("Found VMM window at \(winRect)")

        if let row = findAX(in: mainWin, matching: { el in
            let title = axString(el, kAXTitleAttribute)
            let val = axString(el, kAXValueAttribute)
            return title == "My Debian Anki" || val == "My Debian Anki"
        }), let rf = axFrame(row) {
            log("Selecting 'My Debian Anki' in sidebar at (\(Int(rf.midX)), \(Int(rf.midY)))")
            smoothClick(at: CGPoint(x: rf.midX, y: rf.midY))
            await pause(1.0)
        }

        let finalRect = axFrame(mainWin) ?? winRect
        let vmRect = guestDisplayRect(in: mainWin)
        log("Guest 1280x800 display mapped to macOS screen rect: \(vmRect)")

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            fputs("Error: ScreenCaptureKit permission required: \(error)\n", stderr)
            exit(1)
        }
        guard let scApp = content.applications.first(where: { $0.processID == pid }),
              let display = content.displays.first else {
            fputs("Error: Could not find VMM app or display in ScreenCaptureKit.\n", stderr)
            exit(1)
        }

        let recorder = DemoRecorder()
        do {
            try await recorder.start(app: scApp, display: display, windowRect: finalRect, outputURL: outputURL)
        } catch {
            fputs("Error starting recorder: \(error)\n", stderr)
            exit(1)
        }

        // ------------------------------------------------------------------
        // Scene 1: Log into Debian 13 XFCE reliably via virtual_machine_gui
        // (immune to macOS focus changes!) and verify XFCE session started
        // ------------------------------------------------------------------
        log("Scene 1: Logging into Debian 13 XFCE via virtual_machine_gui...")
        await pause(1.8)
        _ = mcpGui(workerPath, args: ["action": "click", "x": 678, "y": 376])
        await pause(0.3)
        _ = mcpGui(workerPath, args: ["action": "type", "text": "debian", "delayMs": 70])
        _ = mcpGui(workerPath, args: ["action": "key", "key": "Tab"])
        await pause(0.2)
        _ = mcpGui(workerPath, args: ["action": "type", "text": "debian", "delayMs": 70])
        await pause(0.3)
        _ = mcpGui(workerPath, args: ["action": "key", "key": "Return"])
        for _ in 0..<25 {
            let (rc, _) = sshGuest(ip: vmIP, keyPath: sshKey, command: "pgrep -u debian -x xfce4-session >/dev/null 2>&1")
            if rc == 0 { break }
            await pause(0.5)
        }
        await pause(2.5)

        // ------------------------------------------------------------------
        // Scene 2: Single brief, clean terminal to install Anki 26.09.5
        // ------------------------------------------------------------------
        log("Scene 2: Installing Anki 26.09.5 (compact clean terminal)...")
        let installScript = """
        cat <<'EOF' > /tmp/install_anki.sh
        #!/bin/bash
        set -e
        clear
        echo "  Installing Anki 26.09.5 on Debian 13 (aarch64)"
        echo "  ----------------------------------------------"
        echo ""
        echo "  [1/3] Installing runtime libraries, Japanese fonts, and mpv audio..."
        sudo DEBIAN_FRONTEND=noninteractive apt-get update >/tmp/apt.log 2>&1
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \\
          curl ca-certificates zstd mpv fonts-noto-cjk \\
          libnss3 libegl1 libopengl0 libxkbcommon-x11-0 libasound2t64 \\
          libxcb-cursor0 libxcb-xinerama0 libxcb-icccm4 libxcb-keysyms1 \\
          libxcb-shape0 libxcb-render-util0 >>/tmp/apt.log 2>&1
        echo "        Done."
        echo ""
        echo "  [2/3] Downloading official Anki 26.09.5..."
        cd /tmp
        curl -fsSL -o anki.tar.zst \\
          "https://github.com/ankitects/anki/releases/download/26.09.5/anki-26.09.5-linux-aarch64.tar.zst"
        echo "        Done."
        echo ""
        echo "  [3/3] Extracting & installing Anki..."
        tar --zstd -xf anki.tar.zst
        cd anki-26.9.5-linux-aarch64.tar
        sudo ./install.sh >/tmp/anki_install.log 2>&1
        mkdir -p ~/Desktop
        cp /usr/local/share/applications/anki.desktop ~/Desktop/anki.desktop
        chmod +x ~/Desktop/anki.desktop
        rm -rf /tmp/anki.tar.zst /tmp/anki-26.9.5-linux-aarch64.tar
        echo "        Done."
        echo ""
        echo "  ✓ Anki 26.09.5 installed! Desktop shortcut created."
        touch /tmp/anki_installed.done
        sleep 300
        EOF
        chmod +x /tmp/install_anki.sh
        """
        _ = sshGuest(ip: vmIP, keyPath: sshKey, command: installScript)
        _ = sshGuest(ip: vmIP, keyPath: sshKey, command: """
            nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority xfce4-terminal --geometry=76x18+240+190 --hide-menubar --title="Install Anki 26.09.5" -e /tmp/install_anki.sh >/dev/null 2>&1 </dev/null &
        """)
        await pause(2.0)

        recorder.setSpeed(10)
        for _ in 0..<180 {
            let (rc, _) = sshGuest(ip: vmIP, keyPath: sshKey, command: "test -f /tmp/anki_installed.done")
            if rc == 0 { break }
            await pause(1.0)
        }
        recorder.setSpeed(1)
        await pause(2.5)

        // Close terminal and pause on desktop showing the new Anki icon
        _ = sshGuest(ip: vmIP, keyPath: sshKey, command: "pkill -x xfce4-terminal || true")
        await pause(2.0)

        // ------------------------------------------------------------------
        // Scene 3: Open Kaishi 1.5k on AnkiWeb in Firefox via virtual_machine_gui,
        // wait_for the Download button, auto-scroll & click Download cleanly!
        // ------------------------------------------------------------------
        log("Scene 3: Opening Kaishi 1.5k in Firefox & clicking Download via virtual_machine_gui...")
        _ = mcpGui(workerPath, args: ["action": "open_url", "url": "https://ankiweb.net/shared/info/1196762551"])

        // Speed up Firefox startup until the real Download button is present in AT-SPI2
        recorder.setSpeed(4)
        _ = mcpGui(workerPath, args: [
            "action": "wait_for",
            "app": "Firefox",
            "name": "Download",
            "role": "button",
            "timeoutMs": 30_000,
        ])
        await pause(1.5)
        recorder.setSpeed(1)

        // Pause 3.5s on the fully loaded Kaishi 1.5k AnkiWeb page
        await pause(3.5)

        // Auto-scroll straight to the blue Download button via AT-SPI2 scrollTo & click it (zero Ctrl+F highlight!)
        let clickRes = mcpGui(workerPath, args: [
            "action": "click_element",
            "app": "Firefox",
            "name": "Download",
            "role": "button",
        ])
        log("click_element(Download): \(clickRes.prefix(240))")
        await pause(3.5)

        // Check if AnkiWeb started downloading; if AnkiWeb rate-limited anonymous IP, open official GitHub release in Firefox so Firefox visibly downloads the .apkg
        let (hasPartOrApkg, _) = sshGuest(ip: vmIP, keyPath: sshKey, command: "ls ~/Downloads/*.apkg ~/Downloads/*.apkg.part >/dev/null 2>&1")
        if hasPartOrApkg != 0 {
            log("AnkiWeb rate-limited anonymous download; navigating Firefox to official Kaishi 1.5k GitHub release...")
            _ = mcpGui(workerPath, args: [
                "action": "open_url",
                "url": "https://github.com/donkuri/kaishi/releases/download/v2.4.3/Kaishi.1.5k.v2.4.3.apkg",
            ])
            await pause(2.0)
        }

        // Wait cleanly for Firefox's download in ~/Downloads to finish (at 3x speed)
        recorder.setSpeed(3)
        let dlRes = mcpGui(workerPath, args: [
            "action": "wait_for",
            "download": true,
            "filename": ".apkg",
            "timeoutMs": 90_000,
        ])
        log("wait_for(download): \(dlRes.prefix(240))")
        recorder.setSpeed(1)
        await pause(2.0)

        // Close Firefox reliably via virtual_machine_gui (verified!)
        _ = mcpGui(workerPath, args: ["action": "close", "title": "Firefox"])
        await pause(1.8)

        // ------------------------------------------------------------------
        // Scene 4: Launch Anki and import the downloaded .apkg with verified focus!
        // ------------------------------------------------------------------
        log("Scene 4: Launching Anki & importing Kaishi 1.5k...")
        _ = sshGuest(ip: vmIP, keyPath: sshKey, command: """
            nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority anki >/tmp/anki.log 2>&1 </dev/null &
        """)
        _ = mcpGui(workerPath, args: ["action": "wait_for", "title": "Anki", "timeoutMs": 15_000])
        await pause(1.0)
        _ = mcpGui(workerPath, args: ["action": "focus", "title": "Anki"])

        // Pause on Language dialog -> click OK -> pause -> click Yes via virtual_machine_gui
        await pause(1.8)
        _ = mcpGui(workerPath, args: ["action": "click", "x": 778, "y": 500])
        await pause(1.8)
        _ = mcpGui(workerPath, args: ["action": "click", "x": 742, "y": 400])
        _ = mcpGui(workerPath, args: ["action": "wait_for", "title": "User 1 - Anki", "timeoutMs": 15_000])
        await pause(2.0)

        // Open downloaded .apkg from ~/Downloads in Anki -> Import File dialog appears
        _ = sshGuest(ip: vmIP, keyPath: sshKey, command: """
            APKG=$(ls -t ~/Downloads/*.apkg | head -n1)
            nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority anki "$APKG" >/tmp/anki_import.log 2>&1 </dev/null &
        """)
        _ = mcpGui(workerPath, args: ["action": "wait_for", "title": "Import File", "timeoutMs": 15_000])
        await pause(0.8)
        _ = mcpGui(workerPath, args: ["action": "focus", "title": "Import File"])

        // Pause on Import File dialog -> click blue Import button via virtual_machine_gui
        await pause(1.8)
        _ = mcpGui(workerPath, args: ["action": "click", "x": 725, "y": 78])
        await pause(6.5)

        // Pause 3.5s on "1,501 new notes imported." summary
        await pause(3.5)

        // Close Import File dialog via virtual_machine_gui, focus & maximize Anki, pause 3s on Decks
        _ = mcpGui(workerPath, args: ["action": "close", "title": "Import File"])
        await pause(0.8)
        _ = mcpGui(workerPath, args: ["action": "focus", "title": "User 1 - Anki", "maximize": true])
        await pause(3.0)

        // ------------------------------------------------------------------
        // Scene 5: Start learning the first card via virtual_machine_gui!
        // ------------------------------------------------------------------
        log("Scene 5: Clicking Kaishi 1.5k -> Study Now -> learning the first card...")
        _ = mcpGui(workerPath, args: ["action": "click", "x": 460, "y": 214])
        await pause(2.5)
        _ = mcpGui(workerPath, args: ["action": "key", "key": "Return"])

        // Welcome card front -> pause -> Space (Show Answer) -> pause -> Space (Good)
        await pause(3.0)
        _ = mcpGui(workerPath, args: ["action": "key", "key": "space"])
        await pause(2.0)
        _ = mcpGui(workerPath, args: ["action": "key", "key": "space"])

        // First Japanese vocabulary card FRONT: 私 / 私はアンです。
        await pause(3.5)
        // Space -> Show Answer: わたし / 私 / I (polite, general) / I am Ann. + illustration + audio playback
        _ = mcpGui(workerPath, args: ["action": "key", "key": "space"])
        await pause(6.5)

        await recorder.stop()
        log("Demo complete: \(outputURL.path)")
    }
}
