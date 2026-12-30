import Foundation
import SwiftUI
import AppKit
import Virtualization

struct CheckError: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: Bool, _ message: String = "check failed", file: String = #fileID, line: Int = #line) throws {
    if !condition {
        throw CheckError(description: "\(file):\(line): \(message)")
    }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #fileID, line: Int = #line) throws {
    if actual != expected {
        let suffix = message.isEmpty ? "" : " (\(message))"
        throw CheckError(description: "\(file):\(line): expected \(expected), got \(actual)\(suffix)")
    }
}

func feed(_ wizard: Wizard, _ lines: [String]) {
    let payload = lines.joined(separator: "\n") + "\n"
    if let data = payload.data(using: .utf8) {
        wizard.consume(data)
    }
}

func writePartitionedDisk(at url: URL, gib: UInt64 = 8) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    let bytes = gib * 1024 * 1024 * 1024
    try handle.truncate(atOffset: bytes)
    var mbr = Data(count: 512)
    mbr[446 + 4] = 0x83
    let start: UInt32 = 2048
    let sectors = UInt32((bytes / 512) - UInt64(start))
    withUnsafeBytes(of: start.littleEndian) { mbr.replaceSubrange((446 + 8)..<(446 + 12), with: $0) }
    withUnsafeBytes(of: sectors.littleEndian) { mbr.replaceSubrange((446 + 12)..<(446 + 16), with: $0) }
    mbr[510] = 0x55
    mbr[511] = 0xAA
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: mbr)
}

func pumpMainRunLoop(_ seconds: TimeInterval = 0.05) {
    var drained = false
    DispatchQueue.main.async { drained = true }
    let minDeadline = Date().addingTimeInterval(seconds)
    let maxDeadline = Date().addingTimeInterval(max(seconds, 2.0))
    while (!drained || Date() < minDeadline) && Date() < maxDeadline {
        let slice = drained ? min(minDeadline, Date().addingTimeInterval(0.01)) : Date().addingTimeInterval(0.01)
        if !RunLoop.main.run(mode: .default, before: slice) {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}

func testWizardStateAndProgress() throws {
    let wizard = Wizard()
    wizard.autoBootVM = false

    try checkEqual(wizard.steps.count, 13, "13 total internal steps")
    try checkEqual(wizard.visibleSteps.map(\.id), ["download", "partition", "snapshot"])
    try checkEqual(wizard.visibleSteps.map { WizardStep.status($0.id, state: $0.state) }, ["Waiting", "Waiting", "Waiting"])
    try check(!wizard.downloading, "download bar starts hidden")

    feed(wizard, [
        #"{"event":"step","step":"key","state":"now"}"#,
        #"{"event":"step","step":"key","state":"done"}"#,
        #"{"event":"step","step":"sums","state":"done"}"#,
        #"{"event":"step","step":"sign","state":"done"}"#,
        #"{"event":"step","step":"check","state":"done"}"#,
        #"{"event":"step","step":"download","state":"now"}"#,
    ])
    try check(!wizard.downloading, "step alone does not show byte bar before progress")
    try checkEqual(wizard.visibleSteps.map { WizardStep.status($0.id, state: $0.state) }, ["Downloading", "Waiting", "Waiting"])

    feed(wizard, [
        #"{"event":"progress","step":"download","received":0,"total":0}"#,
    ])
    try check(wizard.downloading, "progress on download enables bar")
    try checkEqual(wizard.bytesLabel, "Connecting...")

    feed(wizard, [
        #"{"event":"progress","step":"download","received":52428800,"total":104857600}"#,
    ])
    try checkEqual(wizard.percent, 50)
    try checkEqual(wizard.bytesLabel, "50 MB of 100 MB")

    // Verify step progress must not overwrite ISO download byte counts.
    feed(wizard, [
        #"{"event":"step","step":"download","state":"done"}"#,
        #"{"event":"step","step":"verify","state":"now"}"#,
        #"{"event":"progress","step":"verify","received":1024,"total":2048}"#,
        #"{"event":"step","step":"verify","state":"done"}"#,
        #"{"event":"step","step":"sshkey","state":"now"}"#,
    ])
    try checkEqual(wizard.percent, 50, "verify progress ignored by download bar")
    try checkEqual(wizard.visibleSteps.map { WizardStep.status($0.id, state: $0.state) }, ["Downloaded", "Installing", "Waiting"])

    feed(wizard, [
        #"{"event":"step","step":"patch","state":"done"}"#,
        #"{"event":"ready","step":"patch","state":"done","path":"/tmp/iso","disk":"/tmp/disk.img"}"#,
    ])
    try checkEqual(wizard.percent, 100)
    try checkEqual(wizard.readyPath, "/tmp/iso")
    try checkEqual(wizard.diskPath, "/tmp/disk.img")

    // Cached run keeps download bar hidden.
    let cached = Wizard()
    cached.autoBootVM = false
    feed(cached, [
        #"{"event":"step","step":"download","state":"done"}"#,
        #"{"event":"step","step":"verify","state":"done"}"#,
        #"{"event":"progress","step":"verify","received":4096,"total":4096}"#,
        #"{"event":"ready","step":"patch","state":"done","path":"/tmp/iso","disk":"/tmp/disk.img"}"#,
    ])
    try check(!cached.downloading, "cached ISO run never shows download bar")
    try checkEqual(cached.bytesLabel, "")

    // Cancel ignores trailing events and clears active spinner.
    let cancelled = Wizard()
    cancelled.autoBootVM = false
    feed(cancelled, [
        #"{"event":"step","step":"download","state":"now"}"#,
        #"{"event":"progress","step":"download","received":1024,"total":4096}"#,
    ])
    cancelled.cancel()
    try check(cancelled.cancelled)
    try checkEqual(cancelled.phase, .cancelled)
    try check(!cancelled.downloading)
    feed(cancelled, [#"{"event":"ready","step":"patch","state":"done","path":"/tmp/iso","disk":"/tmp/disk.img"}"#])
    try checkEqual(cancelled.readyPath, nil, "events after cancel are ignored")

    // Unexpected non-zero exit fails active step cleanly.
    let crashed = Wizard()
    crashed.autoBootVM = false
    feed(crashed, [#"{"event":"step","step":"sums","state":"now"}"#])
    crashed.handleWorkerExitCode(1)
    try checkEqual(crashed.phase, .failed)
    try checkEqual(crashed.visibleSteps.first?.state, "fail")
}

func testWorkerLibraryAndSession() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    try check(!SupportDir.snapshotReady, "empty dir has no snapshot")
    try check(!SupportDir.goldenReady, "empty dir has no golden image")

    let library = LibraryModel()
    library.offerFirstName()
    try check(!library.naming, "opening main window never forces a VM prompt")
    try check(!library.snapshotReady, "library starts with snapshotReady == false before wizard finishes")

    // Build a valid snapshot and save via real Rust worker.
    let snapDisk = support.appendingPathComponent("snapshots/debian/disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: support.appendingPathComponent("snapshots/debian/nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))

    let snapErr = Worker.snapshot(dir: support)
    try checkEqual(snapErr, nil, "snapshot succeeds after SSH proof")
    try check(SupportDir.snapshotReady)
    try check(SupportDir.goldenReady)

    // Even while Welcome window is closed, posting "prepare" flips library.snapshotReady = true synchronously
    // so opening the main window renders Virtual Machine Manager directly without flashing Welcome again.
    NotificationCenter.default.post(name: .libraryDidChange, object: "prepare")
    try check(library.snapshotReady, "posting prepare updates LibraryModel.snapshotReady while Welcome is closed")

    // Wizard finish asks for the first VM name once, and only when machines is empty.
    // Even while Welcome is closed, posting "prepare" updates LibraryModel.snapshotReady synchronously
    // so reopening the main window skips Welcome splash immediately on the first frame.
    let detachedLibrary = LibraryModel()
    try check(!detachedLibrary.snapshotReady || SupportDir.goldenReady, "baseline check")
    LibraryModel.noteWizardAsk()
    library.offerFirstName()
    try check(library.naming, "wizard completion prompts for first VM name")
    try check(library.draftName.hasPrefix("My Debian "), "askName synchronously populates suggested name from Rust")
    library.cancelName()
    library.offerFirstName()
    try check(!library.naming, "prompt is one-shot")

    // Clone two VMs via real Rust worker.
    guard case .success(let alphaDisk) = Worker.cloneMachine(dir: support, name: "Alpha") else {
        throw CheckError(description: "failed to clone Alpha")
    }
    guard case .success(let betaDisk) = Worker.cloneMachine(dir: support, name: "Beta") else {
        throw CheckError(description: "failed to clone Beta")
    }
    library.refresh()
    try checkEqual(library.machines.map(\.name), ["Alpha", "Beta"])

    let alphaMAC = Guest.macString(for: URL(fileURLWithPath: alphaDisk))
    let betaMAC = Guest.macString(for: URL(fileURLWithPath: betaDisk))
    try check(alphaMAC?.hasPrefix("02:56:4d:4d:") == true, "Rust worker derives Alpha MAC")
    try check(betaMAC?.hasPrefix("02:56:4d:4d:") == true, "Rust worker derives Beta MAC")
    try check(alphaMAC != betaMAC, "distinct clones get distinct MACs")

    let alphaMIDData = try Data(contentsOf: URL(fileURLWithPath: alphaDisk).deletingLastPathComponent().appendingPathComponent("machine-id"))
    let betaMIDData = try Data(contentsOf: URL(fileURLWithPath: betaDisk).deletingLastPathComponent().appendingPathComponent("machine-id"))
    let alphaMID = VZGenericMachineIdentifier(dataRepresentation: alphaMIDData)
    let betaMID = VZGenericMachineIdentifier(dataRepresentation: betaMIDData)
    try check(alphaMID != nil && betaMID != nil, "Rust worker generates valid VZGenericMachineIdentifier bplist")
    try check(alphaMID != betaMID, "distinct clones get distinct VZGenericMachineIdentifiers")

    // Hardware & disk resize round-trip through Swift -> Rust worker.
    let saveErr = GuestHardware.save(beside: URL(fileURLWithPath: alphaDisk), cpu: 2, memoryGB: 2)
    try checkEqual(saveErr, nil)
    let loadedHW = GuestHardware.load(beside: URL(fileURLWithPath: alphaDisk))
    try checkEqual(loadedHW.cpu, 2)
    try checkEqual(loadedHW.memoryGB, 2)

    let (resized, resizeErr) = Worker.resizeDisk(disk: URL(fileURLWithPath: alphaDisk), gb: 10)
    try checkEqual(resizeErr, nil)
    try checkEqual(resized?.current, 10)

    // Rename preserves stable Machine.key and session identity.
    let alphaKeyBefore = library.machines.first { $0.disk == alphaDisk }?.key
    let alphaSession = library.session(for: alphaDisk)
    library.askRename(alphaDisk)
    library.draftName = "Alpha Renamed"
    library.createNamed()
    for _ in 0..<40 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    let renamedDisk = support.appendingPathComponent("machines/Alpha Renamed/disk.img").path
    let alphaKeyAfter = library.machines.first { $0.disk == renamedDisk }?.key
    try checkEqual(alphaKeyBefore, alphaKeyAfter, "rename preserves stable window key")
    try check(library.session(for: renamedDisk) === alphaSession, "rename preserves live GuestSession")

    // Subscribe to detailSlot.objectWillChange like SwiftUI's @ObservedObject and verify channel-forwarded VM deletion.
    var slotEvents = 0
    let slotWatcher = library.detailSlot.objectWillChange.sink { _ in slotEvents += 1 }
    defer { slotWatcher.cancel() }

    // Deleting the currently selected VM delivers updates over GuestSlot's channel without re-entrant crash.
    library.selected = betaDisk
    library.askDelete(betaDisk)
    library.confirmDelete()
    for _ in 0..<40 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    pumpMainRunLoop(0.05)
    try checkEqual(library.machines.map(\.name), ["Alpha Renamed"])
    try checkEqual(library.selected, renamedDisk, "deleting selected VM selects remaining VM without crashing")
    try check(slotEvents > 0, "GuestSlot AsyncStream channel delivered selection update")

    // Also verify deleting a non-selected VM when selection moves before confirmation, and deleting the final VM.
    guard case .success(let gammaDisk) = Worker.cloneMachine(dir: support, name: "Gamma") else {
        throw CheckError(description: "failed to clone Gamma")
    }
    library.refresh()
    library.selected = renamedDisk
    library.askDelete(gammaDisk)
    library.selected = renamedDisk
    library.confirmDelete()
    for _ in 0..<40 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    try checkEqual(library.machines.map(\.name), ["Alpha Renamed"])

    // Pause markers & single-click guard / screen handoff on GuestSession + InstallerVMView.
    let session = library.session(for: renamedDisk)
    session.holdClone(renamedDisk)
    try check(session.stopped)
    try check(!session.paused)
    try check(!session.pausing)
    try check(!session.starting)
    try check(!session.stopping)
    session.pauseGuest()
    try check(!session.pausing, "cannot start pausing while stopped")

    let epochBefore = session.screenEpoch
    session.claimScreen()
    try checkEqual(session.screenEpoch, epochBefore + 1)

    let previewView = InstallerVMView(frame: NSRect(origin: .zero, size: Guest.thumbnail))
    let dummyArea = NSTrackingArea(
        rect: previewView.bounds,
        options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
        owner: previewView,
        userInfo: nil
    )
    previewView.addTrackingArea(dummyArea)
    previewView.updateTrackingAreas()
    let childView = NSView(frame: previewView.bounds)
    childView.addTrackingArea(dummyArea)
    previewView.addSubview(childView)
    try check(!previewView.capturesSystemKeys)
    try check(!previewView.acceptsFirstResponder)
    try check(!previewView.becomeFirstResponder())
    try check(previewView.trackingAreas.isEmpty, "preview must never register tracking areas")
    try check(childView.trackingAreas.isEmpty, "preview strips child tracking areas")
    try check(previewView.hitTest(NSPoint(x: 10, y: 10)) == nil)
    try check(previewView.virtualMachine == nil)
}

func relativeWindowOrder(_ windows: [NSWindow]) -> [String] {
    let tracked = Set(windows.map(\.windowNumber))
    let numbers = NSWindow.windowNumbers(options: [.allApplications]) ?? []
    return numbers
        .filter { tracked.contains($0.intValue) }
        .compactMap { num in windows.first { $0.windowNumber == num.intValue }?.title }
}

func testInstallerPreviewDoesNotStealTopWindow() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let quickStart = NSWindow(
        contentRect: NSRect(x: 100, y: 100, width: 440, height: 640),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    quickStart.isReleasedWhenClosed = false
    quickStart.title = "Quick Start"
    let hostView = NSView(frame: quickStart.contentView?.bounds ?? .zero)
    quickStart.contentView = hostView

    let topWin = NSWindow(
        contentRect: NSRect(x: 140, y: 140, width: 520, height: 380),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    topWin.isReleasedWhenClosed = false
    topWin.title = "Top Window"

    quickStart.orderBack(nil)
    topWin.order(.above, relativeTo: quickStart.windowNumber)

    let wizard = Wizard()
    wizard.phase = .installing
    wizard.openInstallerWindow()
    let coordinator = wizard.installerCoordinator
    defer {
        coordinator.close()
        topWin.close()
        quickStart.close()
    }

    let previewView = coordinator.ensureWindow(host: hostView)
    guard let installer = coordinator.window else {
        throw CheckError(description: "Installer preview window was not created")
    }
    try check(installer.isVisible, "Installer preview window is visible")
    let visible = WindowMetrics.visibleFrame(for: installer)
    try checkEqual(
        installer.frame,
        visible,
        "Installer preview defaults to screen visibleFrame: \(installer.frame) vs \(visible)"
    )
    try check(quickStart.isVisible, "Opening Installer preview keeps Quick start open")
    try checkEqual(installer.level, .normal, "Installer preview stays in normal window level instead of floating")
    try checkEqual(installer.tabbingMode, .disallowed, "Installer preview never auto-tabs into Quick start")
    try check(!installer.isRestorable, "Installer preview is not persisted across app launches")
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Installer", "Quick Start"],
        "Opening Installer preview puts it above Quick start without stealing Top Window"
    )

    // Verify scanout thumbnail mirroring keeps the inline preview populated while popup owns the VM view.
    previewView.wantsLayer = true
    let fakeScanout = CALayer()
    if let png = try? makeSolidPNG(color: .blue),
       let rep = NSBitmapImageRep(data: png),
       let cg = rep.cgImage {
        fakeScanout.contents = cg
        previewView.layer?.addSublayer(fakeScanout)
    }
    coordinator.sampleMirror()
    try check(wizard.thumbnailMirror.image != nil, "Popup scanout mirrors live frames into Quick start thumbnail")
    try checkEqual(wizard.thumbnailMirror.image?.size, Guest.thumbnail)

    // Because level is .normal, Quick start can rise above Installer when clicked.
    quickStart.order(.above, relativeTo: installer.windowNumber)
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Quick Start", "Installer"],
        "Quick start can freely rise above Installer preview"
    )

    // Subsequent background sync passes (e.g. partition -> ssh VM swap) must never reorder Installer to the front.
    _ = coordinator.ensureWindow(host: hostView)
    try check(quickStart.isVisible, "Quick start stays open across Installer sync passes")
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Quick Start", "Installer"],
        "Re-syncing Installer preview preserves existing window z-order"
    )

    let tokenBefore = wizard.installerRaiseToken
    wizard.openInstallerWindow()
    try checkEqual(wizard.installerRaiseToken, tokenBefore + 1)
    coordinator.raiseAboveQuickStart(host: hostView)
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Installer", "Quick Start"],
        "Clicking thumbnail again raises Installer above Quick start without stealing Top Window"
    )

    installer.close()
    pumpMainRunLoop(0.05)
    try check(!wizard.showInstallerWindow, "Closing Installer preview resets showInstallerWindow")
    try check(wizard.thumbnailMirror.image == nil, "Closing Installer preview clears mirror image")
    try check(quickStart.isVisible, "Quick start stays open after closing Installer")
    try checkEqual(
        relativeWindowOrder([topWin, quickStart]),
        ["Top Window", "Quick Start"],
        "Quick start stays below Top Window"
    )
}

func testPreviewWindowAndClickLifecycle() throws {
    guard ProcessInfo.processInfo.environment["VMM_VZ_TESTS"] == "1" else {
        return
    }
    _ = NSApplication.shared

    // 1. Deallocating InstallerVMView after window attachment/detachment must never form [weak self] in dealloc.
    autoreleasepool {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 150),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        var transient: InstallerVMView? = InstallerVMView(frame: NSRect(origin: .zero, size: Guest.thumbnail))
        win.contentView = transient
        pumpMainRunLoop(0.03)
        win.contentView = nil
        transient = nil
    }
    pumpMainRunLoop(0.03)

    // 2. When signed with com.apple.security.virtualization, exercise full QuickStart thumbnail -> click panel -> close -> reopen!
    let support = SupportDir.url.appendingPathComponent("click-repro", isDirectory: true)
    try? FileManager.default.removeItem(at: support)
    let cache = support.appendingPathComponent("cache", isDirectory: true)
    let installer = support.appendingPathComponent("installer", isDirectory: true)
    let snap = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: installer, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: snap, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let isoURL = cache.appendingPathComponent("fake.iso")
    let bootISO = installer.appendingPathComponent("boot.iso")
    let preseedIMG = installer.appendingPathComponent("preseed.img")
    let diskURL = snap.appendingPathComponent("disk.img")
    for url in [isoURL, bootISO, preseedIMG, diskURL] {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: 16 * 1024 * 1024)
        try fh.close()
    }

    guard (try? Guest.boot(disk: diskURL, pointer: false)) != nil else {
        // Running without hypervisor entitlement (e.g. inside restricted sandbox); skip live VZ boot portion.
        return
    }

    let wizard = Wizard()
    wizard.phase = .downloading
    let host = NSHostingView(rootView: QuickStart(wizard: wizard))
    host.frame = NSRect(x: 0, y: 0, width: 440, height: 640)
    let win = NSWindow(
        contentRect: host.frame,
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    win.isReleasedWhenClosed = false
    win.title = "Quick Start"
    win.contentView = host
    win.orderBack(nil)

    let topWin = NSWindow(
        contentRect: NSRect(x: 80, y: 80, width: 480, height: 360),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    topWin.isReleasedWhenClosed = false
    topWin.title = "Top Window"
    topWin.order(.above, relativeTo: win.windowNumber)
    pumpMainRunLoop(0.05)

    feed(wizard, [
        #"{"event":"ready","step":"patch","state":"done","path":"\#(isoURL.path)","disk":"\#(diskURL.path)"}"#,
    ])
    try check(wizard.machine != nil, "wizard booted installer VM")
    pumpMainRunLoop(0.08)
    try checkEqual(findViews(of: InstallerVMView.self, in: host).count, 1, "inline thumbnail view exists before click")

    wizard.openInstallerWindow()
    pumpMainRunLoop(0.08)
    guard let previewWin = NSApp.windows.first(where: { $0.title == "Installer" && $0.isVisible }) else {
        throw CheckError(description: "clicking thumbnail did not open Installer window")
    }
    try check(win.isVisible, "clicking Installer button on Quick start keeps Quick start window open")
    try checkEqual(findViews(of: InstallerVMView.self, in: host).count, 1, "inline thumbnail stays mounted after opening popup")
    try checkEqual(previewWin.level, .normal, "live Installer window uses normal window level")
    try checkEqual(
        relativeWindowOrder([topWin, win, previewWin]),
        ["Top Window", "Installer", "Quick Start"],
        "live Installer preview opens above Quick start without stealing Top Window"
    )

    win.order(.above, relativeTo: previewWin.windowNumber)
    wizard.headline = "Still installing Debian."
    pumpMainRunLoop(0.06)
    try check(win.isVisible, "Quick start stays open during Wizard updates")
    try checkEqual(
        relativeWindowOrder([topWin, win, previewWin]),
        ["Top Window", "Quick Start", "Installer"],
        "live Installer preview does not steal top window on Wizard updates"
    )

    wizard.openInstallerWindow()
    pumpMainRunLoop(0.08)
    try checkEqual(
        relativeWindowOrder([topWin, win, previewWin]),
        ["Top Window", "Installer", "Quick Start"],
        "clicking thumbnail again brings Installer back above Quick start"
    )

    previewWin.close()
    pumpMainRunLoop(0.08)
    try check(!wizard.showInstallerWindow, "closing Installer panel resets showInstallerWindow")
    try check(win.isVisible, "Quick start stays open when closing Installer panel")

    wizard.openInstallerWindow()
    pumpMainRunLoop(0.08)
    try check(win.isVisible, "clicking Installer again keeps Quick start open")
    try check(NSApp.windows.contains(where: { $0.title == "Installer" && $0.isVisible }), "Installer reopened")

    wizard.stopAll()
    topWin.close()
    win.contentView = nil
    win.close()
    pumpMainRunLoop(0.05)
}

func findViews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
    var result: [T] = []
    if let match = root as? T {
        result.append(match)
    }
    for sub in root.subviews {
        result.append(contentsOf: findViews(of: type, in: sub))
    }
    return result
}

func makeSolidPNG(color: NSColor) throws -> Data {
    let img = NSImage(size: NSSize(width: 64, height: 64))
    img.lockFocus()
    color.setFill()
    NSRect(x: 0, y: 0, width: 64, height: 64).fill()
    img.unlockFocus()
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        throw CheckError(description: "could not encode solid PNG")
    }
    return png
}

