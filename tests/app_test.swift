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
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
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
    library.noteBlankMachine(true)
    library.offerFirstName()
    try check(!library.naming, "opening main or blank window never forces a VM prompt")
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
    quickStart.title = "Quick start"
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
        ["Top Window", "Installer", "Quick start"],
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
        ["Top Window", "Quick start", "Installer"],
        "Quick start can freely rise above Installer preview"
    )

    // Subsequent background sync passes (e.g. partition -> ssh VM swap) must never reorder Installer to the front.
    _ = coordinator.ensureWindow(host: hostView)
    try check(quickStart.isVisible, "Quick start stays open across Installer sync passes")
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Quick start", "Installer"],
        "Re-syncing Installer preview preserves existing window z-order"
    )

    let tokenBefore = wizard.installerRaiseToken
    wizard.openInstallerWindow()
    try checkEqual(wizard.installerRaiseToken, tokenBefore + 1)
    coordinator.raiseAboveQuickStart(host: hostView)
    try checkEqual(
        relativeWindowOrder([topWin, quickStart, installer]),
        ["Top Window", "Installer", "Quick start"],
        "Clicking thumbnail again raises Installer above Quick start without stealing Top Window"
    )

    installer.close()
    pumpMainRunLoop(0.05)
    try check(!wizard.showInstallerWindow, "Closing Installer preview resets showInstallerWindow")
    try check(wizard.thumbnailMirror.image == nil, "Closing Installer preview clears mirror image")
    try check(quickStart.isVisible, "Quick start stays open after closing Installer")
    try checkEqual(
        relativeWindowOrder([topWin, quickStart]),
        ["Top Window", "Quick start"],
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
    win.title = "Quick start"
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
        ["Top Window", "Installer", "Quick start"],
        "live Installer preview opens above Quick start without stealing Top Window"
    )

    win.order(.above, relativeTo: previewWin.windowNumber)
    wizard.headline = "Still installing Debian."
    pumpMainRunLoop(0.06)
    try check(win.isVisible, "Quick start stays open during Wizard updates")
    try checkEqual(
        relativeWindowOrder([topWin, win, previewWin]),
        ["Top Window", "Quick start", "Installer"],
        "live Installer preview does not steal top window on Wizard updates"
    )

    wizard.openInstallerWindow()
    pumpMainRunLoop(0.08)
    try checkEqual(
        relativeWindowOrder([topWin, win, previewWin]),
        ["Top Window", "Installer", "Quick start"],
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
                                                let tables = findViews(of: NSTableView.self, in: win.contentView?.superview ?? win.contentView!)
                                                try check(!tables.isEmpty, "sidebar NSTableView exists")
                                                let tv = tables[0]
                                                let tvWinFrame = tv.convert(tv.bounds, to: nil)
                                                try check(tvWinFrame.width >= 180 && tvWinFrame.maxX > 180, "left sidebar menu stays expanded and visible: \(tvWinFrame)")
                                                tv.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                                    do {
                                                        try checkEqual(library.selected, diskGamma, "clicking Gamma selects Gamma's disk")
                                                        try check(!activePanes()[0].still.isHidden && activePanes()[0].still.image != nil)
                                                        library.appear()
                                                        try checkEqual(library.selected, diskGamma, "appear() never jumps away from renamed VM")

                                                        tv.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                                            do {
                                                                try checkEqual(library.selected, diskNewAlpha, "clicking new Alpha selects new Alpha's disk")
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
            } catch { caught = error; finish() }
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
        Guest.scanoutSize,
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
    try checkEqual(welcomeWin.title, "Welcome")
    try check(!welcomeWin.styleMask.contains(.resizable), "Welcome splash is non-resizable")
    try check(abs(welcomeWin.frame.origin.x - expectedWelcomeX) <= 1, "Welcome centered horizontally: \(welcomeWin.frame) vs \(visWelcome)")
    try check(abs(welcomeWin.frame.origin.y - expectedWelcomeY) <= 1, "Welcome centered vertically: \(welcomeWin.frame) vs \(visWelcome)")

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
    pumpMainRunLoop(0.08)

    let visMain = WindowMetrics.visibleFrame(for: welcomeWin)
    try checkEqual(welcomeWin.title, "Virtual Machine Manager")
    try check(welcomeWin.styleMask.contains(.resizable), "Library main window is resizable")
    try checkEqual(welcomeWin.frame, visMain, "Main window expands to full visibleFrame: \(welcomeWin.frame) vs \(visMain)")

    // 4. Opening Main window directly in library mode (even from 1100x720) also defaults to full visibleFrame.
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
    try checkEqual(directMain.frame, WindowMetrics.visibleFrame(for: directMain), "Direct library launch defaults to full visibleFrame")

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
    let alphaShell = library.detailShellSlot.session
    alphaShell.terminal.feed("debian@alpha:~$ uname -r\r\n6.12-arm64")

    library.selected = betaDisk
    try check(library.detailShellSlot.session !== alphaShell, "selecting Beta switches detailShellSlot to Beta's shell")
    try checkEqual(library.detailShellSlot.session.terminal.plainText(), "", "Beta shell starts clean")

    library.selected = alphaDisk
    try check(library.detailShellSlot.session === alphaShell, "returning to Alpha preserves live ShellSession")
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

    var shellExpanded = false
    let host = NSHostingView(
        rootView: MachineShellView(
            disk: renamedDisk,
            running: true,
            paused: false,
            ip: alphaGuest.ip,
            sshReady: false,
            expanded: Binding(get: { shellExpanded }, set: { shellExpanded = $0 }),
            slot: ShellSlot(library.shellSession(for: renamedDisk))
        )
    )
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 60)
    host.layoutSubtreeIfNeeded()
    try checkEqual(alphaGuest.ip, "192.168.64.210", "IP remains available while rendered without SSH")

    // Rust-backed external SSH command & launcher script generation
    let extCmd = GuestSSH.commandString(beside: URL(fileURLWithPath: renamedDisk), ip: "198.51.100.210")
    try check(extCmd.contains("-F /dev/null") && extCmd.contains("IdentityAgent=none"), "GuestSSH delegates isolated command generation to Rust")
    let launcherURL = Worker.sshLauncher(disk: URL(fileURLWithPath: renamedDisk), ip: "198.51.100.210")
    try check(launcherURL != nil && FileManager.default.isExecutableFile(atPath: launcherURL!.path), "Worker.sshLauncher writes executable .command script")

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
          case .success(let diskB) = Worker.cloneMachine(dir: support, name: "QuitBeta") else {
        throw CheckError(description: "failed to clone QuitAlpha and QuitBeta")
    }

    let library = LibraryModel()
    library.refresh()
    let sessionA = library.session(for: diskA)
    let sessionB = library.session(for: diskB)

    let delegate = AppDelegate()
    delegate.library = library

    // No running machines -> quit immediately.
    try check(!library.hasRunningMachinesToPause, "stopped machines do not defer quit")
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

@main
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
        do {
            try testWizardStateAndProgress()
            try testWorkerLibraryAndSession()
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
            print("SWIFT_APP_TESTS_OK")
        } catch {
            FileHandle.standardError.write(Data("Swift test failed: \(error)\n".utf8))
            Foundation.exit(1)
        }
    }
}