func testSavedStateIsolationAcrossVMViews() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }
    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    let snapDisk = snapDir.appendingPathComponent("disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    guard case .success(let diskA) = Worker.cloneMachine(dir: support, name: "Alpha"),
          case .success(let diskB) = Worker.cloneMachine(dir: support, name: "Beta") else {
        throw CheckError(description: "failed to clone Alpha and Beta")
    }

    let dirA = URL(fileURLWithPath: diskA).deletingLastPathComponent()
    try Data("vz-a".utf8).write(to: dirA.appendingPathComponent("paused.vzvmsave"))
    try makeSolidPNG(color: .red).write(to: dirA.appendingPathComponent("paused.png"))
    try checkEqual(Worker.markPaused(disk: URL(fileURLWithPath: diskA)), nil)

    let library = LibraryModel()
    library.refresh()
    try checkEqual(library.selected, nil, "headless LibraryModel.refresh() leaves selection nil before window mounts")
    let sessionA = library.session(for: diskA)
    let sessionB = library.session(for: diskB)

    let wizard = Wizard()
    let hc = NSHostingController(rootView: Welcome(library: library, wizard: wizard))
    let win = NSWindow(contentViewController: hc)
    win.isReleasedWhenClosed = false
    win.setContentSize(NSSize(width: 1100, height: 720))

    func activePanes() -> [GuestPane] {
        guard let cv = win.contentView else { return [] }
        return findViews(of: GuestPane.self, in: cv.superview ?? cv)
    }

    var caught: Error?
    let finish: () -> Void = {
        win.orderOut(nil)
        app.stop(nil)
        if let ev = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ) {
            app.postEvent(ev, atStart: true)
        }
    }

    DispatchQueue.main.async {
        win.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            do {
                try checkEqual(library.selected, diskA, "Workspace window auto-selects first VM on launch")
                try checkEqual(activePanes().count, 1, "Workspace window mounts GuestPane for first VM on launch")
                library.selected = diskA
            } catch {
                caught = error
                finish()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            do {
                let p1 = activePanes()
                try checkEqual(p1.count, 1, "one GuestPane in Welcome")
                try check(!p1[0].still.isHidden && p1[0].still.image != nil, "paused Alpha shows preview")
                try check(p1[0].boundSession === sessionA && sessionA.activePane === p1[0])

                // Switch to unpaused Beta: Alpha's saved state must not jump into Beta's view.
                library.selected = diskB
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    do {
                        let p2 = activePanes()
                        try check(p2[0].still.isHidden && p2[0].still.image == nil, "Beta clears Alpha's pause preview")
                        try check(p2[0].screen.isHidden && p2[0].screen.alphaValue == 0, "unstarted VM hides VZVirtualMachineView so prior Metal frame cannot linger")
                        try check(p2[0].boundSession === sessionB && sessionA.activePane == nil)

                        // Verify sublayer scanout capture + clearScreen() isolation when switching away from a VM view.
                        let liveScreen = p2[0].screen
                        liveScreen.wantsLayer = true
                        let scanoutLayer = CALayer()
                        if let png = try? makeSolidPNG(color: .blue),
                           let rep = NSBitmapImageRep(data: png),
                           let cg = rep.cgImage {
                            scanoutLayer.contents = cg
                            liveScreen.layer?.addSublayer(scanoutLayer)
                            try check(liveScreen.cachedPixels() != nil, "cachedPixels extracts scanout layer image")
                        }
                        p2[0].clearScreen()
                        try check(scanoutLayer.contents == nil, "clearScreen wipes residual scanout layer contents")
                        try check(p2[0].screen.isHidden && p2[0].screen.alphaValue == 0, "screen stays hidden while VM is not running")

                        // Pause Beta without a preview PNG, then switch Alpha -> Beta.
                        let dirB = URL(fileURLWithPath: diskB).deletingLastPathComponent()
                        try Data("vz-b".utf8).write(to: dirB.appendingPathComponent("paused.vzvmsave"))
                        try checkEqual(Worker.markPaused(disk: URL(fileURLWithPath: diskB)), nil)
                        library.refresh()
                        library.selected = diskA
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            do {
                                try check(!activePanes()[0].still.isHidden && activePanes()[0].still.image != nil)
                                library.selected = diskB
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                    do {
                                        let p4 = activePanes()
                                        try check(p4[0].still.isHidden && p4[0].still.image == nil, "paused Beta without PNG never keeps Alpha's preview")
                                        sessionA.showScreen()
                                        try check(p4[0].boundSession === sessionB && p4[0].still.image == nil)

                                        // Rename Alpha -> Gamma via Worker, clone new Alpha, and select rows via NSTableView.
                                        guard case .success(let diskGamma) = Worker.renameMachine(dir: support, disk: diskA, name: "Gamma"),
                                              case .success(let diskNewAlpha) = Worker.cloneMachine(dir: support, name: "Alpha") else {
                                            throw CheckError(description: "failed to rename Alpha or clone new Alpha")
                                        }
                                        library.refresh()
                                        library.selected = diskGamma
                                        try checkEqual(Set(library.machines.map(\.key)).count, 3, "renamed + recreated machines keep distinct Rust keys")

                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                            do {
                                                try checkEqual(library.selected, diskGamma, "Gamma stays selected after refresh")
                                                try check(!activePanes()[0].still.isHidden && activePanes()[0].still.image != nil)
                                                library.appear()
                                                try checkEqual(library.selected, diskGamma, "appear() never jumps away from renamed VM")

                                                library.selected = diskNewAlpha
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                                    do {
                                                        try checkEqual(library.selected, diskNewAlpha, "selecting new Alpha switches active browser tab to new Alpha")
                                                        let panesNow = activePanes()
                                                        let newAlphaSession = library.session(for: diskNewAlpha)
                                                        try check(
                                                            panesNow[0].still.isHidden && panesNow[0].still.image == nil && panesNow[0].screen.isHidden && panesNow[0].screen.alphaValue == 0 && panesNow[0].boundSession === newAlphaSession,
                                                            "Gamma's saved state never jumps into new Alpha"
                                                        )
                                                    } catch { caught = error }
                                                    finish()
                                                }
                                            } catch { caught = error; finish() }
                                        }
                                    } catch { caught = error; finish() }
                                }
                            } catch { caught = error; finish() }
                        }
                    } catch { caught = error; finish() }
                }
            } catch { caught = error; finish() }
            }
        }
    }
    app.run()
    if let caught {
        throw caught
    }
}

func testCollapsedSidebarPauseSnapshotNoDoubleRender() throws {
    _ = NSApplication.shared

    // Collapsed sidebar gives GuestPane a pillarboxed frame (1100 x 668, aspect > 16:10).
    let pane = GuestPane(frame: NSRect(x: 0, y: 0, width: 1100, height: 668))
    pane.layoutSubtreeIfNeeded()
    pane.layer?.displayIfNeeded()
    pane.still.layer?.displayIfNeeded()

    // Simulate a 24-bit guest XRGB8888 scanout stored in BGRA with X/alpha == 0 (Debian blue screen).
    let width = Guest.scanout.width
    let height = Guest.scanout.height
    var raw = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<(width * height) {
        raw[i * 4 + 0] = 210 // Blue
        raw[i * 4 + 1] = 90  // Green
        raw[i * 4 + 2] = 25  // Red
        raw[i * 4 + 3] = 0   // Unused X byte == 0 (must NOT turn blue into transparent/black!)
    }
    let bgraUnpremultiplied = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue)
    )
    guard let provider = CGDataProvider(data: Data(raw) as CFData),
          let scanoutCG = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: width * 4,
              space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: bgraUnpremultiplied,
              provider: provider,
              decode: nil,
              shouldInterpolate: true,
              intent: .defaultIntent
          ) else {
        throw CheckError(description: "could not create XRGB8888 BGRA CGImage")
    }

    // Add a small 64x64 cursor sublayer before the 1280x800 scanout sublayer to verify largest-layer selection.
    let cursorLayer = CALayer()
    if let cursorPNG = try? makeSolidPNG(color: .black),
       let rep = NSBitmapImageRep(data: cursorPNG),
       let cursorCG = rep.cgImage {
        cursorLayer.contents = cursorCG
    }
    let scanoutLayer = CALayer()
    scanoutLayer.contents = scanoutCG
    pane.screen.wantsLayer = true
    pane.screen.layer?.addSublayer(cursorLayer)
    pane.screen.layer?.addSublayer(scanoutLayer)

    guard let captured = pane.screen.cachedPixels() else {
        throw CheckError(description: "cachedPixels returned nil for XRGB8888 scanout sublayer")
    }
    try checkEqual(
        captured.size,
        CGSize(width: CGFloat(Guest.scanout.width), height: CGFloat(Guest.scanout.height)),
        "cachedPixels preserves native 16:10 scanout size instead of stretched collapsed-sidebar bounds or 64x64 cursor"
    )

    pane.show(captured)
    pane.syncMachine()
    for sub in pane.still.subviews {
        sub.wantsLayer = true
        sub.layer?.displayIfNeeded()
    }
    try check(pane.still.layer?.contents == nil, "still backing layer never holds a stretched duplicate image")

    func sample(_ x: CGFloat, _ y: CGFloat) throws -> [UInt8] {
        var px: [UInt8] = [0, 0, 0, 0]
        guard let ctx = CGContext(
            data: &px,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CheckError(description: "could not create sample CGContext")
        }
        ctx.translateBy(x: -x, y: -y)
        pane.still.layer?.render(in: ctx)
        return px
    }

    let leftBar = try sample(5, 334)
    let rightBar = try sample(1095, 334)
    let center = try sample(550, 334)
    try check(leftBar[0] == 0 && leftBar[1] == 0 && leftBar[2] == 0, "left pillarbox stays black without background snapshot bleed: \(leftBar)")
    try check(rightBar[0] == 0 && rightBar[1] == 0 && rightBar[2] == 0, "right pillarbox stays black without background snapshot bleed: \(rightBar)")
    try check(center[2] > 180 && center[0] < 60, "center preserves opaque blue guest screen instead of turning black: \(center)")
}

func testWindowDefaultFramesAndWelcomeCentering() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    // 1. Welcome splash window centers in visibleFrame even if initially placed off-center / oversized.
    let library = LibraryModel()
    try check(!library.snapshotReady && library.machines.isEmpty, "starts in splash mode")
    let wizard = Wizard()
    wizard.autoBootVM = false

    let welcomeWin = NSWindow(
        contentRect: NSRect(x: 12, y: 18, width: 1100, height: 720),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )
    welcomeWin.isReleasedWhenClosed = false
    welcomeWin.contentView = NSHostingView(rootView: Welcome(library: library, wizard: wizard))
    welcomeWin.orderBack(nil)
    pumpMainRunLoop(0.08)

    let visWelcome = WindowMetrics.visibleFrame(for: welcomeWin)
    let expectedWelcomeX = round(visWelcome.minX + (visWelcome.width - welcomeWin.frame.width) / 2)
    let expectedWelcomeY = round(visWelcome.minY + (visWelcome.height - welcomeWin.frame.height) / 2)
    try checkEqual(welcomeWin.title, "Set Up Debian 13")
    try check(!welcomeWin.styleMask.contains(.resizable), "First-run setup card is non-resizable")
    try check(abs(welcomeWin.frame.origin.x - expectedWelcomeX) <= 1, "Setup window centered horizontally: \(welcomeWin.frame) vs \(visWelcome)")
    try check(abs(welcomeWin.frame.origin.y - expectedWelcomeY) <= 1, "Setup window centered vertically: \(welcomeWin.frame) vs \(visWelcome)")

    // 2. Quick start window defaults to full visibleFrame (screen area above Dock / below menu bar).
    let qsWizard = Wizard()
    qsWizard.phase = .downloading // prevent spawning worker process on appear
    let qsWin = NSWindow(
        contentRect: NSRect(x: 40, y: 40, width: 440, height: 640),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )
    qsWin.isReleasedWhenClosed = false
    qsWin.contentView = NSHostingView(rootView: QuickStart(wizard: qsWizard))
    qsWin.orderBack(nil)
    pumpMainRunLoop(0.08)

    let visQS = WindowMetrics.visibleFrame(for: qsWin)
    try checkEqual(qsWin.frame, visQS, "Quick start defaults to full visibleFrame: \(qsWin.frame) vs \(visQS)")

    // 3. Transitioning Welcome -> Virtual Machine Manager library expands to full visibleFrame.
    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    try writePartitionedDisk(at: snapDir.appendingPathComponent("disk.img"), gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    NotificationCenter.default.post(name: .libraryDidChange, object: "prepare")
    let titleDeadline = Date().addingTimeInterval(1.0)
    while welcomeWin.title != "Virtual Machine Manager" && Date() < titleDeadline {
        pumpMainRunLoop(0.02)
    }

    let visMain = WindowMetrics.visibleFrame(for: welcomeWin)
    try checkEqual(welcomeWin.title, "Virtual Machine Manager")
    try check(welcomeWin.styleMask.contains(.resizable), "Library main window is resizable")
    try checkEqual(welcomeWin.frame, visMain, "Main window expands to full visibleFrame: \(welcomeWin.frame) vs \(visMain)")

    // 4. Opening Main window directly in library mode (even from 1100x720 or already at visibleFrame)
    //    defaults to full visibleFrame, spans fullSizeContentView edge-to-edge, and keeps transparent
    //    titlebar chrome even if SwiftUI's WindowGroup ToolbarBridge asynchronously resets window properties.
    func collectTopBarDragRects(in view: NSView) -> [NSRect] {
        var rects: [NSRect] = []
        if view is WindowDragHandle.DragView {
            rects.append(view.convert(view.bounds, to: nil))
        }
        for sub in view.subviews {
            rects.append(contentsOf: collectTopBarDragRects(in: sub))
        }
        return rects
    }

    guard case .success = Worker.cloneMachine(dir: support, name: "TopBarVM") else {
        throw CheckError(description: "failed to clone TopBarVM")
    }
    let directLib = LibraryModel()
    directLib.refresh()
    let directMain = NSWindow(
        contentRect: NSRect(x: 60, y: 60, width: 1100, height: 720),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )
    directMain.isReleasedWhenClosed = false
    directMain.contentView = NSHostingView(rootView: Welcome(library: directLib, wizard: wizard))
    directMain.orderBack(nil)
    pumpMainRunLoop(0.08)
    let expectedMainFrame = WindowMetrics.visibleFrame(for: directMain)
    try checkEqual(directMain.frame, expectedMainFrame, "Direct library launch defaults to full visibleFrame")
    try check(directMain.styleMask.contains(.fullSizeContentView), "Library window keeps .fullSizeContentView")
    try check(directMain.titlebarAppearsTransparent, "Library window keeps transparent titlebar on startup")
    try checkEqual(directMain.titleVisibility, .hidden, "Library window hides system title text")
    try checkEqual(
        directMain.contentView?.frame.height,
        directMain.frame.height,
        "NSHostingView spans full window height including 50pt top bar"
    )
    if let cv = directMain.contentView {
        cv.layoutSubtreeIfNeeded()
        let dragRects = collectTopBarDragRects(in: cv)
        try checkEqual(dragRects.count, 2, "Sidebar 50pt top bar and main 50pt top bar are both mounted")
        for rect in dragRects {
            try check(
                abs(rect.maxY - directMain.frame.height) <= 1.0,
                "Top bar aligns flush with top of window instead of shifting below titlebar: \(rect) vs height \(directMain.frame.height)"
            )
        }
    }

    // Simulate SwiftUI WindowGroup / ToolbarBridge overwriting titlebar properties afterdidAttachWindow.
    directMain.titlebarAppearsTransparent = false
    directMain.titleVisibility = .visible
    directMain.toolbar = nil
    pumpMainRunLoop(0.02)
    try check(directMain.titlebarAppearsTransparent, "ChromeView KVO immediately restores transparent titlebar")
    try checkEqual(directMain.titleVisibility, .hidden, "ChromeView KVO immediately restores hidden titleVisibility")
    try check(directMain.toolbar != nil, "ChromeView KVO immediately restores stationary unified toolbar")
    try checkEqual(directMain.toolbar?.showsBaselineSeparator, false, "Restored toolbar hides baseline separator")

    // Pre-sized window already at visibleFrame (matching WindowGroup .defaultSize / restored frame).
    let preSizedStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    let preSizedContent = NSWindow.contentRect(forFrameRect: expectedMainFrame, styleMask: preSizedStyle)
    let restoredMain = NSWindow(
        contentRect: preSizedContent,
        styleMask: preSizedStyle,
        backing: .buffered,
        defer: false
    )
    restoredMain.isReleasedWhenClosed = false
    restoredMain.contentView = NSHostingView(rootView: BrowserWindow(library: directLib, initialMachineKey: directLib.machines.first?.key))
    restoredMain.orderBack(nil)
    pumpMainRunLoop(0.08)
    try checkEqual(
        restoredMain.contentView?.frame.height,
        restoredMain.frame.height,
        "Pre-sized workspace window expands contentView across full window height"
    )
    try check(restoredMain.titlebarAppearsTransparent, "Pre-sized workspace window keeps transparent titlebar")

    restoredMain.contentView = nil
    restoredMain.close()
    directMain.contentView = nil
    directMain.close()
    qsWin.contentView = nil
    qsWin.close()
    welcomeWin.contentView = nil
    welcomeWin.close()
    pumpMainRunLoop(0.05)
}

func testTerminalBufferAndPersistentShellSessions() throws {
    let buf = TerminalBuffer(cols: 40, rows: 6)

    // 1. OSC window title + SGR 256/TrueColor + bold + CR progress overwrite + BS
    buf.feed("\u{1b}]0;debian@vm: ~/app\u{07}")
    try checkEqual(buf.windowTitle, "debian@vm: ~/app", "OSC 0 sets terminal window title")
    buf.feed("\u{1b}]777;vmm-shell;bash\u{07}")
    try checkEqual(buf.shellName, "bash", "OSC 777 vmm-shell sets terminal shell name")

    buf.feed("Progress: 10%\rProgress: \u{1b}[1;38;2;80;220;120m100%\u{1b}[0m!\u{08}?")
    try checkEqual(buf.plainText(), "Progress: 100%?", "CR overwrite and BS edit line cleanly")
    try checkEqual(buf.grid[0][10].fg, .rgb(80, 220, 120), "TrueColor foreground parsed")
    try check(buf.grid[0][10].style.contains(.bold), "Bold SGR parsed")

    // 2. DEC special graphics box-drawing charset (`ESC ( 0` ... `ESC ( B`)
    buf.feed("\r\n\u{1b}(0lqqk\u{1b}(B")
    let lines = buf.plainText().components(separatedBy: "\n")
    try checkEqual(lines.count, 2)
    try checkEqual(lines[1], "┌──┐", "DEC graphics box-drawing maps lqqk to ┌──┐")

    // 3. Alternate screen (`?1049h` / `?1049l`) + `?1h` app cursor + `?2004h` bracketed paste
    buf.feed("\u{1b}[?1049h\u{1b}[?1h\u{1b}[?2004h\u{1b}[2;3HALT_TUI")
    try check(buf.inAltScreen, "entered alternate screen")
    try check(buf.applicationCursorKeys, "enabled DECCKM application cursor keys")
    try check(buf.bracketedPaste, "enabled bracketed paste")
    try check(buf.plainText().contains("ALT_TUI") && !buf.plainText().contains("Progress:"), "alt screen isolates TUI")

    buf.feed("\u{1b}[?2004l\u{1b}[?1l\u{1b}[?1049l")
    try check(!buf.inAltScreen && !buf.applicationCursorKeys && !buf.bracketedPaste, "exited alt screen and modes")
    try checkEqual(buf.plainText(), "Progress: 100%?\n┌──┐", "leaving alt screen restores primary screen intact")

    // 4. Scrollback capture & range text selection
    for i in 1...8 {
        buf.feed("\r\nrow-\(i)")
    }
    try check(buf.scrollback.count >= 4, "scrolling lines pushed into scrollback")
    let selected = buf.text(from: GridPos(line: 0, col: 0), to: GridPos(line: 0, col: 8))
    try checkEqual(selected, "Progress", "range selection extracts scrollback slice")

    // 4b. DEL (0x7F) no-op, wide Emoji/CJK 2-column alignment, colon SGR subparameters, and DSR/DA1 replies
    let vt = TerminalBuffer(cols: 20, rows: 4)
    var replies: [String] = []
    vt.onReply = { replies.append($0) }
    vt.feed("AB\u{7f}C")
    try checkEqual(vt.plainText(), "ABC", "DEL (0x7F) in ground state is ignored without overwriting cell")
    vt.feed("\r\n🦀中!")
    try checkEqual(vt.cursorCol, 5, "wide emoji (2) + wide CJK (2) + '!' (1) = column 5")
    try check(vt.grid[1][1].isContinuation && vt.grid[1][3].isContinuation, "wide glyphs mark continuation cells")
    try checkEqual(vt.plainText(), "ABC\n🦀中!", "plainText omits continuation padding cells")
    vt.feed("\u{1b}[4:3;38:2::40:180:240mU\u{1b}[4:0mN")
    try check(vt.grid[1][5].style.contains(.underline) && !vt.grid[1][5].style.contains(.italic), "4:3 curly underline enables underline without italic")
    try checkEqual(vt.grid[1][5].fg, .rgb(40, 180, 240), "ITU T.416 38:2::R:G:B TrueColor parsed")
    try check(!vt.grid[1][6].style.contains(.underline), "4:0 disables underline")
    vt.feed("\u{1b}[6n\u{1b}[5n\u{1b}[c")
    try checkEqual(replies, ["\u{1b}[2;8R", "\u{1b}[0n", "\u{1b}[?62;22c"], "DSR cursor/status and DA1 replies emitted")

    // Wide-glyph partial erase and narrow resize must never leave orphaned continuation cells.
    let wide = TerminalBuffer(cols: 10, rows: 2)
    wide.feed("🦀🦀🦀🦀🦀")
    wide.feed("\u{1b}[1;2H\u{1b}[1X") // erase continuation cell of first wide glyph
    try checkEqual(wide.grid[0][0].ch, " ", "erasing wide continuation clears leading cell")
    try check(!wide.grid[0][1].isContinuation, "erased continuation cell cleared")
    wide.resize(cols: 10, rows: 2)
    wide.clearScrollbackAndScreen()
    wide.feed("AAAA🦀") // wide glyph occupies cols 4..5; shrinking to 10->5 splits col 4
    let wideShrink = TerminalBuffer(cols: 12, rows: 2)
    wideShrink.feed("AAAAAAAAA🦀") // cols 9..10; shrink to 10 splits col 9
    wideShrink.resize(cols: 10, rows: 2)
    try checkEqual(wideShrink.grid[0][9].ch, " ", "shrinking terminal clears split wide glyph at right edge")

    // 4c. Reconnecting after pause/halt starts the new prompt on a fresh line and resets dirty modes
    let recon = TerminalBuffer(cols: 60, rows: 6)
    recon.prepareForNewSession()
    try checkEqual(recon.cursorRow, 0, "prepareForNewSession on empty buffer stays at row 0")
    try checkEqual(recon.cursorCol, 0, "prepareForNewSession on empty buffer stays at col 0")
    recon.feed("debian@my-debian-98t6:~$ ")
    recon.prepareForNewSession()
    recon.prepareForNewSession() // idempotent once on a blank line
    recon.feed("debian@my-debian-98t6:~$ ")
    try checkEqual(
        recon.plainText(),
        "debian@my-debian-98t6:~$\ndebian@my-debian-98t6:~$",
        "prepareForNewSession places reconnected prompt on a new line instead of next to the old prompt"
    )
    recon.feed("\u{1b}[?1049h\u{1b}[?25l\u{1b}[?1h\u{1b}[?2004hALT_SCREEN_TUI")
    recon.prepareForNewSession()
    try check(!recon.inAltScreen && recon.cursorVisible && !recon.applicationCursorKeys && !recon.bracketedPaste,
              "prepareForNewSession leaves alt screen and resets transient modes")
    recon.feed("debian@my-debian-98t6:~$ ")
    try checkEqual(
        recon.plainText(),
        "debian@my-debian-98t6:~$\ndebian@my-debian-98t6:~$\ndebian@my-debian-98t6:~$",
        "reconnecting after alt-screen pause resumes cleanly on a new primary line"
    )

    // 5. Persistent per-machine ShellSession across VM selection & rename in LibraryModel
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    try writePartitionedDisk(at: snapDir.appendingPathComponent("disk.img"), gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    guard case .success(let alphaDisk) = Worker.cloneMachine(dir: support, name: "Alpha"),
          case .success(let betaDisk) = Worker.cloneMachine(dir: support, name: "Beta") else {
        throw CheckError(description: "failed to clone VMs for shell persistence test")
    }

    let library = LibraryModel()
    library.refresh()
    library.selected = alphaDisk
    try checkEqual(library.detailSideTabsSlot.session.selectedTool, .shell, "Alpha starts on the Terminal tool")
    let alphaShell = library.shellSession(for: alphaDisk)
    alphaShell.terminal.feed("debian@alpha:~$ uname -r\r\n6.12-arm64")

    library.selected = betaDisk
    try checkEqual(library.detailSideTabsSlot.session.selectedTool, .shell, "Beta starts on the Terminal tool")
    let betaShell = library.shellSession(for: betaDisk)
    try check(betaShell !== alphaShell, "selecting Beta switches detailSideTabsSlot to Beta's shell")
    try checkEqual(betaShell.terminal.plainText(), "", "Beta shell starts clean")

    library.selected = alphaDisk
    try check(library.detailSideTabsSlot.session.primaryShellSession === alphaShell, "returning to Alpha preserves live ShellSession")
    try check(alphaShell.terminal.plainText().contains("6.12-arm64"), "Alpha terminal scrollback preserved across VM switches")

    guard case .success(let renamedDisk) = Worker.renameMachine(dir: support, disk: alphaDisk, name: "Alpha-Prod") else {
        throw CheckError(description: "failed to rename Alpha")
    }
    library.refresh()
    try check(library.shellSession(for: renamedDisk) === alphaShell, "renaming VM preserves ShellSession via stable Rust key")

    // 6. Machine IP is tracked on GuestSession and shown independently of whether SSH is available.
    let alphaGuest = library.session(for: renamedDisk)
    alphaGuest.stopped = false
    alphaGuest.applyResolvedAddress(GuestIP(ip: "192.168.64.210", sshReady: false))
    try checkEqual(alphaGuest.ip, "192.168.64.210", "GuestSession exposes IP before SSH is ready")
    try checkEqual(alphaGuest.sshReady, false, "GuestSession keeps sshReady false when SSH port is closed")

    alphaShell.error = "Connection refused"
    alphaShell.syncMachineAddress(disk: renamedDisk, ip: alphaGuest.ip, sshReady: alphaGuest.sshReady, autoConnect: true)
    try checkEqual(alphaShell.ip, "192.168.64.210", "Machine IP syncs even when SSH cannot connect")
    try check(!alphaShell.connected && !alphaShell.connecting, "Does not auto-connect SSH when sshReady is false")

    // Once Rust verifies SSH is genuinely ready after VM resume, transient error clears automatically.
    alphaShell.syncMachineAddress(disk: renamedDisk, ip: "192.168.64.211", sshReady: true, autoConnect: false)
    try checkEqual(alphaShell.ip, "192.168.64.211", "Updated post-resume IP syncs to ShellSession")
    try checkEqual(alphaShell.error, nil, "Verified sshReady clears transient pre-resume error")

    // While paused == true (even if stopped == false during restoreMachineStateFrom), refreshIP does not poll.
    alphaGuest.paused = true
    alphaGuest.refreshIP()
    alphaGuest.paused = false

    var sidePanel = MachineSidePanelState(isPresented: true)
    let host = NSHostingView(
        rootView: MachineSidePanel(
            disk: renamedDisk,
            running: true,
            paused: false,
            ip: alphaGuest.ip,
            sshReady: false,
            tabsSlot: SideTabsSlot(library.sideTabs(for: renamedDisk)),
            panel: Binding(get: { sidePanel }, set: { sidePanel = $0 })
        )
    )
    host.frame = NSRect(x: 0, y: 0, width: 440, height: 600)
    host.layoutSubtreeIfNeeded()
    try checkEqual(alphaGuest.ip, "192.168.64.210", "IP remains available while rendered without SSH")

    // Rust-backed external SSH command & launcher script generation
    let extCmd = GuestSSH.commandString(beside: URL(fileURLWithPath: renamedDisk), ip: "198.51.100.210")
    try check(extCmd.contains("-F /dev/null") && extCmd.contains("IdentityAgent=none"), "GuestSSH delegates isolated command generation to Rust")
    let launcherURL = Worker.sshLauncher(disk: URL(fileURLWithPath: renamedDisk), ip: "198.51.100.210")
    try check(launcherURL.map { FileManager.default.isExecutableFile(atPath: $0.path) } == true, "Worker.sshLauncher writes executable .command script")

    // Stopping an unselected/background VM via LibraryModel's GuestSession immediately halts its ShellSession too
    library.selected = betaDisk
    alphaShell.syncMachineAddress(disk: renamedDisk, ip: "192.168.64.210", sshReady: true, autoConnect: false)
    alphaGuest.halt()
    try checkEqual(alphaGuest.ip, nil, "Stopping VM clears live IP")
    try checkEqual(alphaGuest.sshReady, false, "Stopping VM clears sshReady")
    try checkEqual(alphaShell.ip, nil, "Stopping unselected VM also clears its paired ShellSession via onStopOrPause")
    try checkEqual(alphaShell.sshReady, false, "Stopping unselected VM resets paired ShellSession sshReady")
}

func testStorageScaleLayout() throws {
    let width: CGFloat = 700
    let maxW: CGFloat = 19.5

    // Example: 8, 512 on a 0-based track -> 8 sits at its proportional track location
    let x8 = StorageScaleLayout.minimumCenterX(
        width: width,
        minimum: 8,
        maximum: 512,
        minWidth: 6.5,
        maxWidth: maxW
    )
    let expected8 = StorageScaleLayout.knobInset + CGFloat(8.0 / 512.0) * (width - 2 * StorageScaleLayout.knobInset)
    try check(abs(x8 - expected8) < 0.01, "8/512 places minimum at proportional track location")
    try check(x8 - 3.25 >= -0.01, "8 does not clip past leading edge")

    // Example: 16, 512 -> 16 sits further right than 8 at its proportional track location
    let x16 = StorageScaleLayout.minimumCenterX(
        width: width,
        minimum: 16,
        maximum: 512,
        minWidth: 13,
        maxWidth: maxW
    )
    let expected16 = StorageScaleLayout.knobInset + CGFloat(16.0 / 512.0) * (width - 2 * StorageScaleLayout.knobInset)
    try check(abs(x16 - expected16) < 0.01, "16/512 places minimum at proportional track location")
    try check(x16 > x8, "16 sits to the right of 8")

    // Wide minimum label near 0 clamps cleanly inside the leading edge
    let xTiny = StorageScaleLayout.minimumCenterX(
        width: 400,
        minimum: 8,
        maximum: 4000,
        minWidth: 30,
        maxWidth: 26
    )
    try check(xTiny - 15 >= -0.01, "wide minimum label clamps inside leading edge")

    // Near-maximum minimum clamps cleanly to the left of maximum
    let xNearMax = StorageScaleLayout.minimumCenterX(
        width: width,
        minimum: 510,
        maximum: 512,
        minWidth: 19.5,
        maxWidth: maxW
    )
    try check(xNearMax + 9.75 <= width - maxW - StorageScaleLayout.minGap + 0.01, "near-max minimum clamps before max")

    // Hosting check for 2 labels (16 GB, 512 GB) and 1 label (512 GB when min == max)
    let host2 = NSHostingView(rootView: VStack {
        StorageScaleLayout(minimum: 16, maximum: 512) {
            Text("16 GB")
            Text("512 GB")
        }
        .frame(maxWidth: .infinity)
    })
    host2.frame = NSRect(x: 0, y: 0, width: 700, height: 24)
    host2.layoutSubtreeIfNeeded()
    try check(host2.fittingSize.height > 0, "2-label storage scale renders with non-zero height")

    let host1 = NSHostingView(rootView: VStack {
        StorageScaleLayout(minimum: 512, maximum: 512) {
            Text("512 GB")
        }
        .frame(maxWidth: .infinity)
    })
    host1.frame = NSRect(x: 0, y: 0, width: 700, height: 24)
    host1.layoutSubtreeIfNeeded()
    try check(host1.fittingSize.height > 0, "1-label storage scale renders with non-zero height")
}

func openLoopbackListener() throws -> (fd: Int32, port: UInt16) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw CheckError(description: "socket() failed: \(errno)")
    }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindOK = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindOK == 0, Darwin.listen(fd, 16) == 0 else {
        Darwin.close(fd)
        throw CheckError(description: "bind/listen failed: \(errno)")
    }
    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameOK = withUnsafeMutablePointer(to: &bound) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(fd, $0, &len)
        }
    }
    guard nameOK == 0 else {
        Darwin.close(fd)
        throw CheckError(description: "getsockname failed: \(errno)")
    }
    return (fd, UInt16(bigEndian: bound.sin_port))
}

func testInstallerSSHVerificationAndVMTurnOnSSHCheck() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    let snapDisk = snapDir.appendingPathComponent("disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))

    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("fake-key".utf8).write(to: sshDir.appendingPathComponent("id_ed25519"))

    guard let installerMAC = Guest.macString(for: snapDisk) else {
        throw CheckError(description: "could not read installer MAC")
    }

    let listener = try openLoopbackListener()
    defer { Darwin.close(listener.fd) }

    let leasesURL = support.appendingPathComponent("dhcpd_leases")
    try Data("{\n\tname=debian\n\tip_address=127.0.0.1\n\thw_address=1,\(installerMAC)\n}\n".utf8)
        .write(to: leasesURL)

    let binDir = support.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    let mockSSH = binDir.appendingPathComponent("ssh")
    func writeMockSSH(_ script: String) throws {
        try Data(script.utf8).write(to: mockSSH, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSSH.path)
    }

    let savedPath = ProcessInfo.processInfo.environment["PATH"]
    let savedLeases = ProcessInfo.processInfo.environment["VMM_DHCP_LEASES"]
    let savedPort = ProcessInfo.processInfo.environment["VMM_SSH_PORT"]
    let savedTimeout = ProcessInfo.processInfo.environment["VMM_SSH_TIMEOUT_MS"]
    defer {
        if let savedPath { setenv("PATH", savedPath, 1) } else { unsetenv("PATH") }
        if let savedLeases { setenv("VMM_DHCP_LEASES", savedLeases, 1) } else { unsetenv("VMM_DHCP_LEASES") }
        if let savedPort { setenv("VMM_SSH_PORT", savedPort, 1) } else { unsetenv("VMM_SSH_PORT") }
        if let savedTimeout { setenv("VMM_SSH_TIMEOUT_MS", savedTimeout, 1) } else { unsetenv("VMM_SSH_TIMEOUT_MS") }
    }

    let combinedPath = savedPath.map { "\(binDir.path):\($0)" } ?? binDir.path
    setenv("PATH", combinedPath, 1)
    setenv("VMM_DHCP_LEASES", leasesURL.path, 1)
    setenv("VMM_SSH_PORT", "\(listener.port)", 1)
    setenv("VMM_SSH_TIMEOUT_MS", "500", 1)

    // Part A: Installer Wizard SSH verification lifecycle (hung probe cancellation across vmDidStop,
    // warm-reboot open-port timeout transitioning automatically to cold bootForSSH, verify-boot watchdog
    // retry, wrong-guest rejection, then verified MAC login -> snapshot -> done).
    let wizard = Wizard()
    wizard.autoBootVM = false
    wizard.sshPollIntervalSeconds = 0.1
    wizard.warmRebootVerifyTimeoutSeconds = 0.25
    wizard.sshBootVerifyTimeoutSeconds = 0.45
    defer { wizard.stopAll() }

    feed(wizard, [
        #"{"event":"ready","step":"patch","state":"done","path":"/tmp/fake.iso","disk":"\#(snapDisk.path)"}"#,
    ])

    // 1. Start polling while ssh hangs; trigger vmDidStop mid-probe to ensure probingSSH never wedges.
    try writeMockSSH("#!/bin/sh\nsleep 20\nexit 0\n")
    wizard.phase = .installing
    wizard.startSSHPolling()
    try check(wizard.isProbingSSH, "installer SSH probe started")
    pumpMainRunLoop(0.05)

    // 1b. During `.installing`, if port 22 opens (installed OS booted) while auth fails past
    //     warmRebootVerifyTimeoutSeconds, Wizard automatically transitions to `.verifyingSSH`!
    wizard.stopSSHPolling()
    try writeMockSSH("#!/bin/sh\nexit 255\n")
    wizard.phase = .installing
    wizard.startSSHPolling()
    let warmDeadline = Date().addingTimeInterval(2.5)
    while wizard.phase == .installing && Date() < warmDeadline {
        pumpMainRunLoop(0.05)
    }
    try checkEqual(wizard.phase, .verifyingSSH, "warm-reboot port-open timeout transitions Wizard to cold verifyingSSH")
    try checkEqual(wizard.steps.first { $0.id == "partition" }?.state, "done")
    try checkEqual(wizard.steps.first { $0.id == "ssh" }?.state, "now")

    // Switch mock to wrong guest MAC; verify watchdog retries cleanly without saving snapshot.
    try writeMockSSH("#!/bin/sh\nprintf '00:00:00:00:00:00\\n02:56:4d:4d:de:ad\\n'\nexit 0\n")
    let genBeforeWatchdog = wizard.currentVMGeneration
    let watchdogDeadline = Date().addingTimeInterval(2.0)
    while wizard.currentVMGeneration == genBeforeWatchdog && Date() < watchdogDeadline {
        pumpMainRunLoop(0.05)
    }
    try check(wizard.currentVMGeneration > genBeforeWatchdog, "verifyingSSH watchdog retried stuck SSH boot")
    try checkEqual(wizard.phase, .verifyingSSH, "wrong guest MAC must keep wizard in verifyingSSH")
    try check(!SupportDir.snapshotReady, "snapshot must not save for wrong guest MAC")

    // 2. Now guest becomes ready with the installer's matching MAC -> Wizard verifies SSH and snapshots!
    try writeMockSSH("#!/bin/sh\nprintf '00:00:00:00:00:00\\n\(installerMAC)\\n'\nexit 0\n")
    let deadline = Date().addingTimeInterval(6.0)
    while wizard.phase != .done && Date() < deadline {
        pumpMainRunLoop(0.05)
    }
    try checkEqual(wizard.phase, .done, "Wizard completes after installer SSH verification succeeds")
    try check(wizard.finishedToLibrary, "Wizard marks finishedToLibrary")
    try checkEqual(wizard.steps.first { $0.id == "ssh" }?.state, "done", "ssh step marked done")
    try checkEqual(wizard.steps.first { $0.id == "snapshot" }?.state, "done", "snapshot step marked done")
    try check(SupportDir.snapshotReady, "snapshotReady is true after installer SSH verify")

    // 3. Resetting a finished/active Wizard clears state, sets --rebuild, and restarts cleanly.
    wizard.resetWizard()
    try checkEqual(wizard.phase, .downloading, "resetWizard restarts wizard in downloading phase")
    try check(wizard.passedRebuild, "resetWizard passes --rebuild to worker")
    try checkEqual(wizard.steps.first { $0.id == "snapshot" }?.state, "wait", "resetWizard resets step states")
    wizard.stopAll()

    // Part B: VM turn-on SSH check via GuestSession.refreshIP() + GuestSSH.ip() + ShellSession.
    guard case .success(let cloneDisk) = Worker.cloneMachine(dir: support, name: "VerifiedVM") else {
        throw CheckError(description: "failed to clone VerifiedVM from verified snapshot")
    }
    guard let cloneMAC = Guest.macString(for: URL(fileURLWithPath: cloneDisk)) else {
        throw CheckError(description: "could not read clone MAC")
    }
    try Data("{\n\tname=verifiedvm\n\tip_address=127.0.0.1\n\thw_address=1,\(cloneMAC)\n}\n".utf8)
        .write(to: leasesURL)

    // Unready guest (sshd rejects auth): IP resolves but sshReady stays false.
    try writeMockSSH("#!/bin/sh\nexit 255\n")
    let unready = GuestSSH.ip(beside: URL(fileURLWithPath: cloneDisk))
    try checkEqual(unready.ip, "127.0.0.1", "VM turn-on resolves IP before SSH auth succeeds")
    try checkEqual(unready.sshReady, false, "VM turn-on keeps sshReady false while auth fails")

    // Ready guest (matching MAC): GuestSession.refreshIP() flips sshReady to true and syncs to ShellSession.
    try writeMockSSH("#!/bin/sh\nprintf '00:00:00:00:00:00\\n\(cloneMAC)\\n'\nexit 0\n")
    let guest = GuestSession(disk: cloneDisk)
    guest.stopped = false
    guest.paused = false
    guest.refreshIP()
    let ipDeadline = Date().addingTimeInterval(4.0)
    while !guest.sshReady && Date() < ipDeadline {
        pumpMainRunLoop(0.05)
    }
    try checkEqual(guest.ip, "127.0.0.1", "GuestSession resolves VM IP on turn-on")
    try checkEqual(guest.sshReady, true, "GuestSession marks sshReady true after verified SSH check")

    let shell = ShellSession(disk: cloneDisk)
    shell.syncMachineAddress(disk: cloneDisk, ip: guest.ip, sshReady: guest.sshReady, autoConnect: false)
    try checkEqual(shell.ip, "127.0.0.1", "ShellSession receives verified VM IP")
    try checkEqual(shell.sshReady, true, "ShellSession receives verified sshReady")
    try checkEqual(shell.error, nil, "ShellSession has no error on verified VM turn-on")

    // Empty probe output with exit 0 must never be misclassified as verified.
    try checkEqual(Worker.parseProbeEvent(Data(), exitStatus: 0).verified, false, "empty probe stdout must not mark verified")

    // Stale IP clears when disconnected and address disappears.
    shell.syncMachineAddress(disk: cloneDisk, ip: nil, sshReady: false, autoConnect: false)
    try checkEqual(shell.ip, nil, "ShellSession clears stale IP when disconnected")

    // ShellSession drains final `done` and `error` lines cleanly before handleExit runs.
    try writeMockSSH("#!/bin/sh\nprintf '\\033]777;vmm-ready\\007HI_BEFORE_EXIT\\n'\nexit 0\n")
    shell.connect(disk: cloneDisk, ip: "127.0.0.1")
    let exitDeadline = Date().addingTimeInterval(4.0)
    while !shell.exitedRemotely && Date() < exitDeadline {
        pumpMainRunLoop(0.05)
    }
    try check(shell.exitedRemotely, "ShellSession drains final done event before process cleanup")
    try check(shell.terminal.plainText().contains("HI_BEFORE_EXIT"), "ShellSession preserves final PTY output before exit")

    // Pausing preserves shell history and prints pause/resume markers on separate lines;
    // stopping clears the terminal cleanly.
    let pauseShell = ShellSession(disk: cloneDisk)
    try writeMockSSH("#!/bin/sh\nprintf '\\033]777;vmm-ready\\007debian@my-debian-98t6:~$ '\nsleep 30\n")
    pauseShell.connect(disk: cloneDisk, ip: "127.0.0.1")
    let firstPromptDeadline = Date().addingTimeInterval(4.0)
    while !(pauseShell.connected && pauseShell.terminal.plainText().contains("debian@my-debian-98t6:~$")) && Date() < firstPromptDeadline {
        pumpMainRunLoop(0.05)
    }
    try checkEqual(pauseShell.terminal.plainText(), "debian@my-debian-98t6:~$", "First session renders initial prompt")
    pauseShell.stopForGuestHalt(paused: true)
    pauseShell.stopForGuestHalt(paused: true) // idempotent when triggered by multiple observers
    try checkEqual(
        pauseShell.terminal.plainText(),
        "debian@my-debian-98t6:~$\n[Virtual machine paused]",
        "Pausing preserves shell history and prints pause message once on a new line"
    )
    let pausedHost = NSHostingView(
        rootView: MachineShellPane(
            disk: cloneDisk,
            running: false,
            paused: true,
            slot: ShellSlot(pauseShell)
        )
    )
    pausedHost.frame = NSRect(x: 0, y: 0, width: 440, height: 300)
    pausedHost.layoutSubtreeIfNeeded()
    try check(!findViews(of: TerminalCanvasView.self, in: pausedHost).isEmpty, "Paused shell keeps TerminalCanvasView visible instead of placeholder")

    pauseShell.connect(disk: cloneDisk, ip: "127.0.0.1")
    let secondPromptDeadline = Date().addingTimeInterval(4.0)
    while !(pauseShell.connected && pauseShell.terminal.plainText().components(separatedBy: "debian@my-debian-98t6:~$").count >= 3) && Date() < secondPromptDeadline {
        pumpMainRunLoop(0.05)
    }
    try checkEqual(
        pauseShell.terminal.plainText(),
        "debian@my-debian-98t6:~$\n[Virtual machine paused]\n[Virtual machine resumed]\ndebian@my-debian-98t6:~$",
        "Resuming prints resume message and places new prompt on a fresh line"
    )
    pauseShell.stopForGuestHalt(paused: false)
    pauseShell.stopForGuestHalt(paused: false) // idempotent when triggered by multiple observers
    try checkEqual(
        pauseShell.terminal.plainText(),
        "debian@my-debian-98t6:~$\n[Virtual machine paused]\n[Virtual machine resumed]\ndebian@my-debian-98t6:~$\n[Virtual machine stopped]",
        "Full stop preserves shell history and prints stopped message once on a new line"
    )
    let stoppedHost = NSHostingView(
        rootView: MachineShellPane(
            disk: cloneDisk,
            running: false,
            paused: false,
            slot: ShellSlot(pauseShell)
        )
    )
    stoppedHost.frame = NSRect(x: 0, y: 0, width: 440, height: 300)
    stoppedHost.layoutSubtreeIfNeeded()
    try check(!findViews(of: TerminalCanvasView.self, in: stoppedHost).isEmpty, "Stopped shell keeps TerminalCanvasView visible instead of placeholder")
    pauseShell.disconnect()

    // Invalid IP error line emitted right before worker exit is preserved on ShellSession.error.
    shell.connect(disk: cloneDisk, ip: "not-an-ip")
    let errDeadline = Date().addingTimeInterval(3.0)
    while shell.error == nil && Date() < errDeadline {
        pumpMainRunLoop(0.05)
    }
    try check(shell.error?.contains("Invalid guest IP") == true, "ShellSession preserves final error event on fast worker exit")

    guest.halt()
}

func testQuitPausesAllRunningMachines() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    let snapDisk = snapDir.appendingPathComponent("disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    guard case .success(let diskA) = Worker.cloneMachine(dir: support, name: "QuitAlpha"),
          case .success(let diskB) = Worker.cloneMachine(dir: support, name: "QuitBeta"),
          case .success(let diskIdle) = Worker.cloneMachine(dir: support, name: "QuitIdle") else {
        throw CheckError(description: "failed to clone QuitAlpha, QuitBeta, and QuitIdle")
    }

    let library = LibraryModel()
    library.refresh()
    let sessionA = library.session(for: diskA)
    let sessionB = library.session(for: diskB)
    let idleShell = library.shellSession(for: diskIdle)

    let delegate = AppDelegate()
    delegate.library = library

    // No running machines -> quit immediately, and stopped VMs' shells never receive a false pause banner.
    try checkEqual(idleShell.terminal.plainText(), "", "stopped VM shell starts empty")
    try check(!library.hasRunningMachinesToPause, "stopped machines do not defer quit")
    try check(!library.pauseRunningMachines {}, "pauseRunningMachines returns false when all VMs are stopped")
    try check(!idleShell.terminal.plainText().contains("paused"), "quitting never marks stopped VM shell as paused")
    try checkEqual(delegate.applicationShouldTerminate(app), .terminateNow)

    var stoppedPauseCompleted = false
    sessionA.pauseGuest { stoppedPauseCompleted = true }
    try check(stoppedPauseCompleted, "pauseGuest completion fires immediately when stopped")

    // Boot both machines when Virtualization entitlement is available in this test binary.
    sessionA.bootDisk(diskA, pointer: true)
    sessionB.bootDisk(diskB, pointer: true)
    defer {
        sessionA.halt()
        sessionB.halt()
    }

    let bootDeadline = Date().addingTimeInterval(5.0)
    while Date() < bootDeadline {
        let aReady = sessionA.machine?.state == .running && !sessionA.stopped
        let bReady = sessionB.machine?.state == .running && !sessionB.stopped
        let failed = (sessionA.error != nil) || (sessionB.error != nil)
        if (aReady && bReady) || failed { break }
        pumpMainRunLoop(0.05)
    }

    guard sessionA.machine?.state == .running, sessionB.machine?.state == .running else {
        // Unsigned environment without virtualization entitlement: skip live VZ pause check.
        return
    }

    try check(library.hasRunningMachinesToPause, "running machines defer quit")
    var replyCount = 0
    var shouldTerminateReply = false
    delegate.replyToTerminate = { _, allow in
        replyCount += 1
        shouldTerminateReply = allow
    }

    try checkEqual(delegate.applicationShouldTerminate(app), .terminateLater, "quit defers while pausing running VMs")
    try checkEqual(delegate.applicationShouldTerminate(app), .terminateLater, "duplicate quit while pausing stays deferred")

    let pauseDeadline = Date().addingTimeInterval(20.0)
    while replyCount == 0 && Date() < pauseDeadline {
        pumpMainRunLoop(0.05)
    }

    try checkEqual(replyCount, 1, "terminate reply fired exactly once after pausing all VMs")
    try check(shouldTerminateReply, "terminate reply allows app to quit")
    try check(sessionA.paused && sessionA.stopped && !sessionA.pausing, "QuitAlpha is paused after quit")
    try check(sessionB.paused && sessionB.stopped && !sessionB.pausing, "QuitBeta is paused after quit")
    try check(!idleShell.terminal.plainText().contains("paused"), "stopped QuitIdle shell is not marked paused when running VMs pause on quit")
    try check(GuestPause.isPaused(beside: URL(fileURLWithPath: diskA)), "QuitAlpha pause files persisted on disk")
    try check(GuestPause.isPaused(beside: URL(fileURLWithPath: diskB)), "QuitBeta pause files persisted on disk")

    // Simulate reopening the app: a fresh LibraryModel loads both machines as paused and resumable.
    let reopened = LibraryModel()
    reopened.refresh()
    let reopenedA = reopened.session(for: diskA)
    let reopenedB = reopened.session(for: diskB)
    try check(reopenedA.paused && reopenedA.stopped, "reopened app sees QuitAlpha as paused")
    try check(reopenedB.paused && reopenedB.stopped, "reopened app sees QuitBeta as paused")

    // Quitting again when all machines are already paused terminates immediately.
    delegate.library = reopened
    try checkEqual(delegate.applicationShouldTerminate(app), .terminateNow)
}

func testAppIconAssetAndPlist() throws {
    let plistURL = URL(fileURLWithPath: "Info.plist")
    if FileManager.default.fileExists(atPath: plistURL.path) {
        let data = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        try checkEqual(plist?["CFBundleIconFile"] as? String, "AppIcon", "Info.plist sets CFBundleIconFile")
    }
    let icnsURL = URL(fileURLWithPath: "Resources/AppIcon.icns")
    if FileManager.default.fileExists(atPath: icnsURL.path) {
        guard let icon = NSImage(contentsOf: icnsURL) else {
            throw CheckError(description: "NSImage could not load Resources/AppIcon.icns")
        }
        let maxPixels = icon.representations.map { max($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
        let minPixels = icon.representations.map { min($0.pixelsWide, $0.pixelsHigh) }.min() ?? 0
        try checkEqual(maxPixels, 1024, "AppIcon.icns includes 1024x1024 representation")
        try checkEqual(minPixels, 16, "AppIcon.icns includes 16x16 representation")
    }
}

func testSidePanelStateAndSharedShellSlot() throws {
    var panel = MachineSidePanelState()
    try check(!panel.isPresented, "Right side panel starts hidden by default")
    try checkEqual(panel.width, 340, "Default right inspector width is 340pt")
    try checkEqual(panel.clampedWidth(for: 1200), 340, "Wide detail container keeps default 340pt right inspector width")
    try checkEqual(panel.clampedWidth(for: 640), 320, "Narrow detail container clamps right inspector to preserve main area")

    panel.toggle()
    try check(panel.isPresented, "toggle() shows the panel")

    panel.hide()
    try check(!panel.isPresented, "hide() closes the panel")

    let lib = LibraryModel()
    let sidePanelVMDir = SupportDir.url.appendingPathComponent("machines/SidePanelTest", isDirectory: true)
    try FileManager.default.createDirectory(at: sidePanelVMDir, withIntermediateDirectories: true)
    let disk = sidePanelVMDir.appendingPathComponent("disk.img").path
    let detailTabs = lib.sideTabs(for: disk)

    // Unified Plugin Architecture: only Settings is built-in; all 7 other tools are Plugins (⌥⌘1–⌥⌘7) + Settings (⌥⌘8).
    try checkEqual(
        MachineSideTool.bundledPluginOrder,
        [.shell, .backups, .checkpoints, .updates, .ports, .shares, .memory],
        "All 7 bundled plugins appear in canonical Jump-Bar order"
    )
    try check(MachineSideTool.bundledPluginOrder.allSatisfy(\.isPluginTool), "All 7 bundled tools are plugins")
    try check(!MachineSideTool.settings.isPluginTool, "Only Settings is non-plugin")
    try checkEqual(
        MachineSideTool.menuOrder.map(\.shortcutDigit),
        ["1", "2", "3", "4", "5", "6", "7", "8"],
        "View menu lists ⌥⌘1–⌥⌘8 in ascending shortcut order"
    )
    try checkEqual(
        MachineSideTool.visibleCases(backupsEnabled: false, memoryEnabled: false),
        [.shell, .checkpoints, .updates, .ports, .shares, .settings],
        "Globally disabled plugins hide from visible Inspector Jump-Bar list while Settings stays present"
    )

    // Global & per-VM enablement across Swift-native bundled plugins (Terminal, Backups, Updates) & Rust plugins.
    let initialBuiltIns = VMMPluginsBridge.builtInPluginEntries(disk: disk)
    try checkEqual(initialBuiltIns.count, 7, "builtInPluginEntries returns all 7 bundled plugins")
    try check(initialBuiltIns.allSatisfy { $0.globalEnabled && $0.enabled }, "All 7 bundled plugins default to enabled")

    try VMMPluginsBridge.setToolEnabled(.updates, enabled: false, disk: disk)
    try check(!VMMPluginsBridge.isToolEnabled(.updates, for: disk), "Per-VM toggle disables Updates on target VM")
    try check(VMMPluginsBridge.isToolInstalledGlobally(.updates), "Per-VM toggle leaves Updates enabled globally")
    try VMMPluginsBridge.setToolEnabled(.updates, enabled: true, disk: disk)
    try check(VMMPluginsBridge.isToolEnabled(.updates, for: disk), "Per-VM toggle re-enables Updates on target VM")

    try VMMPluginsBridge.setToolEnabled(.backups, enabled: false)
    try check(!VMMPluginsBridge.isToolInstalledGlobally(.backups), "Global toggle disables Backups app-wide")
    try check(!VMMPluginsBridge.isToolEnabled(.backups, for: disk), "Global disable also reports disabled for VM")
    try VMMPluginsBridge.setToolEnabled(.backups, enabled: true)
    try check(VMMPluginsBridge.isToolInstalledGlobally(.backups), "Global toggle re-enables Backups app-wide")

    // Live /proc/net/tcp listening guest port parser for Port Forwards -> Detected.
    let sampleProcNet = """
      sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
       0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345 1 0000000000000000 100 0 0 10 0
       1: 0100007F:223D 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 22345 1 0000000000000000 100 0 0 10 0
       2: 00000000:1F40 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 32345 1 0000000000000000 100 0 0 10 0
       3: 0100007F:1538 0100007F:C350 01 00000000:00000000 00:00000000 00000000  1000        0 42345 1 0000000000000000 20 4 30 10 -1
    """
    try checkEqual(
        MachinePortsView.parseProcNetListeningPorts(sampleProcNet),
        [8000, 8765],
        "Detected ports parser extracts listening TCP ports (0x1F40=8000, 0x223D=8765) and excludes SSH :22 and non-LISTEN sockets"
    )
    try checkEqual(
        MachinePortsView.detectedPortLabel(8080),
        ":8080",
        "Detected port label renders verbatim without localized thousands comma (:8080, never :8,080)"
    )

    // App Settings (⌘,) tab persistence defaults to Port Forwards and remembers last selected category.
    let settingsTmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("vmm-settings-tab-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: settingsTmp) }
    try checkEqual(AppSettingsTab.loadPersisted(in: settingsTmp), .ports, "App Settings defaults to Port Forwards when unset")
    AppSettingsTab.savePersisted(.plugins, in: settingsTmp)
    try checkEqual(AppSettingsTab.loadPersisted(in: settingsTmp), .plugins, "App Settings remembers Plugins selection")
    AppSettingsTab.savePersisted(.ports, in: settingsTmp)
    try checkEqual(AppSettingsTab.loadPersisted(in: settingsTmp), .ports, "App Settings remembers Port Forwards selection")

    // End-to-end App Settings (⌘,) window test: opening via AppSettingsWindowController (and hostile
    // default-sizingOptions NSHostingController), clicking through All / Active / Conflicts filters,
    // Add Port Forward (+) composer, and Port Forwards / Plugins sidebar tabs keeps `.resizable` and
    // the green traffic-light zoom button visible and enabled on every animation & layout frame.
    do {
        let machinesRoot = SupportDir.url.appendingPathComponent("machines", isDirectory: true)
        let ankiName = "e2e-anki-\(UUID().uuidString.prefix(6))"
        let devName = "e2e-dev-\(UUID().uuidString.prefix(6))"
        let ankiDir = machinesRoot.appendingPathComponent(ankiName, isDirectory: true)
        let devDir = machinesRoot.appendingPathComponent(devName, isDirectory: true)
        try FileManager.default.createDirectory(at: ankiDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: ankiDir)
            try? FileManager.default.removeItem(at: devDir)
        }

        let ankiDisk = ankiDir.appendingPathComponent("disk.img")
        let devDisk = devDir.appendingPathComponent("disk.img")
        try writePartitionedDisk(at: ankiDisk, gib: 1)
        try writePartitionedDisk(at: devDisk, gib: 1)

        let (_, err1) = Worker.savePorts(
            disk: ankiDisk,
            items: [
                PortForwardItem(hostPort: 3000, guestPort: 3000, label: "", enabled: true),
                PortForwardItem(hostPort: 8080, guestPort: 8080, label: "", enabled: true)
            ],
            checkHost: false
        )
        try checkEqual(err1, nil, "Seeded anki port forwards for Settings E2E")
        let (_, err2) = Worker.savePorts(
            disk: devDisk,
            items: [
                PortForwardItem(hostPort: 8080, guestPort: 80, label: "", enabled: false)
            ],
            checkHost: false
        )
        try checkEqual(err2, nil, "Seeded dev-box conflicting (disabled) port forward for Settings E2E")

        // Verify PortForwardConflict detects anki as active owner of Mac port 8080 when queried from dev-box.
        let ownerBefore = PortForwardConflict.activeOwner(of: 8080, excludingDisk: devDisk.path)
        try checkEqual(ownerBefore?.disk, ankiDisk.path, "PortForwardConflict finds anki as active owner of 8080")
        try checkEqual(ownerBefore?.machineName, ankiName, "PortForwardConflict reports owner VM name")
        try checkEqual(PortForwardConflict.activeOwner(of: 8080, excludingDisk: ankiDisk.path), nil, "anki sees no external conflict when dev-box 8080 is disabled")

        let e2eLib = LibraryModel()
        e2eLib.refresh()
        try check(e2eLib.machines.contains(where: { $0.disk == ankiDisk.path }), "LibraryModel discovered seeded e2e-anki VM")
        try check(e2eLib.machines.contains(where: { $0.disk == devDisk.path }), "LibraryModel discovered seeded e2e-dev VM")

        func findProbe(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id
                && !root.isHiddenOrHasHiddenAncestor
                && root.alphaValue > 0.01
                && root.bounds.width > 0
                && root.bounds.height > 0 {
                return root
            }
            for sub in root.subviews {
                if let found = findProbe(id, in: sub) {
                    return found
                }
            }
            return nil
        }

        func hasProbe(_ id: String, in window: NSWindow) -> Bool {
            guard let contentView = window.contentView else { return false }
            window.layoutIfNeeded()
            contentView.layoutSubtreeIfNeeded()
            return findProbe(id, in: contentView) != nil
        }

        func clickProbe(_ id: String, in window: NSWindow) throws {
            guard let contentView = window.contentView else {
                throw CheckError(description: "Settings window missing contentView")
            }
            window.layoutIfNeeded()
            contentView.layoutSubtreeIfNeeded()
            guard let probe = findProbe(id, in: contentView) else {
                throw CheckError(description: "Could not find rendered control probe '\(id)' in Settings window")
            }
            let winPt = probe.convert(NSPoint(x: probe.bounds.midX, y: probe.bounds.midY), to: nil)
            if !window.isKeyWindow {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: now,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            ), let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: winPt,
                modifierFlags: [],
                timestamp: now + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 0.0
            ) else {
                throw CheckError(description: "Failed to synthesize mouse click NSEvent for '\(id)'")
            }
            window.sendEvent(down)
            window.sendEvent(up)
        }

        func assertGreenZoomIntact(_ win: NSWindow, context: String) throws {
            try check(win.styleMask.contains(.resizable), "Settings window keeps .resizable (\(context))")
            try check(win.styleMask.contains(.fullSizeContentView), "Settings window keeps .fullSizeContentView (\(context))")
            try check(!win.collectionBehavior.contains(.fullScreenNone), "Settings window never gets .fullScreenNone (\(context))")
            try check(!win.collectionBehavior.contains(.fullScreenAuxiliary), "Settings window never gets .fullScreenAuxiliary (\(context))")
            try check(win.collectionBehavior.contains(.fullScreenPrimary), "Settings window keeps .fullScreenPrimary (\(context))")
            try check(win.maxSize.width > 10_000 && win.maxSize.height > 10_000, "Settings window maxSize stays unbounded (\(context))")
            try check(win.contentMaxSize.width > 10_000 && win.contentMaxSize.height > 10_000, "Settings window contentMaxSize stays unbounded (\(context))")
            guard let zoom = win.standardWindowButton(.zoomButton) else {
                throw CheckError(description: "Missing green zoom traffic-light button (\(context))")
            }
            try check(!zoom.isHidden, "Green zoom button is not hidden (\(context))")
            try check(zoom.superview?.isHidden != true, "Green zoom button container is not hidden (\(context))")
            try check(zoom.alphaValue >= 0.99, "Green zoom button alpha stays 1.0 (\(context))")
            try check(zoom.isEnabled, "Green zoom button stays enabled (\(context))")
        }

        func pumpAndAssertEveryFrame(_ win: NSWindow, duration: TimeInterval = 0.30, context: String) throws {
            win.contentView?.layoutSubtreeIfNeeded()
            win.update()
            try assertGreenZoomIntact(win, context: "\(context) [immediate]")
            let steps = max(1, Int(ceil(duration / 0.02)))
            for step in 1...steps {
                pumpMainRunLoop(0.02)
                win.contentView?.layoutSubtreeIfNeeded()
                win.update()
                try assertGreenZoomIntact(win, context: "\(context) [frame \(step)/\(steps)]")
            }
        }

        func runFullSettingsInteractionFlow(_ win: NSWindow, labelPrefix: String) throws {
            try pumpAndAssertEveryFrame(win, duration: 0.12, context: "\(labelPrefix): initial All")
            try check(hasProbe("settings-ports-row-3000", in: win), "\(labelPrefix): All filter renders port 3000")
            try check(hasProbe("settings-ports-row-8080", in: win), "\(labelPrefix): All filter renders port 8080")

            // Switch All -> Active via real mouse click (shrinks list to empty "None" state while animating filter pill)
            let activeProbe = findProbe("settings-ports-filter-active", in: win.contentView!)
            let activePt = activeProbe.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) } ?? .zero
            let hitView = win.contentView?.superview?.hitTest(activePt)
            try clickProbe("settings-ports-filter-active", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.40, context: "\(labelPrefix): All -> Active")
            try check(
                hasProbe("settings-ports-empty", in: win),
                "\(labelPrefix): Active filter switches view to None (winFrame=\(win.frame), cvFrame=\(win.contentView?.frame ?? .zero), pt=\(activePt), isKey=\(win.isKeyWindow), hit=\(String(describing: hitView)))"
            )
            try check(!hasProbe("settings-ports-row-3000", in: win), "\(labelPrefix): Active filter hides stopped VM port 3000")

            // Switch Active -> Conflicts via real mouse click (grows list to 2 conflicting 8080 rows)
            try clickProbe("settings-ports-filter-conflicts", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.40, context: "\(labelPrefix): Active -> Conflicts")
            try check(hasProbe("settings-ports-row-8080", in: win), "\(labelPrefix): Conflicts filter shows conflicting port 8080")
            try check(!hasProbe("settings-ports-row-3000", in: win), "\(labelPrefix): Conflicts filter hides non-conflicting port 3000")

            // Switch Conflicts -> All via real mouse click (grows list back to 3 rows)
            try clickProbe("settings-ports-filter-all", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.40, context: "\(labelPrefix): Conflicts -> All")
            try check(hasProbe("settings-ports-row-3000", in: win), "\(labelPrefix): All filter restores port 3000")

            // Toggle Add Port Forward (+) composer open & closed via real mouse click
            try clickProbe("settings-ports-add", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.20, context: "\(labelPrefix): open + composer")
            try check(hasProbe("settings-ports-composer", in: win), "\(labelPrefix): clicking + opens embedded composer")
            try clickProbe("settings-ports-add", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.20, context: "\(labelPrefix): close + composer")
            try check(!hasProbe("settings-ports-composer", in: win), "\(labelPrefix): clicking x closes embedded composer")

            // Switch sidebar Port Forwards -> Plugins -> Port Forwards via real mouse clicks
            try clickProbe("settings-tab-plugins", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.24, context: "\(labelPrefix): Port Forwards -> Plugins")
            try check(hasProbe("settings-plugins-pane", in: win), "\(labelPrefix): Plugins tab mounts PluginsSettingsView")

            try clickProbe("settings-tab-ports", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.24, context: "\(labelPrefix): Plugins -> Port Forwards")
            try check(hasProbe("settings-ports-row-3000", in: win), "\(labelPrefix): Port Forwards tab remounts port rows")

            // Switch All -> Conflicts -> Active -> All again after returning from Plugins
            try clickProbe("settings-ports-filter-conflicts", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.26, context: "\(labelPrefix): post-Plugins All -> Conflicts")
            try clickProbe("settings-ports-filter-active", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.26, context: "\(labelPrefix): post-Plugins Conflicts -> Active")
            try clickProbe("settings-ports-filter-all", in: win)
            try pumpAndAssertEveryFrame(win, duration: 0.26, context: "\(labelPrefix): post-Plugins Active -> All")
        }

        // 1. Production `AppSettingsWindowController` (used by `⌘,` menu bar and Inspector `All…`).
        let controller = AppSettingsWindowController()
        guard let prodWin = controller.show(library: e2eLib, tab: .ports, activateApp: false) else {
            throw CheckError(description: "AppSettingsWindowController failed to create Settings window")
        }
        defer { controller.close() }
        try check(AppWindow.isSettings(prodWin), "AppWindow.isSettings recognizes production Settings window")
        try check(!AppWindow.isMain(prodWin), "AppWindow.isMain does not mistake Settings window for VM workspace")
        try runFullSettingsInteractionFlow(prodWin, labelPrefix: "Production SettingsWindow")

        // Conflict enable protection E2E (strict non-mutating OK sheet):
        // Toggling dev-box's disabled 8080 switch On while anki already has 8080 enabled must NOT enable dev-box
        // and must NEVER modify anki; it presents the iconless `Port 8080 Is in Use` notice sheet with `OK`.
        try clickProbe("settings-ports-switch-\(devName)-8080", in: prodWin)
        pumpMainRunLoop(0.18)
        guard let noticeSheet = prodWin.attachedSheet else {
            throw CheckError(description: "Toggling conflicting port 8080 On must present Port 8080 Is in Use OK sheet")
        }
        try check(hasProbe("vmm-confirm-sheet", in: noticeSheet), "Conflict notice uses iconless sheet")
        try check(hasProbe("vmm-notice-ok", in: noticeSheet), "Conflict notice has single OK button")
        try check(!hasProbe("vmm-confirm-action", in: noticeSheet), "Conflict notice has no mutating Switch button")
        try checkEqual(
            Worker.ports(disk: ankiDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            true,
            "anki 8080 remains enabled while conflict notice is shown"
        )
        try checkEqual(
            Worker.ports(disk: devDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            false,
            "dev-box 8080 remains disabled while conflict notice is shown"
        )

        // Clicking OK dismisses the sheet without touching anki.
        try clickProbe("vmm-notice-ok", in: noticeSheet)
        pumpMainRunLoop(0.18)
        try check(prodWin.attachedSheet == nil, "OK dismisses Port 8080 Is in Use sheet")
        try checkEqual(
            Worker.ports(disk: ankiDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            true,
            "OK leaves anki 8080 untouched and enabled"
        )
        try checkEqual(
            Worker.ports(disk: devDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            false,
            "OK leaves dev-box 8080 disabled"
        )

        // Manually turning anki's 8080 switch Off, then turning dev-box's 8080 switch On succeeds with no popup.
        try clickProbe("settings-ports-switch-\(ankiName)-8080", in: prodWin)
        pumpMainRunLoop(0.16)
        try checkEqual(
            Worker.ports(disk: ankiDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            false,
            "Manually toggling anki 8080 switch turns it Off"
        )
        try clickProbe("settings-ports-switch-\(devName)-8080", in: prodWin)
        pumpMainRunLoop(0.16)
        try check(prodWin.attachedSheet == nil, "Enabling dev-box 8080 after anki 8080 is Off presents no conflict sheet")
        try checkEqual(
            Worker.ports(disk: devDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            true,
            "dev-box 8080 enables cleanly once anki 8080 is manually turned Off"
        )
        try checkEqual(
            PortForwardConflict.activeOwner(of: 8080, excludingDisk: ankiDisk.path)?.disk,
            devDisk.path,
            "dev-box is now the active owner of Mac port 8080"
        )

        // Re-enabling per-VM Port Forwards plugin pauses any on-disk enabled rules that now conflict with another VM.
        _ = Worker.savePorts(
            disk: ankiDisk,
            items: [
                PortForwardItem(hostPort: 3000, guestPort: 3000, label: "", enabled: true),
                PortForwardItem(hostPort: 8080, guestPort: 8080, label: "", enabled: true)
            ],
            checkHost: false
        )
        PortForwardConflict.pauseConflictingRulesBeforePluginEnable(on: ankiDisk.path)
        try checkEqual(
            Worker.ports(disk: ankiDisk).first(where: { $0.hostPort == 8080 })?.enabled,
            false,
            "pauseConflictingRulesBeforePluginEnable pauses conflicting 8080 on anki"
        )
        try checkEqual(
            Worker.ports(disk: ankiDisk).first(where: { $0.hostPort == 3000 })?.enabled,
            true,
            "pauseConflictingRulesBeforePluginEnable preserves non-conflicting 3000 on anki"
        )

        // Close and reopen Settings (verifies isReleasedWhenClosed == false, hidden-window state on close,
        // tab persistence even when first opened via `All…` (`show(tab: .ports)`), and zoom button across reopen).
        try clickProbe("settings-tab-plugins", in: prodWin)
        pumpMainRunLoop(0.08)
        try checkEqual(
            AppSettingsTab.loadPersisted(),
            .plugins,
            "Clicking Plugins in Settings persists selection even when first opened via All… (tab: .ports)"
        )
        try clickProbe("settings-tab-ports", in: prodWin)
        pumpMainRunLoop(0.08)
        try checkEqual(
            AppSettingsTab.loadPersisted(),
            .ports,
            "Clicking Port Forwards in Settings persists selection back to .ports"
        )
        controller.close()
        pumpMainRunLoop(0.05)
        try check(!prodWin.isVisible, "Closing Settings window sets isVisible == false so background SSH timer stops")
        guard let reopenedWin = controller.show(library: e2eLib, tab: .ports, activateApp: false) else {
            throw CheckError(description: "AppSettingsWindowController failed to reopen Settings window")
        }
        try check(reopenedWin.isVisible, "Reopening Settings window restores isVisible == true")
        try check(reopenedWin === prodWin, "Settings window reuses single AppSettingsWindow instance across close/reopen")
        try clickProbe("settings-ports-filter-active", in: reopenedWin)
        try pumpAndAssertEveryFrame(reopenedWin, duration: 0.24, context: "Reopened SettingsWindow: All -> Active")
        try clickProbe("settings-ports-filter-conflicts", in: reopenedWin)
        try pumpAndAssertEveryFrame(reopenedWin, duration: 0.24, context: "Reopened SettingsWindow: Active -> Conflicts")
        controller.close()
        pumpMainRunLoop(0.05)

        // 2. Hostile raw `NSWindow` with default `NSHostingController` sizingOptions ([.minSize, .intrinsicContentSize, .maxSize]),
        // clamped maxSize/contentMaxSize, stripped .resizable, and .fullScreenNone (simulating SwiftUI PreferencesBridge).
        final class HostileTestWindow: NSWindow {
            override var canBecomeKey: Bool { true }
            override var canBecomeMain: Bool { true }
        }
        let hostileHC = NSHostingController(rootView: AppSettingsView(library: e2eLib, initialTab: .ports))
        try check(!hostileHC.sizingOptions.isEmpty, "Default NSHostingController starts with non-empty sizingOptions")
        let hostileWin = HostileTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 468),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        defer { hostileWin.close() }
        hostileWin.isReleasedWhenClosed = false
        hostileWin.collectionBehavior.insert(.fullScreenNone)
        hostileWin.maxSize = NSSize(width: 600, height: 468)
        hostileWin.contentMaxSize = NSSize(width: 600, height: 468)
        hostileWin.contentViewController = hostileHC
        NSApp.activate(ignoringOtherApps: true)
        hostileWin.makeKeyAndOrderFront(nil)
        hostileWin.makeKey()
        pumpMainRunLoop(0.08)
        try runFullSettingsInteractionFlow(hostileWin, labelPrefix: "Hostile PreferencesBridge-style NSWindow")

        // Even if external code strips `.resizable`, clamps `maxSize`, or inserts `.fullScreenNone` mid-session:
        hostileWin.styleMask.remove(.resizable)
        hostileWin.maxSize = NSSize(width: 600, height: 468)
        hostileWin.contentMaxSize = NSSize(width: 600, height: 468)
        hostileWin.collectionBehavior.insert(.fullScreenNone)
        pumpMainRunLoop(0.05)
        hostileWin.update()
        try assertGreenZoomIntact(hostileWin, context: "Hostile NSWindow mid-session recovery")
    }

    // Live VM name validation for + New and Rename sheets.
    lib.machines = [Machine(name: "Anki", disk: "/tmp/anki.img", key: "k-anki")]
    try check(lib.validateCandidateName("anki") != nil, "Case-insensitive duplicate VM name produces inline error")
    try check(lib.validateCandidateName("bad/name") != nil, "Slash in VM name produces inline error")
    try check(lib.validateCandidateName("..") != nil, "Relative dot path produces inline error")
    try checkEqual(lib.validateCandidateName("Obsidian"), nil, "Fresh valid VM name passes validation")
    try checkEqual(lib.validateCandidateName("Anki", excludingDisk: "/tmp/anki.img"), nil, "Renaming VM to its own name passes validation")

    try checkEqual(detailTabs.selectedTool, .shell, "New machine defaults the right panel to Terminal")
    try check(detailTabs.shellSessions.isEmpty, "Opening a new machine does not auto-create a shell session")

    detailTabs.selectTool(.shell)
    try checkEqual(detailTabs.selectedTool, .shell, "selectTool(.shell) selects Terminal")
    try checkEqual(detailTabs.terminalSubtabs.count, 1, "Selecting Terminal creates one initial subtab")
    let firstSubtab = detailTabs.terminalSubtabs[0]

    detailTabs.selectTool(.shell)
    try checkEqual(detailTabs.terminalSubtabs.count, 1, "Re-selecting Terminal does not add sessions")

    let secondSubtab = detailTabs.addTerminalSubtab()
    try checkEqual(detailTabs.terminalSubtabs.count, 2, "addTerminalSubtab appends a second independent terminal subtab")
    try checkEqual(detailTabs.activeTerminalSubtabID, secondSubtab.id, "Newly opened terminal subtab becomes active")
    try check(firstSubtab.shellSlot.session !== secondSubtab.shellSlot.session, "Each terminal subtab owns its own ShellSession")

    detailTabs.closeTerminalSubtab(secondSubtab.id)
    try checkEqual(detailTabs.terminalSubtabs.count, 1, "Closing second subtab leaves first subtab open")
    try checkEqual(detailTabs.activeTerminalSubtabID, firstSubtab.id, "Closing active subtab activates adjacent remaining subtab")

    detailTabs.closeTerminalSubtab(firstSubtab.id)
    try checkEqual(detailTabs.terminalSubtabs.count, 1, "Closing the last subtab opens a fresh session")
    try check(detailTabs.terminalSubtabs[0].id != firstSubtab.id, "Fresh session replaces the closed one")
    try checkEqual(detailTabs.selectedTool, .shell, "Terminal stays selected after closing its last session")

    let aptBeforeSwitch = detailTabs.aptSlot
    for tool in [MachineSideTool.settings, .updates, .backups, .checkpoints, .ports, .shares, .memory] {
        detailTabs.selectTool(tool)
        try checkEqual(detailTabs.selectedTool, tool, "selectTool(\(tool.title)) selects it")
    }
    try check(detailTabs.aptSlot === aptBeforeSwitch, "Persistent AptSlot survives tool switches")
    try checkEqual(detailTabs.terminalSubtabs.count, 1, "Switching tools keeps Terminal sessions alive")

    let other = MachineSideTabs(disk: disk, initialTool: .updates)
    other.ensureTerminalSession()
    try checkEqual(other.terminalSubtabs.count, 1, "ensureTerminalSession creates one session")
    try checkEqual(other.selectedTool, .updates, "ensureTerminalSession keeps the selected tool")

    // Fuzzy search & per-window selection model.
    try check(FuzzyMatchResult.match("Debian Dev", query: "db") != nil, "Fuzzy match matches subsequence 'db' in 'Debian Dev'")
    try check(FuzzyMatchResult.match("Vaultwarden", query: "vw") != nil, "Fuzzy match matches word boundaries 'vw' in 'Vaultwarden'")
    try check(FuzzyMatchResult.match("Anki", query: "xyz") == nil, "Fuzzy match rejects non-matching query")
    let browserTabs = BrowserWindowTabs(isPrimary: true, initialMachineKey: "key-a")
    try checkEqual(browserTabs.activeMachineKey, "key-a", "BrowserWindowTabs opens on initial machine key")
    browserTabs.openNewTab()
    try checkEqual(browserTabs.tabs.count, 2, "openNewTab appends a New Tab")
    try checkEqual(browserTabs.activeMachineKey, nil, "Active New Tab has nil activeMachineKey")
    browserTabs.openMachine(key: "key-b")
    try checkEqual(browserTabs.tabs.count, 2, "Opening a machine from New Tab replaces New Tab in place")
    try checkEqual(browserTabs.activeMachineKey, "key-b", "Opened machine becomes active tab")
    let detachedKey = browserTabs.detachMachineTab(browserTabs.activeTabID)
    try checkEqual(detachedKey, "key-b", "detachMachineTab returns machine key")
    try checkEqual(browserTabs.tabs.count, 1, "Detaching removes the tab from source window")
    let shouldClose = browserTabs.closeTab(browserTabs.activeTabID)
    try check(shouldClose, "Closing the last tab requests closing the window")
    try check(browserTabs.tabs.isEmpty, "Closing the last tab leaves zero tabs")
}

func testRunningSidePanelDoesNotPaintOverMainAreaOrHeader() throws {
    let disk = "/tmp/vmm-test-side-panel-clip/disk.img"
    let tabs = MachineSideTabs(disk: disk)
    tabs.selectTool(.shell)
    let tabsSlot = SideTabsSlot(tabs)
    var panel = MachineSidePanelState(isPresented: true)

    let root = HStack(spacing: 0) {
        Color(red: 0.1, green: 0.4, blue: 0.9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        Divider()
        MachineSidePanel(
            disk: disk,
            running: true,
            paused: false,
            ip: nil,
            sshReady: false,
            tabsSlot: tabsSlot,
            panel: Binding(get: { panel }, set: { panel = $0 })
        )
        .frame(width: 340)
    }
    .frame(width: 1000, height: 600)

    let hc = NSHostingController(rootView: root)
    let window = NSWindow(contentViewController: hc)
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.fullSizeContentView)
    window.toolbarStyle = .unified
    window.setContentSize(NSSize(width: 1000, height: 600))
    window.orderBack(nil)
    defer {
        tabs.disconnectAll()
        window.orderOut(nil)
        window.close()
        pumpMainRunLoop(0.05)
    }

    pumpMainRunLoop(0.25)
    guard let hosting = window.contentView else {
        throw CheckError(description: "Missing contentView in side panel clipping test")
    }
    hosting.layoutSubtreeIfNeeded()

    func findTerminalCanvas(in view: NSView) -> TerminalCanvasView? {
        if let canvas = view as? TerminalCanvasView { return canvas }
        for sub in view.subviews {
            if let found = findTerminalCanvas(in: sub) { return found }
        }
        return nil
    }

    guard let canvas = findTerminalCanvas(in: hosting) else {
        throw CheckError(description: "Expected TerminalCanvasView when machine is running")
    }
    try check(canvas.clipsToBounds, "TerminalCanvasView must clip to bounds")
    try check(canvas.layer?.masksToBounds == true, "TerminalCanvasView layer must mask to bounds")
    let canvasInWin = canvas.convert(canvas.bounds, to: nil)
    try check(canvasInWin.maxY <= hosting.bounds.height - 40,
              "TerminalCanvasView must stay below the 42pt Inspector header bar: canvas=\(canvasInWin), bounds=\(hosting.bounds)")

    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
        throw CheckError(description: "Failed to allocate bitmap image rep for side panel clipping test")
    }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)

    let scaleX = CGFloat(rep.pixelsWide) / max(1, hosting.bounds.width)
    let scaleY = CGFloat(rep.pixelsHigh) / max(1, hosting.bounds.height)

    // Main area center (x=250, y=300) must remain blue, not overwritten by TerminalCanvasView background.
    let mainColor = rep.colorAt(x: Int(250 * scaleX), y: Int(300 * scaleY))?.usingColorSpace(.sRGB)
    try check(mainColor != nil, "Main area pixel must be readable")
    try check((mainColor?.blueComponent ?? 0) > 0.7 && (mainColor?.redComponent ?? 1) < 0.3,
              "Main area must not be painted over by TerminalCanvasView (got \(String(describing: mainColor)))")
}

func testRightMenuEndToEnd() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    // 1. Create a real snapshot and clone two VMs (Alpha, Beta) via the Rust worker.
    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    try writePartitionedDisk(at: snapDir.appendingPathComponent("disk.img"), gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("fake-key".utf8).write(to: sshDir.appendingPathComponent("id_ed25519"))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sshDir.appendingPathComponent("id_ed25519").path)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    guard case .success(let diskA) = Worker.cloneMachine(dir: support, name: "Alpha"),
          case .success(let diskB) = Worker.cloneMachine(dir: support, name: "Beta") else {
        throw CheckError(description: "failed to clone Alpha and Beta for right menu e2e test")
    }

    // 2. Wire up a real loopback TCP listener and mock `ssh` executable so `virtual-machine-worker shell`
    //    establishes an interactive PTY session end-to-end inside the right menu.
    let listener = try openLoopbackListener()
    defer { Darwin.close(listener.fd) }

    let binDir = support.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    let mockSSH = binDir.appendingPathComponent("ssh")
    let mockScript = """
    #!/bin/sh
    printf '\\033]777;vmm-ready\\007RIGHT_MENU_E2E_READY\\r\\n'
    while IFS= read -r line; do
        printf 'ECHO:%s\\r\\n' "$line"
    done
    """
    try Data(mockScript.utf8).write(to: mockSSH, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSSH.path)

    let savedPath = ProcessInfo.processInfo.environment["PATH"]
    let savedPort = ProcessInfo.processInfo.environment["VMM_SSH_PORT"]
    defer {
        if let savedPath { setenv("PATH", savedPath, 1) } else { unsetenv("PATH") }
        if let savedPort { setenv("VMM_SSH_PORT", savedPort, 1) } else { unsetenv("VMM_SSH_PORT") }
    }
    let combinedPath = savedPath.map { "\(binDir.path):\($0)" } ?? binDir.path
    setenv("PATH", combinedPath, 1)
    setenv("VMM_SSH_PORT", "\(listener.port)", 1)

    func waitUntil(_ timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            pumpMainRunLoop(0.05)
        }
        return predicate()
    }

    func clickPoint(_ pointInWin: NSPoint, in win: NSWindow) {
        let now = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pointInWin,
            modifierFlags: [],
            timestamp: now,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ) {
            win.sendEvent(down)
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: pointInWin,
            modifierFlags: [],
            timestamp: now + 0.01,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        ) {
            win.sendEvent(up)
        }
    }

    func clickView(_ view: NSView, in win: NSWindow) {
        let targetWin = view.window ?? win
        let centerInWin = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        clickPoint(centerInWin, in: targetWin)
    }

    // 3. Launch the real Welcome library window with Alpha selected.
    let library = LibraryModel()
    library.refresh()
    library.selected = diskA
    let sessionA = library.session(for: diskA)
    let shellA = library.shellSession(for: diskA)
    let shellB = library.shellSession(for: diskB)
    library.sideTabs(for: diskA).selectTool(.shell)
    library.sideTabs(for: diskB).selectTool(.shell)

    let wizard = Wizard()
    wizard.autoBootVM = false
    let hc = NSHostingController(rootView: Welcome(library: library, wizard: wizard))
    let win = NSWindow(contentViewController: hc)
    win.isReleasedWhenClosed = false
    win.setContentSize(NSSize(width: 1200, height: 720))
    win.makeKeyAndOrderFront(nil)
    defer {
        shellA.disconnect()
        shellB.disconnect()
        sessionA.halt()
        win.orderOut(nil)
        win.close()
        pumpMainRunLoop(0.05)
    }

    try check(waitUntil(3.0) {
        guard let content = win.contentView else { return false }
        return !findViews(of: GuestPane.self, in: content).isEmpty
    }, "Welcome workspace window renders GuestPane")

    // Normalize window size after Welcome's initial frame setup so width assertions are deterministic.
    win.setContentSize(NSSize(width: 1200, height: 720))
    pumpMainRunLoop(0.15)
    guard let contentView = win.contentView else {
        throw CheckError(description: "Welcome window missing contentView")
    }

    // 4. Right inspector starts hidden by default while Left Sidebar (216pt) + GuestPane fill the body below the 50pt Top Bar.
    try check(!library.inspectorShown, "Right inspector starts hidden")
    try check(library.sidebarShown, "Left sidebar starts visible")
    try check(findViews(of: TerminalCanvasView.self, in: contentView).isEmpty, "No terminal canvas while right inspector is hidden")
    guard let paneInitial = findViews(of: GuestPane.self, in: contentView).first else {
        throw CheckError(description: "Expected GuestPane in Welcome")
    }
    let paneFrameWithSidebar = paneInitial.convert(paneInitial.bounds, to: nil)
    try check(paneFrameWithSidebar.minX >= 210 && paneFrameWithSidebar.minX <= 224,
              "With 216pt Left Sidebar open, GuestPane starts at x≈217: \(paneFrameWithSidebar)")
    try check(paneFrameWithSidebar.maxY <= win.frame.height - 48,
              "GuestPane sits cleanly below the 50pt Top Bar: \(paneFrameWithSidebar)")
    let paneWidthInspectorHidden = paneFrameWithSidebar.width
    try check(abs(paneWidthInspectorHidden - (win.frame.width - 217)) <= 6,
              "GuestPane uses full remaining width beside 216pt Left Sidebar when inspector is hidden (got \(paneWidthInspectorHidden), winWidth=\(win.frame.width))")

    // Toggling Left Sidebar expands GuestPane all the way to x=0 and back cleanly.
    win.makeKeyAndOrderFront(nil)
    NotificationCenter.default.post(name: .vmmToggleSidebar, object: nil)
    try check(waitUntil(2.0) {
        !library.sidebarShown && paneInitial.convert(paneInitial.bounds, to: nil).minX <= 2
    }, "Hiding Left Sidebar expands GuestPane to x=0")
    NotificationCenter.default.post(name: .vmmToggleSidebar, object: nil)
    try check(waitUntil(2.0) {
        library.sidebarShown && paneInitial.convert(paneInitial.bounds, to: nil).minX >= 210
    }, "Showing Left Sidebar restores 216pt sidebar")

    // 5. Open Right Inspector (⌥⌘I) -> opens 340pt column beside GuestPane straight to Terminal.
    NotificationCenter.default.post(name: .vmmToggleInspector, object: nil)
    try check(waitUntil(2.0) {
        library.inspectorShown && !findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
    }, "Toggling Inspector mounts TerminalCanvasView for stopped VM")
    pumpMainRunLoop(0.2)

    try checkEqual(shellA.terminal.plainText(), "[Virtual machine stopped]", "Stopped VM records stopped status in shell buffer")

    let paneFrameInspectorOpen = paneInitial.convert(paneInitial.bounds, to: nil)
    try check(paneFrameInspectorOpen.width < paneWidthInspectorHidden - 320,
              "Opening 340pt Right Inspector narrows center GuestPane cleanly: \(paneFrameInspectorOpen.width) vs \(paneWidthInspectorHidden)")

    // 6. Bring Alpha online with verified IP & SSH readiness -> right inspector auto-connects real PTY shell.
    sessionA.stopped = false
    sessionA.paused = false
    sessionA.applyResolvedAddress(GuestIP(ip: "127.0.0.1", sshReady: true))

    try check(waitUntil(5.0) {
        shellA.connected && shellA.terminal.plainText().contains("RIGHT_MENU_E2E_READY")
    }, "Right inspector auto-connects live SSH shell when VM becomes running and SSH-ready (error=\(String(describing: shellA.error)))")

    shellA.sendInput("ping\r")
    try check(waitUntil(3.0) {
        shellA.terminal.plainText().contains("ECHO:ping")
    }, "Interactive input sent through right inspector shell round-trips over real worker PTY")

    guard let canvas = findViews(of: TerminalCanvasView.self, in: contentView).first else {
        throw CheckError(description: "Expected TerminalCanvasView in open right inspector")
    }
    let canvasFrame = canvas.convert(canvas.bounds, to: nil)
    let paneFrameRunning = paneInitial.convert(paneInitial.bounds, to: nil)
    try check(canvasFrame.minX >= paneFrameRunning.maxX - 2,
              "Terminal canvas never overlaps GuestPane: canvas=\(canvasFrame), pane=\(paneFrameRunning)")
    try check(canvasFrame.width >= 335 && canvasFrame.width <= 345,
              "Right inspector terminal uses default 340pt width on 1200pt window: \(canvasFrame.width)")

    // 6b. Multi-subtab shell workflow: open a second Terminal subtab, verify independent PTYs, and switch across inspector tools.
    let tabsA = library.sideTabs(for: diskA)
    guard tabsA.selectedTool == .shell, let firstSubtabA = tabsA.activeTerminalSubtab else {
        throw CheckError(description: "Expected active first Shell tab and subtab on Alpha")
    }
    let singleTabCanvasHeight = canvas.convert(canvas.bounds, to: nil).height
    let secondSubtabA = tabsA.addTerminalSubtab()
    let secondShellA = secondSubtabA.shellSlot.session
    defer { secondShellA.disconnect() }
    try check(waitUntil(5.0) {
        secondShellA.connected && secondShellA.terminal.plainText().contains("RIGHT_MENU_E2E_READY")
    }, "Second Shell subtab auto-connects its own live SSH PTY")
    if let twoTabCanvas = findViews(of: TerminalCanvasView.self, in: contentView).first {
        let twoTabHeight = twoTabCanvas.convert(twoTabCanvas.bounds, to: nil).height
        try check(twoTabHeight < singleTabCanvasHeight - 20,
                  "Auto-hiding subtab strip appears only when 2+ shells are open (\(twoTabHeight) vs \(singleTabCanvasHeight))")
    }
    secondShellA.sendInput("tab2\r")
    try check(waitUntil(3.0) {
        secondShellA.terminal.plainText().contains("ECHO:tab2")
    }, "Second Shell subtab round-trips input independently")
    try check(!shellA.terminal.plainText().contains("ECHO:tab2"), "First Shell subtab stays isolated from second subtab's output")
    try check(!secondShellA.terminal.plainText().contains("ECHO:ping"), "Second Shell subtab stays isolated from first subtab's output")

    // Closing the second subtab disconnects it, hides the subtab bar again, and returns to the first subtab.
    tabsA.closeTerminalSubtab(secondSubtabA.id)
    try check(waitUntil(2.0) {
        !secondShellA.connected && tabsA.activeTerminalSubtabID == firstSubtabA.id && shellA.connected
    }, "Closing second Shell subtab disconnects its PTY and reactivates first Shell subtab")

    // 6c. Opening tool panes via Jump-Bar / shortcuts mounts each pane and preserves live shell when returning to Terminal.
    for tool in [MachineSideTool.backups, .checkpoints, .updates, .ports, .shares, .memory, .settings] {
        tabsA.selectTool(tool)
        try check(waitUntil(2.0) {
            library.inspectorShown && findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
        }, "Opening \(tool.title) replaces terminal canvas while keeping inspector open")
    }
    tabsA.selectTool(.shell)
    try check(waitUntil(2.0) {
        !findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
            && shellA.connected
            && shellA.terminal.plainText().contains("ECHO:ping")
    }, "Returning to Terminal restores live TerminalCanvasView and preserved PTY history")
    let reopenedShellA = shellA

    // 7. Narrowing the window clamps the right inspector width so main area never collapses.
    win.setContentSize(NSSize(width: 860, height: 720))
    try check(waitUntil(2.0) {
        guard let c = findViews(of: TerminalCanvasView.self, in: contentView).first else { return false }
        return c.convert(c.bounds, to: nil).width <= 340
    }, "Narrowing window clamps right inspector width cleanly")
    let narrowPaneFrame = paneInitial.convert(paneInitial.bounds, to: nil)
    try check(narrowPaneFrame.width >= 300, "Center GuestPane keeps >=300pt usable width when window is narrow: \(narrowPaneFrame.width)")

    win.setContentSize(NSSize(width: 1200, height: 720))
    pumpMainRunLoop(0.2)

    // 8. Switching to stopped Beta keeps right inspector open and swaps to Beta's shell.
    library.selected = diskB
    try check(waitUntil(2.0) {
        findViews(of: TerminalCanvasView.self, in: contentView).first?.session === shellB
            && library.inspectorShown
    }, "Switching to stopped Beta keeps right inspector open and swaps to Beta's TerminalCanvasView")
    try checkEqual(shellB.terminal.plainText(), "[Virtual machine stopped]", "Beta shell shows stopped status without Alpha output")

    // Switching back to Alpha restores Alpha's live terminal and scrollback.
    library.selected = diskA
    try check(waitUntil(2.0) {
        !findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
            && reopenedShellA.terminal.plainText().contains("ECHO:ping")
    }, "Switching back to Alpha restores live TerminalCanvasView and preserved PTY history")

    // 9. Toggling Inspector closed hides the panel and expands GuestPane back across the full width beside Left Sidebar.
    NotificationCenter.default.post(name: .vmmToggleInspector, object: nil)
    try check(waitUntil(2.0) {
        !library.inspectorShown && findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
    }, "Toggling Inspector closed unmounts TerminalCanvasView")
    pumpMainRunLoop(0.15)
    let paneWidthAfterClose = paneInitial.convert(paneInitial.bounds, to: nil).width
    try check(abs(paneWidthAfterClose - (win.frame.width - 217)) <= 6,
              "Closing right inspector restores full detail width to GuestPane: \(paneWidthAfterClose) vs expected \(win.frame.width - 217)")

    // 10. Reopening Inspector restores Alpha's live session, and halting Alpha cleanly resets it.
    NotificationCenter.default.post(name: .vmmToggleInspector, object: nil)
    try check(waitUntil(2.0) {
        library.inspectorShown && !findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
    }, "Reopening right inspector restores live terminal")

    sessionA.halt()
    try check(waitUntil(2.0) {
        !reopenedShellA.connected
            && !findViews(of: TerminalCanvasView.self, in: contentView).isEmpty
            && reopenedShellA.terminal.plainText().contains("[Virtual machine stopped]")
    }, "Halting VM while right inspector is open disconnects shell and records stopped message")

    // 11. Stop request opens native confirmation sheet before halting in Workspace.
    sessionA.stopped = false
    sessionA.paused = false

    func pressSheetButton(titled title: String, in parent: NSWindow) -> Bool {
        waitUntil(2.0) {
            guard let sheet = parent.attachedSheet, let sheetView = sheet.contentView else { return false }
            sheetView.layoutSubtreeIfNeeded()
            if let btn = findViews(of: NSButton.self, in: sheetView).first(where: { $0.title == title }), btn.isEnabled {
                btn.performClick(nil)
                return true
            }
            let (chars, code): (String, UInt16) = title == "Cancel" ? ("\u{1b}", 53) : ("\r", 36)
            if let ev = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: sheet.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: code
            ), sheet.performKeyEquivalent(with: ev) {
                return true
            }
            let proxies = findViews(of: NSView.self, in: sheetView)
                .filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
                .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
            if proxies.count >= 2 {
                let target = title == "Cancel" ? proxies[0] : proxies[proxies.count - 1]
                clickView(target, in: sheet)
                return true
            }
            return false
        }
    }

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    pumpMainRunLoop(0.1)
    NotificationCenter.default.post(name: .vmmRequestStop, object: diskA)
    try check(waitUntil(2.0) {
        win.attachedSheet != nil
    }, "Stop request in Workspace window presents confirmation alert sheet")
    try check(!sessionA.stopped, "Opening Stop confirmation sheet does not stop VM immediately")

    try check(pressSheetButton(titled: "Cancel", in: win), "Press Cancel in Stop confirmation sheet")
    try check(waitUntil(2.0) {
        win.attachedSheet == nil
    }, "Cancel dismisses Stop confirmation sheet")
    try check(!sessionA.stopped, "Cancelling Stop confirmation leaves VM running")

    NotificationCenter.default.post(name: .vmmRequestStop, object: diskA)
    try check(waitUntil(2.0) {
        win.attachedSheet != nil
    }, "Second Stop request presents confirmation alert sheet")
    try check(pressSheetButton(titled: "Stop", in: win), "Press Stop in Stop confirmation sheet")
    try check(waitUntil(2.0) {
        win.attachedSheet == nil && sessionA.stopped
    }, "Confirming Stop in sheet dismisses sheet and stops VM")
}

func testRightMenuTabSystemEndToEnd() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let disk = "/tmp/vmm-test-right-menu-tab-system/disk.img"
    let tabs = MachineSideTabs(disk: disk)
    let tabsSlot = SideTabsSlot(tabs)

    final class PanelBox: ObservableObject {
        @Published var state = MachineSidePanelState(isPresented: true)
    }
    struct HostView: View {
        let disk: String
        @ObservedObject var tabsSlot: SideTabsSlot
        @ObservedObject var panelBox: PanelBox

        var body: some View {
            HStack(spacing: 0) {
                Color(red: 0.1, green: 0.2, blue: 0.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if panelBox.state.isPresented {
                    Divider()
                    MachineSidePanel(
                        disk: disk,
                        running: true,
                        paused: false,
                        ip: nil,
                        sshReady: false,
                        tabsSlot: tabsSlot,
                        panel: $panelBox.state
                    )
                    .frame(width: 340)
                }
            }
        }
    }

    let panelBox = PanelBox()
    let hc = NSHostingController(rootView: HostView(disk: disk, tabsSlot: tabsSlot, panelBox: panelBox))
    let window = NSWindow(contentViewController: hc)
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.fullSizeContentView)
    window.toolbarStyle = .unified
    window.setContentSize(NSSize(width: 1000, height: 640))
    window.makeKeyAndOrderFront(nil)
    defer {
        tabs.disconnectAll()
        window.orderOut(nil)
        window.close()
        pumpMainRunLoop(0.05)
    }

    func waitUntil(_ timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            pumpMainRunLoop(0.05)
        }
        return predicate()
    }

    func clickSheetButton(_ title: String, on parent: NSWindow) -> Bool {
        guard waitUntil(2.0, {
            guard let sheet = parent.attachedSheet, let sheetView = sheet.contentView else { return false }
            return findViews(of: NSButton.self, in: sheetView).contains { $0.title == title && $0.isEnabled }
        }), let sheet = parent.attachedSheet, let sheetView = sheet.contentView,
           let btn = findViews(of: NSButton.self, in: sheetView).first(where: { $0.title == title }) else {
            return false
        }
        btn.performClick(nil)
        pumpMainRunLoop(0.15)
        return true
    }

    // 1. Select Terminal in the segmented inspector control.
    tabs.selectTool(.shell)
    try check(waitUntil(2.0) {
        guard let root = window.contentView else { return false }
        return !findViews(of: TerminalCanvasView.self, in: root).isEmpty
    }, "TerminalCanvasView mounts when the Terminal tool is selected")
    pumpMainRunLoop(0.2)

    // Verify TerminalCanvasView is positioned strictly below the 42pt Inspector header bar (no subtab bar when 1 tab is open).
    if let root = window.contentView,
       let canvas = findViews(of: TerminalCanvasView.self, in: root).first {
        let canvasFrame = canvas.convert(canvas.bounds, to: nil)
        try check(canvasFrame.maxY <= root.bounds.height - 40,
                  "TerminalCanvasView renders below the 42pt Inspector header bar: canvasMaxY=\(canvasFrame.maxY), rootHeight=\(root.bounds.height)")
    }

    // 2. Add 2 more terminal subtabs (3 total).
    try checkEqual(tabs.terminalSubtabs.count, 1, "Terminal starts with 1 subtab")
    _ = tabs.addTerminalSubtab()
    _ = tabs.addTerminalSubtab()
    try checkEqual(tabs.terminalSubtabs.count, 3, "Three terminal subtabs open inside Terminal")

    let subtabIDs = tabs.terminalSubtabs.map(\.id)
    let subtabSessions = tabs.terminalSubtabs.map(\.shellSlot.session)
    try checkEqual(Set(subtabIDs).count, 3, "All 3 terminal subtabs have distinct IDs")

    // Switching subtabs swaps the mounted TerminalCanvasView to the selected subtab's ShellSession.
    tabs.selectTerminalSubtab(subtabIDs[0])
    try check(waitUntil(2.0) {
        guard let root = window.contentView else { return false }
        return findViews(of: TerminalCanvasView.self, in: root).first?.session === subtabSessions[0]
    }, "Selecting first subtab mounts first ShellSession")
    tabs.selectTerminalSubtab(subtabIDs[2])
    try check(waitUntil(2.0) {
        guard let root = window.contentView else { return false }
        return findViews(of: TerminalCanvasView.self, in: root).first?.session === subtabSessions[2]
    }, "Selecting third subtab mounts third ShellSession")

    // 3. Switching to another tool unmounts the terminal but keeps every session; no close alert exists.
    tabs.selectTool(.backups)
    try check(waitUntil(2.0) {
        guard let root = window.contentView else { return false }
        return findViews(of: TerminalCanvasView.self, in: root).isEmpty
    }, "Selecting Backups replaces the terminal canvas")
    try checkEqual(tabs.terminalSubtabs.count, 3, "Switching tools keeps all 3 terminal subtabs")
    try check(window.attachedSheet == nil, "Switching tools shows no alert")

    tabs.selectTool(.shell)
    try check(waitUntil(2.0) {
        guard let root = window.contentView else { return false }
        return findViews(of: TerminalCanvasView.self, in: root).first?.session === subtabSessions[2]
    }, "Returning to Terminal restores the active subtab")

    // 4. Closing every subtab leaves one fresh session and keeps the inspector open.
    for id in subtabIDs {
        tabs.closeTerminalSubtab(id)
    }
    try check(waitUntil(2.0) {
        tabs.terminalSubtabs.count == 1
            && !subtabIDs.contains(tabs.terminalSubtabs[0].id)
            && panelBox.state.isPresented
            && tabs.selectedTool == .shell
    }, "Closing the last subtab opens a fresh session and keeps the inspector visible")
}

func testGuestAudioDeviceConfiguration() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let dir = support.appendingPathComponent("machines/AudioTest", isDirectory: true)
    let disk = dir.appendingPathComponent("disk.img")
    try writePartitionedDisk(at: disk, gib: 8)
    let iso = support.appendingPathComponent("boot.iso")
    let preseed = support.appendingPathComponent("preseed.img")
    try writePartitionedDisk(at: iso, gib: 1)
    try writePartitionedDisk(at: preseed, gib: 1)

    let guestConfig = try Guest.configuration(disk: disk, extra: [], pointer: true, keyboard: true)
    try checkEqual(guestConfig.audioDevices.count, 1, "guest VM attaches one VirtIO sound device")
    guard let sound = guestConfig.audioDevices.first as? VZVirtioSoundDeviceConfiguration else {
        throw CheckError(description: "guest audio device is not VZVirtioSoundDeviceConfiguration")
    }
    try checkEqual(sound.streams.count, 1, "VirtIO sound device exposes output stream")
    guard let output = sound.streams.first as? VZVirtioSoundDeviceOutputStreamConfiguration else {
        throw CheckError(description: "VirtIO sound stream is not VZVirtioSoundDeviceOutputStreamConfiguration")
    }
    try check(output.sink is VZHostAudioOutputStreamSink, "VirtIO sound output routes to host audio output sink")

    let headlessConfig = try Guest.configuration(
        disk: disk,
        extra: [],
        pointer: false,
        keyboard: false,
        attachAudio: true,
        hostAudio: false
    )
    try checkEqual(headlessConfig.audioDevices.count, 1, "headless SSH-verify VM preserves VirtIO sound PCI device")
    guard let headlessSound = headlessConfig.audioDevices.first as? VZVirtioSoundDeviceConfiguration,
          let headlessOutput = headlessSound.streams.first as? VZVirtioSoundDeviceOutputStreamConfiguration else {
        throw CheckError(description: "headless audio stream missing")
    }
    try check(headlessOutput.sink == nil, "headless SSH-verify VM omits host audio sink so CoreAudio stays untouched")

    let legacyConfig = try Guest.configuration(
        disk: disk,
        extra: [],
        pointer: true,
        keyboard: true,
        attachAudio: false
    )
    try check(legacyConfig.audioDevices.isEmpty, "legacy restore configuration omits audio device")

    let installerConfig = try Guest.configuration(disk: disk, extra: [iso, preseed], pointer: false, keyboard: false)
    try check(installerConfig.audioDevices.isEmpty, "installer VM does not attach an audio device")
    let installerTags = installerConfig.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
    try checkEqual(installerTags, [], "installer VM does not attach VirtioFS devices")

    if ProcessInfo.processInfo.environment["VMM_VZ_TESTS"] == "1" {
        try guestConfig.validate()
        try headlessConfig.validate()
        try legacyConfig.validate()
        #if arch(arm64)
        try guestConfig.validateSaveRestoreSupport()
        try headlessConfig.validateSaveRestoreSupport()
        try legacyConfig.validateSaveRestoreSupport()
        #endif
    }
}

func testRestoreErrorFallbackAndPauseCleanupRace() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDir = support.appendingPathComponent("snapshots/debian", isDirectory: true)
    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
    try writePartitionedDisk(at: snapDir.appendingPathComponent("disk.img"), gib: 8)
    try Data("efi".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil)

    guard case .success(let alphaDisk) = Worker.cloneMachine(dir: support, name: "RestoreAlpha") else {
        throw CheckError(description: "failed to clone RestoreAlpha")
    }
    let alphaURL = URL(fileURLWithPath: alphaDisk)
    let alphaDir = alphaURL.deletingLastPathComponent()
    try Data("vz-legacy".utf8).write(to: GuestPause.state(beside: alphaURL))
    try makeSolidPNG(color: .green).write(to: GuestPause.preview(beside: alphaURL))
    try checkEqual(Worker.markPaused(disk: alphaURL), nil)

    // Renaming while paused intentionally defers rewriting cidata.img until the next unpaused prepare_boot.
    guard case .success(let renamedDisk) = Worker.renameMachine(dir: support, disk: alphaDisk, name: "RestoreRenamed") else {
        throw CheckError(description: "failed to rename paused RestoreAlpha")
    }
    let renamedURL = URL(fileURLWithPath: renamedDisk)
    let renamedDir = renamedURL.deletingLastPathComponent()
    let seedBefore = try Data(contentsOf: renamedDir.appendingPathComponent("cidata.img"))
    try check(
        seedBefore.range(of: Data("local-hostname: restorerenamed".utf8)) == nil,
        "paused rename defers cidata.img rewrite until unpaused boot"
    )

    // 1. VZError.restore with attachAudio == true retries legacy attachAudio == false first without deleting pause state.
    let session = GuestSession(
        disk: renamedDisk,
        paused: true,
        previewPath: GuestPause.preview(beside: renamedURL).path
    )
    let restoreErr = NSError(domain: VZErrorDomain, code: VZError.Code.restore.rawValue)
    var retriedLegacy = false
    session.stopped = false
    session.handleRestoreError(
        session.currentGeneration,
        vm: nil,
        disk: renamedURL,
        pointer: true,
        attachAudio: true,
        error: restoreErr,
        retryLegacyAudio: { disk, pointer in
            retriedLegacy = (disk == renamedURL && pointer)
        }
    )
    try check(retriedLegacy, "VZError.restore with attachAudio=true retries legacy audio-less restore first")
    try check(GuestPause.isPaused(beside: renamedURL), "legacy retry preserves paused.vzvmsave on disk")

    // 2. Non-VZError.restore errors fail cleanly without deleting paused.vzvmsave.
    let internalErr = NSError(
        domain: VZErrorDomain,
        code: VZError.Code.internalError.rawValue,
        userInfo: [NSLocalizedDescriptionKey: "Internal error"]
    )
    session.handleRestoreError(
        session.currentGeneration,
        vm: nil,
        disk: renamedURL,
        pointer: true,
        attachAudio: false,
        error: internalErr
    )
    try check(session.paused && session.stopped && !session.starting, "non-restore error returns session to paused+stopped")
    try checkEqual(session.error, "Internal error")
    try check(GuestPause.isPaused(beside: renamedURL), "non-restore error keeps paused.vzvmsave intact")

    // 3. VZError.restore after legacy retry falls back via dropUnrestorablePause:
    //    keeps starting == true throughout, finishes clearPaused BEFORE cold boot, and lets prepare_boot refresh cidata.img.
    session.error = nil
    try Data("192.168.64.55\n".utf8).write(to: renamedDir.appendingPathComponent("ip"))
    try Data("ok\n".utf8).write(to: renamedDir.appendingPathComponent("ssh-ready"))

    var coldBootRan = false
    var startingAtBoot = false
    var pausedClearedBeforeBoot = false
    var staleSSHFilesClearedBeforeBoot = false
    session.stopped = false
    session.handleRestoreError(
        session.currentGeneration,
        vm: nil,
        disk: renamedURL,
        pointer: true,
        attachAudio: false,
        error: restoreErr,
        fallbackColdBoot: { disk, pointer in
            session.dropUnrestorablePause(disk, pointer: pointer) { bootDisk, bootPointer in
                startingAtBoot = session.starting
                pausedClearedBeforeBoot = !GuestPause.isPaused(beside: bootDisk)
                staleSSHFilesClearedBeforeBoot = !FileManager.default.fileExists(atPath: renamedDir.appendingPathComponent("ip").path)
                    && !FileManager.default.fileExists(atPath: renamedDir.appendingPathComponent("ssh-ready").path)
                _ = try? Guest.configuration(disk: bootDisk, extra: [], pointer: bootPointer, keyboard: bootPointer)
                coldBootRan = true
            }
        }
    )
    try check(session.starting, "fallback cold boot keeps starting == true so Pause and quit-pause cannot fire early")
    try check(!session.paused && !session.stopped, "fallback cold boot transitions out of paused while starting")
    try check(session.pausePreview == nil, "fallback cold boot clears stale pause preview")
    try check(!session.needsPauseOnQuit, "starting fallback cold boot does not trigger needsPauseOnQuit")

    let fallbackDeadline = Date().addingTimeInterval(3.0)
    while !coldBootRan && Date() < fallbackDeadline {
        pumpMainRunLoop(0.02)
    }
    try check(coldBootRan, "dropUnrestorablePause invoked cold boot after clearing pause state")
    try check(startingAtBoot, "starting remained true until cold boot began")
    try check(pausedClearedBeforeBoot, "Worker.clearPaused completed before Guest.configuration ran")
    try check(staleSSHFilesClearedBeforeBoot, "stale ip and ssh-ready were removed before cold boot")
    let seedAfter = try Data(contentsOf: renamedDir.appendingPathComponent("cidata.img"))
    try check(
        seedAfter.range(of: Data("local-hostname: restorerenamed".utf8)) != nil,
        "prepare_boot refreshed cidata.img for renamed VM once clearPaused finished first"
    )
    session.halt()

    // 4. Calling halt() while clearPaused is in flight cancels the pending cold boot.
    guard case .success(let cancelDisk) = Worker.cloneMachine(dir: support, name: "RestoreCancel") else {
        throw CheckError(description: "failed to clone RestoreCancel")
    }
    let cancelURL = URL(fileURLWithPath: cancelDisk)
    try Data("vz-cancel".utf8).write(to: GuestPause.state(beside: cancelURL))
    try checkEqual(Worker.markPaused(disk: cancelURL), nil)
    let cancelSession = GuestSession(disk: cancelDisk, paused: true, previewPath: nil)
    var cancelledBootRan = false
    cancelSession.dropUnrestorablePause(cancelURL, pointer: true) { _, _ in
        cancelledBootRan = true
    }
    cancelSession.halt()
    let clearDeadline = Date().addingTimeInterval(3.0)
    while GuestPause.isPaused(beside: cancelURL) && Date() < clearDeadline {
        pumpMainRunLoop(0.02)
    }
    pumpMainRunLoop(0.05)
    try check(!GuestPause.isPaused(beside: cancelURL), "clearPaused still cleans up pause files after halt()")
    try check(!cancelledBootRan, "halt() during clearPaused cancels cold boot")
    try check(cancelSession.stopped && !cancelSession.starting, "cancelled session stays stopped")
    _ = alphaDir

    // 5. Live Virtualization check (signed + hypervisor): a VM saved without audio resumes cleanly via legacy retry.
    #if arch(arm64)
    if ProcessInfo.processInfo.environment["VMM_VZ_TESTS"] == "1" {
        guard case .success(let liveDisk) = Worker.cloneMachine(dir: support, name: "RestoreLiveLegacy") else {
            throw CheckError(description: "failed to clone RestoreLiveLegacy")
        }
        let liveURL = URL(fileURLWithPath: liveDisk)
        if let legacyVM = try? Guest.boot(disk: liveURL, pointer: true, attachAudio: false) {
            var started = false
            legacyVM.start { res in
                if case .success = res { started = true }
            }
            let startLimit = Date().addingTimeInterval(5.0)
            while !started && legacyVM.state != .error && Date() < startLimit {
                pumpMainRunLoop(0.05)
            }
            if started {
                var pausedOK = false
                legacyVM.pause { res in
                    if case .success = res { pausedOK = true }
                }
                let pauseLimit = Date().addingTimeInterval(5.0)
                while !pausedOK && Date() < pauseLimit {
                    pumpMainRunLoop(0.05)
                }
                try check(pausedOK, "legacy audio-less VM paused")

                let saveURL = GuestPause.state(beside: liveURL)
                var saveErr: Error?
                var saveDone = false
                legacyVM.saveMachineStateTo(url: saveURL) { err in
                    saveErr = err
                    saveDone = true
                }
                let saveLimit = Date().addingTimeInterval(10.0)
                while !saveDone && Date() < saveLimit {
                    pumpMainRunLoop(0.05)
                }
                try check(saveErr == nil, "legacy audio-less VM saved state: \(String(describing: saveErr))")
                try checkEqual(Worker.markPaused(disk: liveURL), nil)

                var stopDone = false
                legacyVM.stop { _ in stopDone = true }
                let stopLimit = Date().addingTimeInterval(5.0)
                while !stopDone && Date() < stopLimit {
                    pumpMainRunLoop(0.05)
                }

                let liveSession = GuestSession(disk: liveDisk, paused: true, previewPath: nil)
                defer { liveSession.halt() }
                liveSession.bootDisk(liveDisk, pointer: true)
                let resumeLimit = Date().addingTimeInterval(10.0)
                while (liveSession.starting || liveSession.paused || liveSession.stopped) && liveSession.error == nil && Date() < resumeLimit {
                    pumpMainRunLoop(0.05)
                }
                try checkEqual(liveSession.error, nil, "resuming pre-audio paused VM succeeded via legacy retry")
                try check(!liveSession.stopped && !liveSession.paused && !liveSession.starting, "pre-audio paused VM resumed to running")
                try check(!GuestPause.isPaused(beside: liveURL), "resumed pre-audio VM cleared pause files")
            }
        }
    }
    #endif
}

@MainActor
func testControlServerAndVirtioFSShares() throws {
    let base = SupportDir.url.appendingPathComponent("control-test-\(UUID().uuidString)", isDirectory: true)
    let prevEnv = ProcessInfo.processInfo.environment["VMM_DIR"]
    setenv("VMM_DIR", base.path, 1)
    defer {
        if let prevEnv {
            setenv("VMM_DIR", prevEnv, 1)
        } else {
            unsetenv("VMM_DIR")
        }
        try? FileManager.default.removeItem(at: base)
    }

    let snapDir = base.appendingPathComponent("snapshots/debian", isDirectory: true)
    try writePartitionedDisk(at: snapDir.appendingPathComponent("disk.img"), gib: 8)
    try Data("nvram".utf8).write(to: snapDir.appendingPathComponent("nvram.bin"))
    let sshDir = base.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: base), nil)

    let sharedHost = base.appendingPathComponent("shared-workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: sharedHost, withIntermediateDirectories: true)

    let library = LibraryModel()
    library.appear()
    try check(library.snapshotReady, "library sees ready golden snapshot")

    guard let server = ControlServer(library: library, supportURL: base) else {
        throw CheckError(description: "ControlServer failed to bind loopback socket")
    }
    defer { server.stop() }

    let infoURL = ControlServer.infoURL(in: base)
    try check(FileManager.default.fileExists(atPath: infoURL.path), "control.json written")
    let perms = (try FileManager.default.attributesOfItem(atPath: infoURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    try checkEqual(perms & 0o777, 0o600, "control.json has 0600 permissions")

    let infoData = try Data(contentsOf: infoURL)
    let infoObj = try JSONSerialization.jsonObject(with: infoData) as? [String: Any]
    let port = UInt16((infoObj?["port"] as? Int) ?? 0)
    let token = (infoObj?["token"] as? String) ?? ""
    try check(port > 0 && !token.isEmpty, "control.json contains port and token")

    func sendControl(_ payload: [String: Any]) throws -> [String: Any] {
        var req = payload
        if req["token"] == nil {
            req["token"] = token
        }
        var result: [String: Any]?
        var failure: String?
        var done = false
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                failure = "socket() failed"
                done = true
                return
            }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0, var body = try? JSONSerialization.data(withJSONObject: req) else {
                failure = "connect/serialize failed"
                done = true
                return
            }
            body.append(0x0A)
            _ = body.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base, body.count)
            }
            var reply = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                        reply.append(contentsOf: buf[0..<nl])
                        break
                    }
                    reply.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            result = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
            done = true
        }
        let deadline = Date().addingTimeInterval(5.0)
        while !done && Date() < deadline {
            pumpMainRunLoop(0.02)
        }
        if let failure {
            throw CheckError(description: failure)
        }
        guard let result else {
            throw CheckError(description: "no JSON reply from ControlServer")
        }
        return result
    }

    // Wrong token is rejected.
    let badAuth = try sendControl(["token": "wrong", "op": "ping"])
    try checkEqual(badAuth["ok"] as? Bool, false, "unauthorized token rejected")

    // Create VM with shared folder (start: false so it works without booting VZ).
    let created = try sendControl([
        "op": "create",
        "name": "Agent Base",
        "start": false,
        "cpu": 2,
        "memoryGB": 2,
        "shares": [
            ["hostPath": sharedHost.path, "guestPath": "/mnt/work", "readOnly": true],
        ],
    ])
    try checkEqual(created["ok"] as? Bool, true, "ControlServer create succeeded: \(created)")
    try checkEqual(library.machines.map(\.name), ["Agent Base"], "LibraryModel updated immediately")

    let baseDisk = URL(fileURLWithPath: library.machines[0].disk)
    let vzConfig = try Guest.configuration(disk: baseDisk, extra: [], pointer: true)
    let shareTags = vzConfig.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
    try checkEqual(shareTags, ["vmmshares"], "VirtioFS live multiplexer device attached")
    let muxShare = (vzConfig.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration)?.share as? VZMultipleDirectoryShare
    try check(muxShare?.directories["vmmshare0"] != nil, "VZMultipleDirectoryShare exposes vmmshare0 directory")
    try checkEqual(vzConfig.serialPorts.count, 1, "VirtIO serial console (/dev/hvc0) attached on prepared boot")

    // Fork a second VM from "Agent Base" and verify it inherits shares and gets its own key.
    let forked = try sendControl([
        "op": "create",
        "name": "Agent Fork",
        "from": "Agent Base",
        "start": false,
    ])
    try checkEqual(forked["ok"] as? Bool, true, "ControlServer fork succeeded: \(forked)")
    try checkEqual(library.machines.count, 2, "both base and fork present in LibraryModel")
    let forkMachine = (forked["machine"] as? [String: Any])
    let forkShares = (forkMachine?["sharedFolders"] as? [[String: Any]]) ?? []
    try checkEqual(forkShares.count, 1, "forked VM inherited VirtioFS shared folder")

    // Persisted port forwards + ControlServer sync-ports + APFS checkpoints create/restore/delete.
    // Verify in-use Mac host ports are rejected when host socket binding is available in this test environment.
    do {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if sock >= 0 {
            defer { _ = Darwin.close(sock) }
            var reuse: Int32 = 1
            _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = INADDR_ANY
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 && Darwin.listen(sock, 4) == 0 {
                var boundAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.getsockname(sock, $0, &addrLen)
                    }
                }
                let busyPort = Int(UInt16(bigEndian: boundAddr.sin_port))
                if busyPort > 0 {
                    try check(
                        Worker.checkHostPortAvailable(busyPort) != nil,
                        "Worker.checkHostPortAvailable rejects host port bound on 0.0.0.0:\(busyPort)"
                    )
                    let (_, busyErr) = Worker.savePorts(
                        disk: baseDisk,
                        items: [PortForwardItem(hostPort: busyPort, guestPort: 8080, label: "Busy", enabled: true)]
                    )
                    try check(busyErr != nil, "Worker.savePorts rejects in-use Mac host port \(busyPort)")
                }
            }
        }
    }

    let (savedPorts, portErr) = Worker.savePorts(
        disk: baseDisk,
        items: [
            PortForwardItem(hostPort: 49111, guestPort: 1111, label: "Zola", enabled: true),
            PortForwardItem(hostPort: 5432, guestPort: 5432, label: "Postgres", enabled: false),
        ]
    )
    try checkEqual(portErr, nil, "Worker.savePorts succeeds")
    try checkEqual(savedPorts.count, 2, "two persisted port rules saved")
    try checkEqual(Worker.ports(disk: baseDisk, activeOnly: true).map(\.hostPort), [49111], "activeOnly filters enabled forwards")
    let syncPortsReply = try sendControl(["op": "sync-ports", "vm": "Agent Base"])
    try checkEqual(syncPortsReply["ok"] as? Bool, true, "ControlServer sync-ports succeeds")

    let cpCreated = try sendControl([
        "op": "checkpoint",
        "vm": "Agent Base",
        "action": "create",
        "name": "Clean base",
    ])
    try checkEqual(cpCreated["ok"] as? Bool, true, "ControlServer checkpoint create succeeds: \(cpCreated)")
    let cpMeta = cpCreated["checkpoint"] as? [String: Any]
    guard let cpID = cpMeta?["id"] as? String, !cpID.isEmpty else {
        throw CheckError(description: "checkpoint ID returned")
    }

    // Mutate ports.json after checkpoint, then restore checkpoint and verify ports.json rolled back to 2 rules!
    let (_, portErr2) = Worker.savePorts(disk: baseDisk, items: [])
    try checkEqual(portErr2, nil)
    try checkEqual(Worker.ports(disk: baseDisk).count, 0, "ports cleared after checkpoint")

    let cpRestored = try sendControl([
        "op": "checkpoint",
        "vm": "Agent Base",
        "action": "restore",
        "id": cpID,
    ])
    try checkEqual(cpRestored["ok"] as? Bool, true, "ControlServer checkpoint restore succeeds: \(cpRestored)")
    try checkEqual(Worker.ports(disk: baseDisk).count, 2, "checkpoint restore rolled back sidecar ports.json via APFS CoW")

    let (remainingCPs, cpDelErr) = Worker.checkpoints(disk: baseDisk, op: "delete", id: cpID)
    try checkEqual(cpDelErr, nil, "Worker.checkpoints delete succeeds")
    try checkEqual(remainingCPs.count, 0, "checkpoint deleted cleanly")

    // Rename & delete via ControlServer.
    let renamed = try sendControl([
        "op": "control",
        "vm": "Agent Fork",
        "action": "rename",
        "name": "Agent Fork 2",
    ])
    try checkEqual(renamed["ok"] as? Bool, true)
    try check(library.machines.contains(where: { $0.name == "Agent Fork 2" }))

    let deleted = try sendControl([
        "op": "control",
        "vm": "Agent Fork 2",
        "action": "delete",
    ])
    try checkEqual(deleted["ok"] as? Bool, true)
    try checkEqual(library.machines.map(\.name), ["Agent Base"])

    server.stop()
    try check(!FileManager.default.fileExists(atPath: infoURL.path), "control.json cleaned up on stop")
}

func testChannelBackupsUIAndFFI() throws {
    let base = SupportDir.url.appendingPathComponent("channel-backup-ui-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }

    let vmDir = base.appendingPathComponent("machines/AppVM", isDirectory: true)
    let diskURL = vmDir.appendingPathComponent("disk.img")
    try writePartitionedDisk(at: diskURL, gib: 8)
    let sshDir = base.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("key".utf8).write(to: sshDir.appendingPathComponent("id_ed25519"))

    // Exercise the channel-driven BackupChannelStore (mpsc channels, zero mutexes).
    let store = BackupChannelStore()
    store.attach(disk: diskURL.path)
    var deadline = Date().addingTimeInterval(3.0)
    while store.state == nil && Date() < deadline {
        pumpMainRunLoop(0.02)
    }
    try check(store.state != nil, "BackupChannelStore loaded state over Rust mpsc channel")
    try checkEqual(store.state?.configPath, "/etc/borgmatic/config.yaml")
    try checkEqual(store.state?.config.paths ?? [], [])
    try checkEqual(store.state?.config.configExists ?? true, false)

    // Editing borgmatic config requires the VM to be running (generated inside the VM, never on macOS).
    store.addPaths(["~/.bashrc", "~/.local/share/Anki2"])
    deadline = Date().addingTimeInterval(3.0)
    while store.error == nil && Date() < deadline {
        pumpMainRunLoop(0.02)
    }
    try check(
        (store.error ?? "").contains("Start the VM first"),
        "Offline addPaths reports that the VM must be started first"
    )
    store.disconnect()

    // Layout and render MachineBackupsView inside an AppKit hosting view at narrow (320pt) and default (480pt) panel widths.
    try check(isNewerVersion("1.4.4", than: "1.4.3"), "detects newer patch version")
    try check(isNewerVersion("1.4.10", than: "1.4.9"), "compares multi-digit semver numerically")
    try check(!isNewerVersion("1.4.4", than: "1.4.4"), "same version is not an update")
    try check(!isNewerVersion("1.4.3", than: "1.4.4"), "older version is not an update")
    let sampleKinds: [String: String] = [
        "/home/debian/.ssh/authorized_keys": "file",
        "/home/debian/.bashrc": "file",
        "/etc/apt/sources.list.d": "dir",
        "/home/debian/data.db": "dir",
        "/home/debian/custom_store": "sqlite",
    ]
    try checkEqual(iconForPath("/home/debian/.ssh/authorized_keys", kinds: sampleKinds), "doc")
    try checkEqual(iconForPath("~/.ssh/authorized_keys", kinds: sampleKinds), "doc")
    try checkEqual(iconForPath("~/.bashrc", kinds: sampleKinds), "doc")
    try checkEqual(iconForPath("/etc/apt/sources.list.d", kinds: sampleKinds), "folder")
    try checkEqual(iconForPath("/home/debian/data.db", kinds: sampleKinds), "folder")
    try checkEqual(iconForPath("/home/debian/custom_store", kinds: sampleKinds), "cylinder.split.1x2")

    let store320 = BackupChannelStore()
    let store480 = BackupChannelStore()
    let host320 = NSHostingView(
        rootView: MachineBackupsView(disk: diskURL.path, running: true, paused: false, transitioning: false, sshReady: true, store: store320)
    )
    host320.frame = NSRect(x: 0, y: 0, width: 320, height: 640)
    host320.layoutSubtreeIfNeeded()
    let host480 = NSHostingView(
        rootView: MachineBackupsView(disk: diskURL.path, running: false, paused: false, transitioning: false, store: store480)
    )
    host480.frame = NSRect(x: 0, y: 0, width: 480, height: 640)
    host480.layoutSubtreeIfNeeded()
    // The page shows only a Loading… header until the first state arrives (no flash of other states).
    try check(pumpUntil(5.0) { store320.state != nil && store480.state != nil }, "Backup state loads for the layout check")
    pumpMainRunLoop(0.05)
    try check(host320.fittingSize.height > 20 && host480.fittingSize.height > 20, "MachineBackupsView lays out cleanly")

    let aptSlot = AptSlot(AptRunnerStore(disk: diskURL.path))
    let updatesHost = NSHostingView(
        rootView: MachineUpdatesView(
            disk: diskURL.path,
            running: false,
            paused: false,
            transitioning: false,
            slot: aptSlot,
            onStartMachine: {}
        )
    )
    updatesHost.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
    updatesHost.layoutSubtreeIfNeeded()
    try check(updatesHost.fittingSize.height > 50, "MachineUpdatesView lays out cleanly when stopped")

    aptSlot.session.showingUpdateLog = true
    let reopenedUpdatesHost = NSHostingView(
        rootView: MachineUpdatesView(
            disk: diskURL.path,
            running: false,
            paused: false,
            transitioning: false,
            slot: aptSlot,
            onStartMachine: {}
        )
    )
    reopenedUpdatesHost.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
    reopenedUpdatesHost.layoutSubtreeIfNeeded()
    try check(aptSlot.session.showingUpdateLog, "Software update view state persists across panel hide/show")
    try check(reopenedUpdatesHost.fittingSize.height > 50, "MachineUpdatesView lays out cleanly on Software update page")
    aptSlot.session.retarget(diskURL.path + ".other")
    try check(!aptSlot.session.showingUpdateLog, "Retargeting AptRunnerStore resets showingUpdateLog")

    let pausedStore = BackupChannelStore()
    let pausedBackupHost = NSHostingView(
        rootView: MachineBackupsView(
            disk: diskURL.path,
            running: false,
            paused: true,
            transitioning: false,
            store: pausedStore,
            onStartMachine: {}
        )
    )
    pausedBackupHost.frame = NSRect(x: 0, y: 0, width: 480, height: 640)
    pausedBackupHost.layoutSubtreeIfNeeded()
    try check(pumpUntil(5.0) { pausedStore.state != nil }, "Paused backup state loads")
    pumpMainRunLoop(0.05)
    try check(pausedBackupHost.fittingSize.height > 20, "MachineBackupsView lays out cleanly when paused")
}

/// Pumps the main run loop until `predicate` holds or `timeout` elapses.
func pumpUntil(_ timeout: TimeInterval, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return predicate()
}

func testGuestPaneUnpauseRearmsCaptureAndVisibility() throws {
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    win.isReleasedWhenClosed = false
    let pane = GuestPane(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
    win.contentView = pane
    pane.layoutSubtreeIfNeeded()

    let session = GuestSession(paused: true)
    let preview = NSImage(size: NSSize(width: 64, height: 40))
    pane.bind(to: session, preview: preview, capture: false, keyboard: false)
    try check(!pane.still.isHidden && pane.still.image != nil, "paused pane displays preview image")
    try check(pane.screen.isHidden, "paused pane hides live screen")
    try check(!pane.screen.capture && !pane.screen.keyboard, "paused pane disarms capture")
    try check(pane.hitTest(NSPoint(x: 320, y: 200)) == nil, "paused pane ignores mouse hit testing")

    // Unpause transition: clearing preview and enabling capture must unhide the screen,
    // enable mouse-moved delivery, and make InstallScreen first responder.
    pane.bind(to: session, preview: nil, capture: true, keyboard: true)
    try check(pane.still.isHidden && pane.still.image == nil, "unpaused pane clears preview image")
    try check(pane.screen.capture && pane.screen.keyboard, "unpaused pane arms capture")
    try check(win.acceptsMouseMovedEvents, "unpaused pane enables window mouseMoved events")
    try check(win.firstResponder === pane.screen, "unpaused pane makes screen first responder")

    // Restored-from-file fallback cursor mode keeps capture armed while forcing the host arrow cursor.
    pane.screen.fallbackHostCursor = true
    pane.screen.resetCursorRects()
    try check(pane.screen.capture && pane.screen.fallbackHostCursor, "fallbackHostCursor keeps capture armed after restore")
}

func testCloseLastTabReopensAsNewTabAndGuestPaneHandoff() throws {
    // 1. Closing the last tab of the last browser window marks reopenAsNewTab and clears selection
    //    so reopening starts on a fresh New Tab rather than restoring the closed VM tab.
    let library = LibraryModel()
    let m1 = Machine(name: "Alpha", disk: "/tmp/vmm-test-close-reopen/alpha.img", key: "key-alpha")
    library.machines = [m1]
    library.selected = m1.disk
    let winID = UUID()
    library.registerBrowserWindow(winID, machineKeys: [m1.key])
    library.markClosedLastTab(windowID: winID)
    try check(library.reopenAsNewTab, "markClosedLastTab sets reopenAsNewTab when last browser window closes")
    try checkEqual(library.selected, nil, "markClosedLastTab clears library.selected")

    let reopenedTabs = BrowserWindowTabs(isPrimary: true, initialMachineKey: nil)
    reopenedTabs.sync(with: library, updateLibrarySelection: true)
    try checkEqual(reopenedTabs.tabs.count, 1, "reopened window starts with a single tab")
    try checkEqual(reopenedTabs.activeMachineKey, nil, "reopened window starts on New Tab with no VM tab")

    // 2. Exclusive GuestPane ownership across two windows (e.g. Open in New Window / New Tab)
    //    and immediate release on NSWindow.willCloseNotification.
    let win1 = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    win1.isReleasedWhenClosed = false
    let pane1 = GuestPane(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
    win1.contentView = pane1
    pane1.layoutSubtreeIfNeeded()

    let win2 = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    win2.isReleasedWhenClosed = false
    let pane2 = GuestPane(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
    win2.contentView = pane2
    pane2.layoutSubtreeIfNeeded()

    let session = GuestSession(paused: false)
    pane1.bind(to: session, preview: nil, capture: true, keyboard: true)
    try check(session.activePane === pane1, "pane1 owns session initially")
    try check(pane1.screen.capture && pane1.screen.keyboard, "pane1 arms capture")

    // Opening the same VM in window 2 yields pane1 so only one VZVirtualMachineView is ever active.
    pane2.bind(to: session, preview: nil, capture: true, keyboard: true)
    try check(session.activePane === pane2, "pane2 claims exclusive session ownership")
    try check(!pane1.screen.capture && !pane1.screen.keyboard, "pane1 disarms capture when yielded")
    try check(pane2.screen.capture && pane2.screen.keyboard, "pane2 arms capture")
    try check(win2.acceptsMouseMovedEvents, "pane2 enables mouseMoved events on window 2")
    try check(win2.firstResponder === pane2.screen, "pane2 makes screen first responder on window 2")

    // Closing window 2 immediately releases ownership and disarms capture.
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: win2)
    try check(session.activePane == nil, "willCloseNotification releases session.activePane")
    try check(!pane2.screen.capture && !pane2.screen.keyboard, "willCloseNotification disarms capture")
}

func testCreateMachinePageAndSearchPrefill() throws {
    // 1. Search prefill formats e.g. "anki" -> "My Debian anki", without double-prefixing.
    try checkEqual(LibraryModel.prefilledName(from: "anki"), "My Debian anki")
    try checkEqual(LibraryModel.prefilledName(from: "  devbox  "), "My Debian devbox")
    try checkEqual(LibraryModel.prefilledName(from: "My Debian anki"), "My Debian anki")
    try checkEqual(LibraryModel.prefilledName(from: "my debian custom"), "my debian custom")

    // 2. BrowserWindowTabs createMachine lifecycle.
    let tabs = BrowserWindowTabs(isPrimary: true)
    try checkEqual(tabs.tabs.count, 1)
    try checkEqual(tabs.activeTab?.kind, .newTab)

    tabs.openCreateMachine()
    try checkEqual(tabs.tabs.count, 1, "openCreateMachine replaces active New Tab")
    try checkEqual(tabs.activeTab?.kind, .createMachine)

    tabs.cancelCreateMachine()
    try checkEqual(tabs.activeTab?.kind, .newTab, "cancelCreateMachine returns tab to New Tab")

    tabs.openCreateMachine()
    tabs.openMachine(key: "vm-anki-key")
    try checkEqual(tabs.tabs.count, 1, "openMachine replaces active createMachine tab")
    try checkEqual(tabs.activeTab?.kind, .machine(key: "vm-anki-key"))

    // 3. End-to-end creation with prefilled search name + custom CPU/RAM/Storage (no autoStart in unit test).
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDisk = support.appendingPathComponent("snapshots/debian/disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: support.appendingPathComponent("snapshots/debian/nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil, "snapshot succeeds")

    let library = LibraryModel()
    library.refresh()
    try check(library.snapshotReady, "fake golden is ready")

    library.cloneNew(prefillName: "anki")
    try check(library.naming, "cloneNew enters naming state")
    try checkEqual(library.draftName, "My Debian anki")
    try checkEqual(library.draftDiskGB, LibraryModel.defaultMinDiskGB, "storage starts at smallest golden size (8 GB)")
    try check(library.draftAutoStart, "auto-start defaults to true")

    let bounds = GuestHardware.bounds
    let targetCPU = min(max(3, bounds.minCPU), bounds.maxCPU)
    let targetMem = min(max(4, bounds.minMemoryGB), bounds.maxMemoryGB)
    library.draftCPU = targetCPU
    library.draftMemoryGB = targetMem
    library.draftDiskGB = 12
    library.draftAutoStart = false
    library.createNamed()
    for _ in 0..<60 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    try check(!library.naming, "naming clears after creation succeeds")
    try checkEqual(library.error, nil)
    try checkEqual(library.machines.map(\.name), ["My Debian anki"])
    guard let createdDisk = library.selected else {
        throw CheckError(description: "newly created VM becomes selected")
    }
    let hw = GuestHardware.load(beside: URL(fileURLWithPath: createdDisk))
    try checkEqual(hw.cpu, targetCPU, "created VM persists configured CPU")
    try checkEqual(hw.memoryGB, targetMem, "created VM persists configured Memory")
    guard let diskSize = Worker.diskSize(disk: URL(fileURLWithPath: createdDisk)) else {
        throw CheckError(description: "disk size readable")
    }
    try checkEqual(diskSize.current, 12, "created VM persists configured Storage size")
}

func testSidebarPinPersistenceAndLifecycle() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    // Create a minimal snapshot and clone two VMs.
    let snapDisk = support.appendingPathComponent("snapshots/debian/disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: support.appendingPathComponent("snapshots/debian/nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil, "snapshot succeeds for pin test")

    guard case .success(let alphaDisk) = Worker.cloneMachine(dir: support, name: "Alpha"),
          case .success(let betaDisk) = Worker.cloneMachine(dir: support, name: "Beta") else {
        throw CheckError(description: "failed to clone test VMs")
    }

    let library = LibraryModel()
    library.refresh()
    guard let alpha = library.machines.first(where: { $0.disk == alphaDisk }),
          let beta = library.machines.first(where: { $0.disk == betaDisk }) else {
        throw CheckError(description: "cloned VMs missing from library")
    }

    try check(!library.isPinned(alpha.key), "VMs start unpinned")
    try check(!library.isPinned(beta.key), "VMs start unpinned")

    // Pin Alpha and verify persistence across a fresh LibraryModel instance.
    library.togglePin(alpha.key)
    try check(library.isPinned(alpha.key), "togglePin pins Alpha")
    try check(!library.isPinned(beta.key), "Beta remains unpinned")

    let reloaded = LibraryModel()
    reloaded.refresh()
    try check(reloaded.isPinned(alpha.key), "pinned state persists across LibraryModel reload")
    try check(!reloaded.isPinned(beta.key), "unpinned state persists across reload")

    // Renaming Alpha preserves its stable key and pinned state.
    guard case .success(let renamedDisk) = reloaded.renameHeadless(alpha.disk, to: "Alpha Renamed") else {
        throw CheckError(description: "renameHeadless failed")
    }
    guard let renamedAlpha = reloaded.machines.first(where: { $0.disk == renamedDisk }) else {
        throw CheckError(description: "renamed Alpha missing")
    }
    try checkEqual(renamedAlpha.key, alpha.key, "rename preserves stable key")
    try check(reloaded.isPinned(renamedAlpha.key), "pin survives VM rename")

    // Deleting the pinned VM prunes its key from pinnedMachineKeys and disk.
    let delErr = reloaded.removeHeadless(renamedAlpha.disk)
    try checkEqual(delErr, nil, "removeHeadless succeeds")
    try check(!reloaded.isPinned(alpha.key), "deleting a pinned VM prunes its pin")

    let afterDelete = LibraryModel()
    afterDelete.refresh()
    try check(afterDelete.pinnedMachineKeys.isEmpty, "pruned pin stays empty after reload")
}

func testDeleteProtectionLifecycle() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: support) }

    let snapDisk = support.appendingPathComponent("snapshots/debian/disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: support.appendingPathComponent("snapshots/debian/nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil, "snapshot succeeds for delete protection test")

    let library = LibraryModel()
    library.refresh()

    // 1. GUI New Virtual Machine defaults draftDeleteProtected to true and writes delete-protected marker.
    library.askName()
    try check(library.draftDeleteProtected, "draftDeleteProtected defaults to true")
    library.draftName = "Protected VM"
    library.draftAutoStart = false
    library.createNamed()
    for _ in 0..<60 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    guard let protectedVM = library.machines.first(where: { $0.name == "Protected VM" }) else {
        throw CheckError(description: "Protected VM missing after creation")
    }
    try check(protectedVM.deleteProtected, "created VM reports deleteProtected == true")
    try check(Worker.isDeleteProtected(disk: URL(fileURLWithPath: protectedVM.disk)), "Rust worker reports delete-protected")

    // 2. askDelete refuses to enter deleting state while delete-protected and sets protected-alert disk.
    library.askDelete(protectedVM.disk)
    try check(!library.deleting, "askDelete is blocked while deleteProtected is true")
    try check(library.deleteProtectedAlertDisk == protectedVM.disk, "askDelete sets deleteProtectedAlertDisk when protected")
    library.dismissDeleteProtectedAlert()
    try check(library.deleteProtectedAlertDisk == nil, "dismissDeleteProtectedAlert clears alert state")

    // 3. Rename preserves delete-protected status.
    guard case .success(let renamedDisk) = library.renameHeadless(protectedVM.disk, to: "Protected Renamed") else {
        throw CheckError(description: "renameHeadless failed on protected VM")
    }
    try check(library.isDeleteProtected(renamedDisk), "delete protection survives VM rename")

    // 4. Toggling Delete Protection off persists across LibraryModel reload and unlocks deletion.
    library.toggleDeleteProtected(renamedDisk)
    try check(!library.isDeleteProtected(renamedDisk), "toggleDeleteProtected disables delete protection")
    let reloaded = LibraryModel()
    reloaded.refresh()
    try check(!reloaded.isDeleteProtected(renamedDisk), "unprotected state persists across reload")

    // Re-enable and disable once more to verify round-trip toggle.
    library.toggleDeleteProtected(renamedDisk)
    try check(library.isDeleteProtected(renamedDisk), "toggleDeleteProtected re-enables delete protection")
    library.toggleDeleteProtected(renamedDisk)
    try check(!library.isDeleteProtected(renamedDisk), "toggleDeleteProtected unlocks VM again")

    library.askDelete(renamedDisk)
    try check(library.deleting, "askDelete succeeds once delete protection is disabled")
    library.confirmDelete()
    for _ in 0..<60 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    try check(library.machines.isEmpty, "unlocked VM deletes cleanly")

    // 5. Creating a VM with draftDeleteProtected = false leaves it unprotected.
    library.askName()
    try check(library.draftDeleteProtected, "askName resets draftDeleteProtected back to true")
    library.draftName = "Disposable VM"
    library.draftAutoStart = false
    library.draftDeleteProtected = false
    library.createNamed()
    for _ in 0..<60 where library.cloning {
        pumpMainRunLoop(0.02)
    }
    guard let disposable = library.machines.first(where: { $0.name == "Disposable VM" }) else {
        throw CheckError(description: "Disposable VM missing")
    }
    try check(!disposable.deleteProtected, "VM created with draftDeleteProtected=false starts unprotected")
}

@MainActor
func testMemoryBalloonLifecycle() throws {
    let support = SupportDir.url
    try? FileManager.default.removeItem(at: support)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    defer {
        HostMemoryPressureMonitor.shared.simulatePressureForTesting(nil)
        try? FileManager.default.removeItem(at: support)
    }

    // 1. Target calculation contract: 1 MiB alignment, guest OOM floor, and Off / Normal full-RAM restore.
    let mib: UInt64 = 1024 * 1024
    let gib: UInt64 = 1024 * mib
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 8 * gib, minimumAllowedBytes: 512 * mib, enabled: true, pressure: .normal),
        8 * gib,
        "normal host pressure keeps 100% guest RAM"
    )
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 8 * gib, minimumAllowedBytes: 512 * mib, enabled: true, pressure: .warning),
        5734 * mib,
        "warning host pressure reclaims ~30% cache on 8 GiB VM (1 MiB aligned)"
    )
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 8 * gib, minimumAllowedBytes: 512 * mib, enabled: true, pressure: .critical),
        4 * gib,
        "critical host pressure reclaims 50% cache on 8 GiB VM"
    )
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 8 * gib, minimumAllowedBytes: 512 * mib, enabled: false, pressure: .critical),
        8 * gib,
        "disabling Memory Balloon pins 100% guest RAM even under critical host pressure"
    )
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 1 * gib, minimumAllowedBytes: 512 * mib, enabled: true, pressure: .critical),
        640 * mib,
        "1 GiB VM respects 640 MiB OOM-safe floor under critical host pressure"
    )
    try checkEqual(
        GuestMemoryBalloon.targetMemorySize(configuredBytes: 2 * gib, minimumAllowedBytes: 512 * mib, enabled: true, pressure: .critical),
        1 * gib,
        "2 GiB VM respects 1 GiB OOM-safe floor under critical host pressure"
    )

    // 1b. Hysteresis classifier + live XNU available-memory probe + ProcessInfo .userInitiated assertion lifecycle.
    var liveAvailPct: Int32 = -1
    var liveRawPressure: Int32 = 0
    try check(vmm_host_memory_status(&liveAvailPct, &liveRawPressure), "vmm_host_memory_status succeeds on macOS")
    try check((0...100).contains(liveAvailPct), "vmm_host_memory_status returns 0...100 available percent")
    try check(liveRawPressure >= 1, "vmm_host_memory_status returns valid pressure tier")

    // Long-uptime Mac with 65% reclaimable file-backed cache must stay .normal (zero false positives).
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .normal, availablePercent: 65, kernelPressure: .normal),
        .normal,
        "65% reclaimable memory stays .normal without false positives"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .normal, availablePercent: 20, kernelPressure: .normal),
        .warning,
        "<= 20% available memory enters .warning"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .warning, availablePercent: 23, kernelPressure: .normal),
        .warning,
        "23% stays in .warning hysteresis deadband until >= 25%"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .warning, availablePercent: 25, kernelPressure: .normal),
        .normal,
        ">= 25% exits .warning back to .normal"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .warning, availablePercent: 10, kernelPressure: .normal),
        .critical,
        "<= 10% available memory enters .critical"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .critical, availablePercent: 13, kernelPressure: .normal),
        .critical,
        "13% stays in .critical hysteresis deadband until >= 15%"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .critical, availablePercent: 16, kernelPressure: .normal),
        .warning,
        "16% steps down from .critical to .warning"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .critical, availablePercent: 26, kernelPressure: .normal),
        .normal,
        "26% steps down from .critical to .normal"
    )
    try checkEqual(
        GuestMemoryBalloon.classifyHostPressure(current: .normal, availablePercent: 65, kernelPressure: .critical),
        .critical,
        "kernel DispatchSource .critical always takes precedence"
    )

    let activitySession = GuestSession()
    try check(!activitySession.hasRunningActivity, "idle GuestSession holds no ProcessInfo activity assertion")
    try check(!HostMemoryPressureMonitor.shared.isPollingActive, "pressure poll timer sleeps when zero VMs run")
    activitySession.beginRunningActivity()
    activitySession.beginRunningActivity() // idempotent
    try check(activitySession.hasRunningActivity, "running GuestSession holds .userInitiated activity assertion")
    try check(HostMemoryPressureMonitor.shared.isPollingActive, "pressure poll timer runs while 1+ VMs are active")
    activitySession.endRunningActivity()
    try check(!activitySession.hasRunningActivity, "stopping/pausing GuestSession releases activity assertion")
    try check(!HostMemoryPressureMonitor.shared.isPollingActive, "pressure poll timer stops once last active VM stops")

    let installerWizard = Wizard()
    try check(!installerWizard.hasRunningActivity, "idle installer Wizard holds no ProcessInfo activity assertion")
    installerWizard.beginRunningActivity()
    installerWizard.beginRunningActivity() // idempotent
    try check(installerWizard.hasRunningActivity, "active installer Wizard holds .userInitiated activity assertion")
    try check(HostMemoryPressureMonitor.shared.isPollingActive, "pressure poll timer runs while installer VM is active")
    installerWizard.endRunningActivity()
    try check(!installerWizard.hasRunningActivity, "stopped installer Wizard releases activity assertion")
    try check(!HostMemoryPressureMonitor.shared.isPollingActive, "pressure poll timer stops once installer finishes")

    // 2. Worker persistence (default On, opt-out marker, status reporting, and checkpoint sidecar preservation).
    let snapDisk = support.appendingPathComponent("snapshots/debian/disk.img")
    try writePartitionedDisk(at: snapDisk, gib: 8)
    try Data("efi".utf8).write(to: support.appendingPathComponent("snapshots/debian/nvram.bin"))
    let sshDir = support.appendingPathComponent("ssh", isDirectory: true)
    try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("debian ok\n".utf8).write(to: sshDir.appendingPathComponent("ssh-ok"))
    try checkEqual(Worker.snapshot(dir: support), nil, "snapshot succeeds for memory balloon test")

    guard case .success(let clonedPath) = Worker.cloneMachine(dir: support, name: "BalloonVM") else {
        throw CheckError(description: "cloneMachine failed for BalloonVM")
    }
    let diskURL = URL(fileURLWithPath: clonedPath)
    let vmDir = diskURL.deletingLastPathComponent()

    try check(Worker.isMemoryBalloonEnabled(disk: diskURL), "cloned VM defaults to Memory Balloon enabled")
    try check(Worker.status(disk: diskURL).memoryBalloon, "Worker.status reports memoryBalloon == true by default")

    // Legacy paused VM saved before `balloon` boot marker omits PCI balloon device so `.vzvmsave` topology matches.
    try check(!GuestPause.isPaused(beside: diskURL), "unpaused VM reports GuestPause.isPaused == false locally")
    try Data("saved".utf8).write(to: GuestPause.state(beside: diskURL))
    try check(!GuestPause.isPaused(beside: diskURL), "state file without marker is not paused")
    try checkEqual(Worker.markPaused(disk: diskURL), nil, "mark legacy VM paused")
    try check(GuestPause.isPaused(beside: diskURL), "paused VM reports GuestPause.isPaused == true locally")
    try checkEqual(GuestPause.previewPath(beside: diskURL), nil, "paused VM without paused.png has nil previewPath")
    try Data("png".utf8).write(to: GuestPause.preview(beside: diskURL))
    try checkEqual(GuestPause.previewPath(beside: diskURL), GuestPause.preview(beside: diskURL).path, "paused VM with paused.png resolves previewPath locally")
    let legacyPausedConfig = try Guest.configuration(disk: diskURL, extra: [], pointer: true, keyboard: true)
    try check(GuestPause.hasMachineID(beside: diskURL), "GuestPause.hasMachineID detects machine-id locally")
    try check(legacyPausedConfig.memoryBalloonDevices.isEmpty, "legacy paused VM without balloon marker preserves pre-balloon PCI topology")
    try checkEqual(Worker.clearPaused(disk: diskURL), nil, "clear legacy pause")
    try check(!GuestPause.isPaused(beside: diskURL), "cleared pause reports GuestPause.isPaused == false locally")

    // Cold boot preparation writes `balloon` marker and attaches VZVirtioTraditionalMemoryBalloonDeviceConfiguration.
    let preparedConfig = try Guest.configuration(disk: diskURL, extra: [], pointer: true, keyboard: true)
    try check(Guest.hasMemoryBalloonDevice(beside: diskURL), "cold boot prepare writes balloon sidecar marker")
    try checkEqual(preparedConfig.memoryBalloonDevices.count, 1, "cold boot attaches one VirtIO traditional memory balloon device")
    try check(
        preparedConfig.memoryBalloonDevices.first is VZVirtioTraditionalMemoryBalloonDeviceConfiguration,
        "attached balloon device is VZVirtioTraditionalMemoryBalloonDeviceConfiguration"
    )

    // Installer configuration never attaches a balloon device.
    let iso = support.appendingPathComponent("boot.iso")
    let preseed = support.appendingPathComponent("preseed.img")
    try writePartitionedDisk(at: iso, gib: 1)
    try writePartitionedDisk(at: preseed, gib: 1)
    let installerCfg = try Guest.configuration(disk: diskURL, extra: [iso, preseed], pointer: false, keyboard: false)
    try check(installerCfg.memoryBalloonDevices.isEmpty, "installer VM omits balloon device")

    // Toggling Memory Balloon Off/On persists via `memory-balloon-off` and survives checkpoint rollback.
    try checkEqual(Worker.setMemoryBalloonEnabled(disk: diskURL, enabled: false), nil, "disable Memory Balloon")
    try check(!Worker.isMemoryBalloonEnabled(disk: diskURL), "Memory Balloon reports false after disabling")
    try check(FileManager.default.fileExists(atPath: vmDir.appendingPathComponent("memory-balloon-off").path), "memory-balloon-off marker written")

    let (createdCheckpoints, createErr) = Worker.checkpoints(disk: diskURL, op: "create", name: "balloon-off")
    try checkEqual(createErr, nil, "create checkpoint with balloon-off")
    guard let cpOff = createdCheckpoints.first(where: { $0.name == "balloon-off" }) else {
        throw CheckError(description: "balloon-off checkpoint missing from list")
    }
    try checkEqual(Worker.setMemoryBalloonEnabled(disk: diskURL, enabled: true), nil, "re-enable Memory Balloon")
    try check(Worker.isMemoryBalloonEnabled(disk: diskURL), "Memory Balloon reports true after re-enabling")
    try check(!FileManager.default.fileExists(atPath: vmDir.appendingPathComponent("memory-balloon-off").path), "memory-balloon-off marker removed")

    let (_, restoreErr) = Worker.checkpoints(disk: diskURL, op: "restore", id: cpOff.id)
    try checkEqual(restoreErr, nil, "restore checkpoint with balloon-off")
    try check(!Worker.isMemoryBalloonEnabled(disk: diskURL), "checkpoint restore preserves Memory Balloon Off setting")
    try check(Guest.hasMemoryBalloonDevice(beside: diskURL), "checkpoint restore preserves balloon PCI marker")
    try checkEqual(Worker.setMemoryBalloonEnabled(disk: diskURL, enabled: true), nil, "reset Memory Balloon back to On")

    // 3. Live Virtualization check: host memory pressure inflates/deflates live VZ balloon, and toggling Off deflates immediately.
    if ProcessInfo.processInfo.environment["VMM_VZ_TESTS"] == "1" {
        let session = GuestSession(disk: clonedPath, paused: false, previewPath: nil)
        defer { session.halt() }
        session.bootDisk(clonedPath, pointer: false)
        let startLimit = Date().addingTimeInterval(5.0)
        while (session.starting || session.stopped) && session.error == nil && Date() < startLimit {
            pumpMainRunLoop(0.05)
        }
        if !session.stopped, let vm = session.machine,
           let balloon = vm.memoryBalloonDevices.compactMap({ $0 as? VZVirtioTraditionalMemoryBalloonDevice }).first {
            let fullBytes = UInt64(GuestHardware.defaultMemoryGB) * gib
            try checkEqual(balloon.targetVirtualMachineMemorySize, fullBytes, "live balloon starts at 100% RAM under normal pressure")

            HostMemoryPressureMonitor.shared.simulatePressureForTesting(.critical)
            try checkEqual(balloon.targetVirtualMachineMemorySize, fullBytes / 2, "critical host pressure inflates live balloon to 50%")

            // Live toggle Off while VM is already running immediately restores 100% guest RAM without rebooting.
            try checkEqual(Worker.setMemoryBalloonEnabled(disk: diskURL, enabled: false), nil)
            NotificationCenter.default.post(name: .vmmMemoryBalloonChanged, object: clonedPath, userInfo: ["enabled": false])
            try checkEqual(balloon.targetVirtualMachineMemorySize, fullBytes, "toggling Memory Balloon Off live deflates balloon to 100% RAM")

            // Live toggle On re-applies current host memory-pressure target immediately.
            try checkEqual(Worker.setMemoryBalloonEnabled(disk: diskURL, enabled: true), nil)
            NotificationCenter.default.post(name: .vmmMemoryBalloonChanged, object: clonedPath, userInfo: ["enabled": true])
            try checkEqual(balloon.targetVirtualMachineMemorySize, fullBytes / 2, "toggling Memory Balloon On live re-applies critical pressure target")

            HostMemoryPressureMonitor.shared.simulatePressureForTesting(.normal)
            try checkEqual(balloon.targetVirtualMachineMemorySize, fullBytes, "returning to normal host pressure restores 100% RAM")
        }
    }
}

@main
@MainActor
enum AppIntegrationTests {
    static func main() {
        if ProcessInfo.processInfo.environment["VMM_CHECK_VZ"] == "1" {
            let cfg = VZVirtualMachineConfiguration()
            cfg.cpuCount = 1
            cfg.memorySize = 1024 * 1024 * 1024
            cfg.platform = VZGenericPlatformConfiguration()
            let loader = VZEFIBootLoader()
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vmm-vz-probe-\(getpid()).nvram")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard let store = try? VZEFIVariableStore(creatingVariableStoreAt: tmp, options: []) else {
                Foundation.exit(1)
            }
            loader.variableStore = store
            cfg.bootLoader = loader
            guard (try? cfg.validate()) != nil else {
                Foundation.exit(1)
            }
            let vm = VZVirtualMachine(configuration: cfg)
            var started = false
            vm.start { result in
                if case .success = result { started = true }
            }
            pumpMainRunLoop(0.1)
            if !started {
                Foundation.exit(1)
            }
            vm.stop { _ in }
            return
        }
        // Never allow tests to touch the user's real Application Support directory.
        let realSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/virtual-machine-manager", isDirectory: true)
            .standardizedFileURL.path
        let existingVMMDir = ProcessInfo.processInfo.environment["VMM_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedExisting = existingVMMDir.isEmpty ? "" : URL(fileURLWithPath: existingVMMDir).standardizedFileURL.path
        var ownedTempDir: URL?
        if resolvedExisting.isEmpty || resolvedExisting == realSupport || resolvedExisting.hasPrefix(realSupport + "/") {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("vmm-app-tests-\(getpid())-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            } catch {
                FileHandle.standardError.write(Data("Failed to create isolated test VMM_DIR: \(error)\n".utf8))
                Foundation.exit(1)
            }
            setenv("VMM_DIR", tmp.path, 1)
            ownedTempDir = tmp
        }
        defer {
            if let ownedTempDir {
                try? FileManager.default.removeItem(at: ownedTempDir)
            }
        }
        do {
            try testWizardStateAndProgress()
            try testWorkerLibraryAndSession()
            try testCreateMachinePageAndSearchPrefill()
            try testInstallerPreviewDoesNotStealTopWindow()
            try testPreviewWindowAndClickLifecycle()
            try testSavedStateIsolationAcrossVMViews()
            try testCollapsedSidebarPauseSnapshotNoDoubleRender()
            try testWindowDefaultFramesAndWelcomeCentering()
            try testTerminalBufferAndPersistentShellSessions()
            try testStorageScaleLayout()
            try testInstallerSSHVerificationAndVMTurnOnSSHCheck()
            try testQuitPausesAllRunningMachines()
            try testAppIconAssetAndPlist()
            try testSidePanelStateAndSharedShellSlot()
            try testRunningSidePanelDoesNotPaintOverMainAreaOrHeader()
            try testRightMenuEndToEnd()
            try testRightMenuTabSystemEndToEnd()
            try testGuestAudioDeviceConfiguration()
            try testRestoreErrorFallbackAndPauseCleanupRace()
            try testControlServerAndVirtioFSShares()
            try testChannelBackupsUIAndFFI()
            try testGuestPaneUnpauseRearmsCaptureAndVisibility()
            try testCloseLastTabReopensAsNewTabAndGuestPaneHandoff()
            try testSidebarPinPersistenceAndLifecycle()
            try testDeleteProtectionLifecycle()
            try testMemoryBalloonLifecycle()
            print("SWIFT_APP_TESTS_OK")
        } catch {
            FileHandle.standardError.write(Data("Swift test failed: \(error)\n".utf8))
            Foundation.exit(1)
        }
    }
}
