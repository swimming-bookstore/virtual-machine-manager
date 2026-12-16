import SwiftUI
import AppKit

extension Notification.Name {
    static let libraryDidChange = Notification.Name("LibraryDidChange")
    /// Menu bar: toggle the active browser window's inspector (⌥⌘I).
    static let vmmToggleInspector = Notification.Name("VMMToggleInspector")
    /// Menu bar: select an inspector tool (`MachineSideTool.rawValue`) and show the inspector (⌘1–⌘4).
    static let vmmSelectInspectorTool = Notification.Name("VMMSelectInspectorTool")
    /// Menu bar: ask the visible guest pane for `object` (disk path) to confirm Stop.
    static let vmmRequestStop = Notification.Name("VMMRequestStop")
    /// Menu bar: open a New Tab in the key browser window (⌘T).
    static let vmmNewTab = Notification.Name("VMMNewTab")
    /// Menu bar: close the active tab in the key browser window (⌘W).
    static let vmmCloseTab = Notification.Name("VMMCloseTab")
    /// Menu bar: select next / previous / indexed tab (⌃⇥, ⇧⌘], ⌃⇧⇥, ⇧⌘[, ⌘1–⌘9).
    static let vmmSelectNextTab = Notification.Name("VMMSelectNextTab")
    static let vmmSelectPreviousTab = Notification.Name("VMMSelectPreviousTab")
    static let vmmSelectTabIndex = Notification.Name("VMMSelectTabIndex")
    /// Broadcast when global or per-VM plugin enablement or installation changes.
    static let vmmPluginsChanged = Notification.Name("VMMPluginsChanged")
}

struct Machine: Identifiable, Hashable {
    let name: String
    let disk: String
    /// Kept across a rename so the open guest is not created again.
    var key: String
    var id: String { key }
}

final class LibraryModel: ObservableObject {
    @Published var machines: [Machine] = []
    @Published var selected: String? {
        didSet {
            guard selected != oldValue else { return }
            if let disk = selected {
                reopenAsNewTab = false
                let s = session(for: disk)
                if detailSlot.session !== s { detailSlot.select(s) }
                let t = sideTabs(for: disk)
                if detailSideTabsSlot.session !== t { detailSideTabsSlot.select(t) }
            } else {
                detailSlot.select(GuestSession())
                detailSideTabsSlot.select(MachineSideTabs())
            }
        }
    }
    let detailSlot = GuestSlot()
    let detailSideTabsSlot = SideTabsSlot()
    private var windowSlots: [String: GuestSlot] = [:]
    private var windowSideTabsSlots: [String: SideTabsSlot] = [:]
    @Published var error: String?
    @Published var cloning = false
    @Published var naming = false
    @Published var renaming = false
    @Published var deleting = false
    /// Mirrors the library window's inspector visibility for the View menu title.
    @Published var inspectorShown = false
    /// A failed delete. Shown as an "OK" error alert; the confirmation alert has already closed.
    @Published var deleteError: String?
    static let defaultMinDiskGB = 8
    static let defaultMaxDiskGB = 510

    @Published var draftName = "My Debian"
    @Published var draftCPU = GuestHardware.defaultCPU
    @Published var draftMemoryGB = GuestHardware.defaultMemoryGB
    @Published var draftDiskGB = LibraryModel.defaultMinDiskGB
    @Published var draftAutoStart = true
    /// Disk being renamed or deleted. The folder under machines/ moves or goes away.
    fileprivate var renamingDisk: String?
    fileprivate var deletingDisk: String?
    @Published var snapshotReady = SupportDir.goldenReady
    /// The wizard asked to open the main window. That window may not exist yet, so the notification can be missed.
    private static var pendingFirstName = false
    static var hasPendingFirstName: Bool { pendingFirstName }
    /// Running clones. The detail view is one machine; this keeps the others alive.
    private var sessions: [String: GuestSession] = [:]
    private var sideTabsByMachine: [String: MachineSideTabs] = [:]
    private var libraryObserver: NSObjectProtocol?
    /// Tracks which machine keys each open browser window currently holds in tabs.
    @Published private(set) var openBrowserWindows: [UUID: Set<String>] = [:]
    /// Set when the user closes the last tab of the last browser window so reopening starts on a fresh New Tab.
    var reopenAsNewTab = false

    var browserWindowCount: Int { openBrowserWindows.count }

    func registerBrowserWindow(_ windowID: UUID, machineKeys: Set<String>) {
        if openBrowserWindows[windowID] != machineKeys {
            openBrowserWindows[windowID] = machineKeys
        }
    }

    func unregisterBrowserWindow(_ windowID: UUID) {
        openBrowserWindows.removeValue(forKey: windowID)
    }

    func markClosedLastTab(windowID: UUID) {
        unregisterBrowserWindow(windowID)
        if openBrowserWindows.isEmpty {
            reopenAsNewTab = true
            selected = nil
        }
    }

    func otherWindowMachineKeys(excluding windowID: UUID) -> Set<String> {
        var result: Set<String> = []
        for (id, keys) in openBrowserWindows where id != windowID {
            result.formUnion(keys)
        }
        return result
    }

    init() {
        libraryObserver = NotificationCenter.default.addObserver(
            forName: .libraryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let disk = note.object as? String else { return }
            self.refresh()
            if disk == "prepare" {
                // Pre-loads snapshotReady = true before opening the main window so Welcome never flashes again.
            } else if disk == "name" {
                self.askFromWizard()
            } else {
                self.selected = disk
            }
        }
    }

    deinit {
        if let libraryObserver {
            NotificationCenter.default.removeObserver(libraryObserver)
        }
    }

    func appear() {
        refresh()
    }

    /// The main window does not force a virtual machine. Opening an empty machine window is not that, and becoming active does not ask again.
    /// The wizard can ask before this window exists. That ask is shown here, once.
    func offerFirstName() {
        appear()
        guard Self.pendingFirstName else { return }
        askFromWizard()
    }

    /// A machine window with no guest. Opening it is not a request to create a virtual machine.
    func noteBlankMachine(_: Bool) {}

    /// The wizard opened the main window. That is the prompt for the first machine. An empty library on its own is not.
    func askFromWizard() {
        Self.pendingFirstName = false
        guard machines.isEmpty else { return }
        askName()
    }

    /// showLibrary posts before the main window exists. Remember the ask until this window opens.
    static func noteWizardAsk() {
        pendingFirstName = true
    }

    /// Formats a search query (e.g. `anki`) as `My Debian anki`, avoiding double prefixes.
    static func prefilledName(from query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Worker.suggestName() }
        if trimmed.lowercased().hasPrefix("my debian") {
            return trimmed
        }
        return "My Debian \(trimmed)"
    }

    /// A machine is not created until the user confirms on the New Virtual Machine page.
    func askName() {
        guard !cloning, !naming, !renaming, !deleting, snapshotReady else { return }
        let clamped = GuestHardware.clamp(
            cpuCount: GuestHardware.defaultCPU,
            memoryGB: GuestHardware.defaultMemoryGB
        )
        naming = true
        draftName = Worker.suggestName()
        draftCPU = clamped.cpu
        draftMemoryGB = clamped.memoryGB
        draftDiskGB = Self.defaultMinDiskGB
        draftAutoStart = true
        error = nil
    }

    /// Opens the New Virtual Machine page, optionally pre-filling the name from a search query.
    func cloneNew(prefillName: String? = nil) {
        guard !cloning, !renaming, !deleting, snapshotReady else { return }
        if !naming {
            askName()
        }
        if let prefill = prefillName?.trimmingCharacters(in: .whitespacesAndNewlines), !prefill.isEmpty {
            draftName = Self.prefilledName(from: prefill)
        }
    }

    func cancelName() {
        naming = false
        renaming = false
        renamingDisk = nil
        error = nil
    }

    func cancelDelete() {
        deleting = false
        deletingDisk = nil
        error = nil
    }

    /// Delete uses a confirm popup. The guest is stopped, then the folder under machines/ is removed.
    func askDelete(_ disk: String) {
        guard !cloning, !naming, !renaming, !deleting else { return }
        guard machines.contains(where: { $0.disk == disk }) else { return }
        deletingDisk = disk
        deleting = true
        error = nil
    }

    /// Rename uses the create popup. The typed name becomes the folder.
    func askRename(_ disk: String) {
        guard !cloning, !naming, !renaming, !deleting else { return }
        guard let machine = machines.first(where: { $0.disk == disk }) else { return }
        renamingDisk = disk
        renaming = true
        draftName = machine.name
        error = nil
    }

    /// Rust trims the name, keeps spaces, and refuses a folder that is already there.
    func createNamed() {
        let typed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty { return }
        if renaming {
            rename(to: typed)
        } else {
            create(name: typed)
        }
    }

    /// The folder is the name. A running guest keeps its session under the new disk path.
    private func rename(to name: String) {
        guard let disk = renamingDisk, !cloning else { return }
        cloning = true
        error = nil
        let dir = SupportDir.url
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Worker.renameMachine(dir: dir, disk: disk, name: name)
            DispatchQueue.main.async {
                self.cloning = false
                switch result {
                case .success(let next):
                    self.renaming = false
                    self.renamingDisk = nil
                    self.refresh()
                    self.selected = next
                case .failure(let message):
                    self.error = message
                }
            }
        }
    }

    /// Stop the guest first. A running disk cannot be removed out from under Virtualization.
    func confirmDelete() {
        guard let disk = deletingDisk ?? selected, !cloning, deleting else { return }
        guard machines.contains(where: { $0.disk == disk }) else {
            deleting = false
            deletingDisk = nil
            return
        }
        cloning = true
        error = nil
        let dir = SupportDir.url
        release(disk) {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Worker.deleteMachine(dir: dir, disk: disk)
                DispatchQueue.main.async {
                    self.cloning = false
                    self.deleting = false
                    self.deletingDisk = nil
                    switch result {
                    case .success: self.refresh()
                    case .failure(let message): self.deleteError = message
                    }
                }
            }
        }
    }

    private func sessionKey(for disk: String) -> String {
        if let key = machines.first(where: { $0.disk == disk })?.key {
            return key
        }
        return Worker.status(disk: URL(fileURLWithPath: disk)).key ?? disk
    }

    /// Drop the session before the folder goes. refresh also stops a guest whose disk is already gone.
    private func release(_ disk: String, completion: (() -> Void)? = nil) {
        let key = sessionKey(for: disk)
        windowSlots.removeValue(forKey: key)
        windowSideTabsSlots.removeValue(forKey: key)
        sideTabsByMachine.removeValue(forKey: key)?.disconnectAll()
        guard let session = sessions.removeValue(forKey: key) else {
            completion?()
            return
        }
        session.releaseScreen()
        session.stop(completion: completion)
    }

    /// The dedicated window sets this. Closing that window clears it. Do not create a session just to clear the flag.
    func setDedicatedWindow(_ disk: String, open: Bool) {
        let key = sessionKey(for: disk)
        sessions[key]?.inDedicatedWindow = open
    }

    private func create(name: String?) {
        if let name, name.isEmpty { return }
        guard !cloning, snapshotReady else { return }
        cloning = true
        error = nil
        let dir = SupportDir.url
        let hardware = GuestHardware.clamp(cpuCount: draftCPU, memoryGB: draftMemoryGB)
        let diskGB = min(max(draftDiskGB, Self.defaultMinDiskGB), Self.defaultMaxDiskGB)
        let autoStart = draftAutoStart
        DispatchQueue.global(qos: .userInitiated).async {
            self.create(name: name, dir: dir, cpu: hardware.cpu, memoryGB: hardware.memoryGB, diskGB: diskGB, autoStart: autoStart)
        }
    }

    private func create(name: String?, dir: URL, cpu: Int, memoryGB: Int, diskGB: Int, autoStart: Bool) {
        let result = Worker.cloneMachine(dir: dir, name: name)
        if case .success(let disk) = result {
            let diskURL = URL(fileURLWithPath: disk)
            if cpu != GuestHardware.defaultCPU || memoryGB != GuestHardware.defaultMemoryGB {
                _ = Worker.hardware(disk: diskURL, cpu: cpu, memoryGB: memoryGB)
            }
            if diskGB > Self.defaultMinDiskGB {
                _ = Worker.resizeDisk(disk: diskURL, gb: diskGB)
            }
        }
        DispatchQueue.main.async {
            self.cloning = false
            switch result {
            case .success(let disk):
                self.refresh()
                self.selected = disk
                self.naming = false
                if autoStart {
                    self.session(for: disk).bootDisk(disk, pointer: true)
                }
            case .failure(let message):
                self.naming = name != nil
                self.error = message
            }
        }
    }

    func refresh() {
        let status = Worker.status(dir: SupportDir.url)
        snapshotReady = status.goldenReady
        let found = status.machines.map { item in
            Machine(name: item.name, disk: item.disk, key: item.key ?? item.disk)
        }
        let liveKeys = Set(found.map(\.key))
        if machines != found {
            machines = found
        }
        for key in sessions.keys.filter({ !liveKeys.contains($0) }) {
            sessions[key]?.stop()
            sessions.removeValue(forKey: key)
            windowSlots.removeValue(forKey: key)
        }
        for key in sideTabsByMachine.keys.filter({ !liveKeys.contains($0) }) {
            sideTabsByMachine[key]?.disconnectAll()
            sideTabsByMachine.removeValue(forKey: key)
            windowSideTabsSlots.removeValue(forKey: key)
        }
        for item in status.machines {
            let key = item.key ?? item.disk
            sideTabsByMachine[key]?.retarget(item.disk)
            if let existing = sessions[key] {
                existing.retarget(item.disk)
                existing.syncIdleFromWorker(
                    disk: item.disk,
                    paused: item.paused ?? false,
                    previewPath: item.preview
                )
            } else {
                let created = GuestSession(
                    disk: item.disk,
                    paused: item.paused ?? false,
                    previewPath: item.preview
                )
                bindGuestCallbacks(created, key: key)
                sessions[key] = created
            }
        }
        if let current = selected {
            if !found.contains(where: { $0.disk == current }) {
                selected = found.first?.disk
            } else {
                detailSlot.select(session(for: current))
                detailSideTabsSlot.select(sideTabs(for: current))
            }
        }
    }

    func windowSlot(for machineKey: String, disk: String) -> GuestSlot {
        let current = session(for: disk)
        if let slot = windowSlots[machineKey] {
            slot.select(current)
            return slot
        }
        let slot = GuestSlot(current)
        windowSlots[machineKey] = slot
        return slot
    }

    func windowSideTabsSlot(for machineKey: String, disk: String) -> SideTabsSlot {
        let current = sideTabs(for: disk)
        if let slot = windowSideTabsSlots[machineKey] {
            slot.select(current)
            return slot
        }
        let slot = SideTabsSlot(current)
        windowSideTabsSlots[machineKey] = slot
        return slot
    }

    private func bindGuestCallbacks(_ guest: GuestSession, key: String) {
        guest.onStopOrPause = { [weak self] isPaused in
            self?.sideTabsByMachine[key]?.stopAllForGuestHalt(paused: isPaused)
        }
    }

    /// Same guest after the sidebar selects another row. Keyed by Rust's persistent machine id so rename never drops or aliases a session.
    func session(for disk: String) -> GuestSession {
        let key = sessionKey(for: disk)
        if let existing = sessions[key] {
            existing.retarget(disk)
            return existing
        }
        let created = GuestSession(disk: disk)
        bindGuestCallbacks(created, key: key)
        sessions[key] = created
        return created
    }

    func sideTabs(for disk: String) -> MachineSideTabs {
        let key = sessionKey(for: disk)
        if let existing = sideTabsByMachine[key] {
            existing.retarget(disk)
            return existing
        }
        let created = MachineSideTabs(disk: disk)
        sideTabsByMachine[key] = created
        return created
    }

    func shellSession(for disk: String) -> ShellSession {
        let tabs = sideTabs(for: disk)
        if let existing = tabs.primaryShellSession {
            return existing
        }
        tabs.ensureTerminalSession()
        return tabs.primaryShellSession!
    }

    var hasRunningMachinesToPause: Bool {
        sessions.values.contains(where: \.needsPauseOnQuit)
    }

    /// Pauses every running machine (and waits for any already mid-pause) so they can resume on next launch.
    /// Returns `true` when async pausing was started and `completion` will be called on the main queue.
    @discardableResult
    func pauseRunningMachines(completion: @escaping () -> Void) -> Bool {
        let targets = sessions.values.filter(\.needsPauseOnQuit)
        guard !targets.isEmpty else { return false }
        var remaining = targets.count
        var done = false
        let oneFinished: () -> Void = {
            guard !done else { return }
            remaining -= 1
            if remaining <= 0 {
                done = true
                completion()
            }
        }
        for session in targets {
            session.pauseGuest {
                if Thread.isMainThread {
                    oneFinished()
                } else {
                    DispatchQueue.main.async(execute: oneFinished)
                }
            }
        }
        return true
    }

    func resolveMachine(_ query: String) -> Machine? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        if let exact = machines.first(where: { $0.name == q || $0.key == q || $0.disk == q }) {
            return exact
        }
        let ci = machines.filter { $0.name.caseInsensitiveCompare(q) == .orderedSame }
        return ci.count == 1 ? ci.first : nil
    }

    func machineState(for disk: String) -> String {
        let s = session(for: disk)
        if s.pausing { return "pausing" }
        if s.stopping { return "stopping" }
        if s.starting { return "starting" }
        if s.paused { return "paused" }
        if !s.stopped { return "running" }
        return GuestPause.isPaused(beside: URL(fileURLWithPath: disk)) ? "paused" : "stopped"
    }

    func removeHeadless(_ disk: String) -> String? {
        release(disk)
        let result = Worker.deleteMachine(dir: SupportDir.url, disk: disk)
        switch result {
        case .success:
            refresh()
            return nil
        case .failure(let message):
            refresh()
            return message
        }
    }

    func renameHeadless(_ disk: String, to name: String) -> ClonedDisk {
        let wasSelected = (selected == disk)
        let result = Worker.renameMachine(dir: SupportDir.url, disk: disk, name: name)
        if case .success(let next) = result {
            refresh()
            if wasSelected { selected = next }
        }
        return result
    }
}

/// Defers app termination while running virtual machines save their paused state to disk.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var library: LibraryModel?
    private var controlServer: ControlServer?
    private var terminating = false
    /// Test hook so `applicationShouldTerminate` can be verified without exiting the test process.
    var replyToTerminate: ((NSApplication, Bool) -> Void)?
    var terminationTimeout: TimeInterval = 60

    func bind(_ model: LibraryModel) {
        if library !== model {
            library = model
            controlServer?.stop()
            if ProcessInfo.processInfo.environment["VMM_DISABLE_CONTROL_SERVER"] != "1" {
                controlServer = ControlServer(library: model)
            }
        }
    }

    func applicationWillTerminate(_: Notification) {
        controlServer?.stop()
        controlServer = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating {
            return .terminateLater
        }
        guard let library, library.hasRunningMachinesToPause else {
            return .terminateNow
        }
        terminating = true
        var replied = false
        let finish: () -> Void = { [weak self] in
            guard !replied else { return }
            replied = true
            DispatchQueue.main.async {
                if let custom = self?.replyToTerminate {
                    self?.terminating = false
                    custom(sender, true)
                } else {
                    sender.reply(toApplicationShouldTerminate: true)
                }
            }
        }
        let started = library.pauseRunningMachines {
            finish()
        }
        if !started {
            terminating = false
            return .terminateNow
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + terminationTimeout) {
            finish()
        }
        return .terminateLater
    }
}

enum AppWindow {
    static func closeMain() {
        for window in NSApp.windows where isMain(window) && window.isVisible { window.close() }
    }

    static func closeQuickStart() {
        for window in NSApp.windows where isQuickStart(window) && window.isVisible { window.close() }
    }

    static func isMain(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id == "main"
            || id.hasPrefix("main-")
            || window.title == "Virtual Machine Manager"
            || window.title == "Welcome"
    }

    static func isQuickStart(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id == "quick-start"
            || id.hasPrefix("quick-start-")
            || window.title == "Quick Start"
    }

    static func lockIconOnlyToolbar(_ window: NSWindow) {
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        guard let toolbar = window.toolbar else { return }
        if toolbar.autosavesConfiguration {
            toolbar.autosavesConfiguration = false
        }
        if toolbar.displayMode != .iconOnly {
            toolbar.displayMode = .iconOnly
        }
        if toolbar.allowsUserCustomization {
            toolbar.allowsUserCustomization = false
        }
        if #available(macOS 15.0, *), toolbar.allowsDisplayModeCustomization {
            toolbar.allowsDisplayModeCustomization = false
        }
        prioritizePanelToggle(in: toolbar)
    }

    static func prioritizePanelToggle(in toolbar: NSToolbar) {
        for item in toolbar.items {
            if item.toolTip == "Hide Inspector" || item.toolTip == "Show Inspector"
                || item.toolTip == "Hide Right Panel" || item.toolTip == "Show Right Panel" {
                if item.visibilityPriority != .high {
                    item.visibilityPriority = .high
                }
            }
        }
    }

    static func prepareSplashFrame(_ window: NSWindow, recenter: Bool = true) {
        window.title = "Welcome"
        window.titleVisibility = .visible
        window.styleMask.remove(.resizable)
        window.isRestorable = false
        window.contentView?.layoutSubtreeIfNeeded()
        let height = max(window.contentView?.fittingSize.height ?? 0, 248)
        let contentSize = NSSize(width: WindowMetrics.splashWidth, height: height)
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
        if recenter {
            let screen = WindowMetrics.visibleFrame(for: window)
            let frame = NSRect(
                x: round(screen.minX + (screen.width - frameSize.width) / 2),
                y: round(screen.minY + (screen.height - frameSize.height) / 2),
                width: frameSize.width,
                height: frameSize.height
            )
            if window.frame != frame {
                window.setFrame(frame, display: window.isVisible)
            }
        } else if abs(window.frame.width - frameSize.width) > 0.5 || abs(window.frame.height - frameSize.height) > 0.5 {
            let frame = NSRect(
                x: round(window.frame.midX - frameSize.width / 2),
                y: round(window.frame.midY - frameSize.height / 2),
                width: frameSize.width,
                height: frameSize.height
            )
            window.setFrame(frame, display: window.isVisible)
        }
    }

    static func prepareLibraryFrame(_ window: NSWindow, fillScreen: Bool = false) {
        window.title = "Virtual Machine Manager"
        window.titleVisibility = .hidden
        window.styleMask.insert(.resizable)
        window.isRestorable = false
        let screen = WindowMetrics.visibleFrame(for: window)
        let minW = min(WindowMetrics.libraryMin.width, screen.width)
        let minH = min(WindowMetrics.libraryMin.height, screen.height)
        let tooSmall = window.frame.width < minW || window.frame.height < minH
        guard (fillScreen && window.attachedSheet == nil) || tooSmall else { return }
        if window.frame != screen {
            window.setFrame(screen, display: window.isVisible)
        }
    }

    static func prepareQuickStartFrame(_ window: NSWindow, fillScreen: Bool = false) {
        window.title = "Quick Start"
        window.titleVisibility = .visible
        window.styleMask.insert(.resizable)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        let visible = WindowMetrics.visibleFrame(for: window)
        let contentRect = window.contentRect(forFrameRect: visible)
        let minSize = NSSize(
            width: min(WindowMetrics.quickStartWidth, visible.width),
            height: min(WindowMetrics.quickStartMinHeight, visible.height)
        )
        let maxSize = NSSize(
            width: max(minSize.width, visible.width),
            height: max(minSize.height, contentRect.height)
        )
        if window.contentMinSize != minSize { window.contentMinSize = minSize }
        if window.contentMaxSize != maxSize { window.contentMaxSize = maxSize }
        if fillScreen {
            if window.frame != visible {
                window.setFrame(visible, display: window.isVisible)
            }
            return
        }
        var frame = window.frame
        if frame.height > visible.height { frame.size.height = visible.height }
        if frame.width > visible.width { frame.size.width = visible.width }
        if frame.maxY > visible.maxY { frame.origin.y -= frame.maxY - visible.maxY }
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        if frame.minX < visible.minX { frame.origin.x = visible.minX }
        if frame.maxX > visible.maxX { frame.origin.x -= frame.maxX - visible.maxX }
        if frame != window.frame {
            window.setFrame(frame, display: window.isVisible)
        }
    }
}

struct Welcome: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @ObservedObject var library: LibraryModel
    @ObservedObject var wizard: Wizard
    @StateObject private var windowTabs: BrowserWindowTabs
    @State private var panel = MachineSidePanelState()

    init(library: LibraryModel, wizard: Wizard = Wizard()) {
        self.library = library
        self.wizard = wizard
        let initialKey: String? = library.reopenAsNewTab ? nil : library.selected.flatMap { disk in
            library.machines.first(where: { $0.disk == disk })?.key
        }
        _windowTabs = StateObject(wrappedValue: BrowserWindowTabs(
            isPrimary: true,
            initialMachineKey: initialKey,
            guestSlot: library.detailSlot,
            sideTabsSlot: library.detailSideTabsSlot
        ))
    }

    private var showsLibrary: Bool { library.snapshotReady || !library.machines.isEmpty }

    var body: some View {
        Group {
            if showsLibrary {
                BrowserWindowContent(
                    library: library,
                    windowTabs: windowTabs,
                    panel: $panel
                )
            } else {
                splash
            }
        }
        .background(MainWindowChrome(splash: !showsLibrary))
        .sheet(isPresented: Binding(get: { library.renaming }, set: { shown in
            if !shown { library.cancelName() }
        })) {
            NameMachine(library: library)
        }
        .alert(
            "Delete “\(deletingName)”?",
            isPresented: Binding(
                get: { library.deleting && !library.cloning },
                set: { shown in
                    // The Delete action starts the removal first (cloning = true); only a real dismiss cancels.
                    if !shown && !library.cloning { library.cancelDelete() }
                }
            )
        ) {
            Button("Cancel", role: .cancel) { library.cancelDelete() }
            Button("Delete", role: .destructive) { library.confirmDelete() }
        } message: {
            Text("The virtual machine and its disk will be removed. This can’t be undone.")
        }
        .alert(
            "Couldn’t Delete Virtual Machine",
            isPresented: Binding(
                get: { library.deleteError != nil },
                set: { if !$0 { library.deleteError = nil } }
            ),
            presenting: library.deleteError
        ) { _ in
            Button("OK", role: .cancel) { library.deleteError = nil }
        } message: { message in
            Text(message)
        }
        .onAppear {
            wizard.bindSceneActions(
                openMain: { openWindow(id: "main") },
                dismissQuickStart: {
                    dismissWindow(id: "quick-start")
                    AppWindow.closeQuickStart()
                }
            )
            library.appear()
            if LibraryModel.hasPendingFirstName {
                DispatchQueue.main.async {
                    library.offerFirstName()
                }
            }
            if !wizard.isActive {
                AppWindow.closeQuickStart()
            }
        }
        .onChange(of: showsLibrary) { _, shown in
            if shown && !wizard.isActive {
                AppWindow.closeQuickStart()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.appear()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidChange)) { _ in
            if (library.snapshotReady || !library.machines.isEmpty) && !wizard.isActive {
                AppWindow.closeQuickStart()
            }
        }
    }

    /// The running app's own icon (matches the Dock), falling back to the bundled AppIcon.icns.
    private static let appIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let image = NSImage(contentsOfFile: "Resources/AppIcon.icns") {
            return image
        }
        return NSApp?.applicationIconImage
    }()

    /// Quick Start is how a first snapshot is made.
    private var splash: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Image(nsImage: Self.appIcon ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 84, height: 84)
            Text("Welcome")
                .font(.title2.weight(.semibold))
                .padding(.top, 16)
            Text("Download Debian 13 for this Mac.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)
            Button(action: openQuickStart) {
                Text("Quick Start")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .vmmGlassProminentButtonStyle()
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 22)
            Spacer(minLength: 28)
        }
        .padding(.horizontal, 36)
        .frame(width: WindowMetrics.splashWidth)
    }

    private var deletingName: String {
        let target = library.deletingDisk ?? library.selected
        return library.machines.first { $0.disk == target }?.name ?? "this virtual machine"
    }

    private func openQuickStart() {
        openWindow(id: "quick-start")
        DispatchQueue.main.async {
            dismissWindow(id: "main")
            AppWindow.closeMain()
        }
    }
}

// MARK: - Chrome-Style Liquid Glass Browser Tabs & Fuzzy Search New Tab

enum BrowserTabKind: Equatable, Hashable {
    case machine(key: String)
    case newTab
    case createMachine
}

struct BrowserTab: Identifiable, Equatable {
    let id: UUID
    var kind: BrowserTabKind

    init(id: UUID = UUID(), kind: BrowserTabKind) {
        self.id = id
        self.kind = kind
    }
}

/// Fuzzy subsequence matching for the New Tab search engine.
struct FuzzyMatchResult: Equatable {
    let score: Int
    let matchedIndices: Set<Int>

    static func match(_ text: String, query: String) -> FuzzyMatchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return FuzzyMatchResult(score: 0, matchedIndices: []) }
        let chars = Array(text)
        let lowerChars = Array(text.lowercased())
        let qChars = Array(trimmed.lowercased())
        var qi = 0
        var score = 0
        var prev = -2
        var matched: Set<Int> = []
        for ti in 0..<lowerChars.count where qi < qChars.count {
            if lowerChars[ti] == qChars[qi] {
                score += (ti == prev + 1 ? 10 : 1)
                if ti == 0 || chars[ti - 1] == " " || chars[ti - 1] == "-" || chars[ti - 1] == "_" {
                    score += 5
                }
                prev = ti
                matched.insert(ti)
                qi += 1
            }
        }
        guard qi == qChars.count else { return nil }
        return FuzzyMatchResult(score: score, matchedIndices: matched)
    }

    func highlighted(_ text: String) -> AttributedString {
        var result = AttributedString()
        for (idx, ch) in text.enumerated() {
            var part = AttributedString(String(ch))
            if matchedIndices.contains(idx) {
                part.foregroundColor = .accentColor
                part.font = .system(size: 13, weight: .semibold)
            }
            result.append(part)
        }
        return result
    }
}

/// Per-window browser tab state: open VM tabs, New Tab, and slots bound to the active tab's VM.
final class BrowserWindowTabs: ObservableObject {
    let windowID = UUID()
    let isPrimary: Bool
    @Published private(set) var tabs: [BrowserTab]
    @Published var activeTabID: UUID
    let guestSlot: GuestSlot
    let sideTabsSlot: SideTabsSlot

    init(
        isPrimary: Bool = false,
        initialMachineKey: String? = nil,
        guestSlot: GuestSlot = GuestSlot(),
        sideTabsSlot: SideTabsSlot = SideTabsSlot()
    ) {
        self.isPrimary = isPrimary
        self.guestSlot = guestSlot
        self.sideTabsSlot = sideTabsSlot
        let first: BrowserTab
        if let key = initialMachineKey, !key.isEmpty {
            first = BrowserTab(kind: .machine(key: key))
        } else {
            first = BrowserTab(kind: .newTab)
        }
        self.tabs = [first]
        self.activeTabID = first.id
    }

    var activeTab: BrowserTab? {
        tabs.first { $0.id == activeTabID } ?? tabs.first
    }

    var activeMachineKey: String? {
        if case .machine(let key) = activeTab?.kind { return key }
        return nil
    }

    var openMachineKeys: Set<String> {
        Set(tabs.compactMap { tab -> String? in
            if case .machine(let key) = tab.kind { return key }
            return nil
        })
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
    }

    func selectNextTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        activeTabID = tabs[(idx + 1) % tabs.count].id
    }

    func selectPreviousTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        activeTabID = tabs[(idx - 1 + tabs.count) % tabs.count].id
    }

    /// Selects tab at 0-based `index`, or the last tab when `index < 0` (Chrome/Firefox ⌘9).
    func selectTab(at index: Int) {
        guard !tabs.isEmpty else { return }
        if index < 0 {
            activeTabID = tabs[tabs.count - 1].id
        } else if tabs.indices.contains(index) {
            activeTabID = tabs[index].id
        }
    }

    /// Opens a fresh New Tab (like Chrome, multiple New Tabs can be open at once).
    func openNewTab() {
        let tab = BrowserTab(kind: .newTab)
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// Opens the in-tab New Virtual Machine page: focuses an existing create tab, replaces the active New Tab, or appends one.
    func openCreateMachine() {
        if let existing = tabs.first(where: { $0.kind == .createMachine }) {
            activeTabID = existing.id
            return
        }
        if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
           tabs[currentIdx].kind == .newTab {
            tabs[currentIdx].kind = .createMachine
            activeTabID = tabs[currentIdx].id
            return
        }
        let tab = BrowserTab(kind: .createMachine)
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// Returns any Create Machine tab in this window back to New Tab.
    func cancelCreateMachine() {
        for idx in tabs.indices where tabs[idx].kind == .createMachine {
            tabs[idx].kind = .newTab
        }
    }

    /// Opens a machine in this window: focuses its existing tab, replaces the active New Tab / Create tab, or appends a tab.
    func openMachine(key: String) {
        if let existing = tabs.first(where: { $0.kind == .machine(key: key) }) {
            if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
               tabs[currentIdx].kind == .newTab || tabs[currentIdx].kind == .createMachine {
                tabs.remove(at: currentIdx)
            }
            activeTabID = existing.id
            return
        }
        if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
           tabs[currentIdx].kind == .newTab || tabs[currentIdx].kind == .createMachine {
            tabs[currentIdx].kind = .machine(key: key)
            activeTabID = tabs[currentIdx].id
            return
        }
        let tab = BrowserTab(kind: .machine(key: key))
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// Closes a tab without pausing or stopping the VM (quitting the app pauses running VMs).
    /// Returns `true` when the last tab closed (caller should close this window, matching Chrome).
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
        tabs.remove(at: index)
        if tabs.isEmpty {
            return true
        }
        if activeTabID == id {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }
        return false
    }

    /// Removes a VM tab from this window so it can be moved into a new window.
    func detachMachineTab(_ id: UUID) -> String? {
        guard let tab = tabs.first(where: { $0.id == id }),
              case .machine(let key) = tab.kind else { return nil }
        _ = closeTab(id)
        return key
    }

    func closeOtherTabs(keeping id: UUID) {
        let others = tabs.filter { $0.id != id }.map(\.id)
        for otherID in others {
            _ = closeTab(otherID)
        }
        if tabs.contains(where: { $0.id == id }) {
            activeTabID = id
        }
    }

    /// Reconciles tabs against `library.machines` and binds `guestSlot` / `sideTabsSlot` to the active tab.
    func sync(with library: LibraryModel, updateLibrarySelection: Bool = false) {
        let validKeys = Set(library.machines.map(\.key))
        tabs.removeAll { tab in
            if case .machine(let key) = tab.kind {
                return !validKeys.contains(key)
            }
            return false
        }
        if tabs.isEmpty {
            if isPrimary, !library.reopenAsNewTab, let disk = library.selected,
               let machine = library.machines.first(where: { $0.disk == disk }) {
                let tab = BrowserTab(kind: .machine(key: machine.key))
                tabs = [tab]
                activeTabID = tab.id
            } else {
                let fresh = BrowserTab(kind: .newTab)
                tabs = [fresh]
                activeTabID = fresh.id
            }
        } else if !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabs[0].id
        }

        library.registerBrowserWindow(windowID, machineKeys: openMachineKeys)

        if let key = activeMachineKey,
           let machine = library.machines.first(where: { $0.key == key }) {
            let session = library.session(for: machine.disk)
            if guestSlot.session !== session {
                guestSlot.select(session)
            }
            let sideTabs = library.sideTabs(for: machine.disk)
            if sideTabsSlot.session !== sideTabs {
                sideTabsSlot.select(sideTabs)
            }
            if updateLibrarySelection && library.selected != machine.disk {
                library.selected = machine.disk
            }
        } else {
            if updateLibrarySelection && library.selected != nil {
                library.selected = nil
            }
        }
    }
}

/// Shared Chrome-style tabbed browser window (used by both the primary `Welcome` window and extra `browser` windows).
struct BrowserWindowContent: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var library: LibraryModel
    @ObservedObject var windowTabs: BrowserWindowTabs
    @ObservedObject private var guestSlot: GuestSlot
    @Binding var panel: MachineSidePanelState
    @State private var windowWidth: CGFloat = WindowMetrics.library.width
    @State private var hostWindow: NSWindow?

    init(library: LibraryModel, windowTabs: BrowserWindowTabs, panel: Binding<MachineSidePanelState>) {
        self.library = library
        self.windowTabs = windowTabs
        self.guestSlot = windowTabs.guestSlot
        self._panel = panel
    }

    private var guest: GuestSession { guestSlot.session }

    private var activeMachine: Machine? {
        guard let key = windowTabs.activeMachineKey else { return nil }
        return library.machines.first { $0.key == key }
    }

    private var inspectorPresented: Binding<Bool> {
        Binding(
            get: { panel.isPresented && activeMachine != nil },
            set: {
                guard !WindowWidthObserver.isSettlingInspector else { return }
                panel.isPresented = $0
            }
        )
    }

    private var maxInspectorWidth: CGFloat {
        guard windowWidth > 1 else { return MachineSidePanelState.maxWidth }
        let available = windowWidth - MachineSidePanelState.minMainWidth
        return min(MachineSidePanelState.maxWidth, max(MachineSidePanelState.minWidth, available))
    }

    private var tabStripMaxWidth: CGFloat {
        let inspectorReserve: CGFloat = inspectorPresented.wrappedValue ? min(panel.width, maxInspectorWidth) : 0
        let rightControlsReserve: CGFloat = 175
        return max(160, windowWidth - inspectorReserve - 96 - rightControlsReserve)
    }

    private var handlesKeyShortcuts: Bool {
        if let win = hostWindow {
            return win.isKeyWindow || (windowTabs.isPrimary && NSApp.keyWindow == nil)
        }
        return windowTabs.isPrimary
    }

    var body: some View {
        ZStack {
            if let machine = activeMachine {
                Install(
                    disk: machine.disk,
                    machineName: machine.name,
                    slot: windowTabs.guestSlot,
                    tabsSlot: windowTabs.sideTabsSlot
                )
            } else if windowTabs.activeTab?.kind == .createMachine {
                CreateMachinePage(
                    library: library,
                    onCancel: {
                        library.cancelName()
                        windowTabs.cancelCreateMachine()
                        windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
                    }
                )
            } else {
                BrowserNewTabView(
                    library: library,
                    windowTabs: windowTabs,
                    onOpenMachine: { key in
                        windowTabs.openMachine(key: key)
                        windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
                    },
                    onOpenInNewWindow: { key in
                        if let machine = library.machines.first(where: { $0.key == key }) {
                            library.session(for: machine.disk).releaseScreen()
                        }
                        openWindow(id: "browser", value: key)
                    },
                    onCreateMachine: { prefill in
                        library.cloneNew(prefillName: prefill)
                        windowTabs.openCreateMachine()
                        windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
                    }
                )
            }
        }
        .transaction { $0.animation = nil }
        .frame(minWidth: MachineSidePanelState.minMainWidth, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("")
        .toolbar {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) {
                    tabBar
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
            } else {
                ToolbarItem(placement: .navigation) {
                    tabBar
                }
                ToolbarItem(placement: .principal) {
                    Spacer()
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                playPauseButton
                stopButton
            }
            if !inspectorPresented.wrappedValue {
                ToolbarItem(placement: .confirmationAction) {
                    panelToggleButton
                }
            }
        }
        .inspector(isPresented: inspectorPresented) {
            BrowserInspector(
                disk: activeMachine?.disk,
                guestSlot: windowTabs.guestSlot,
                tabsSlot: windowTabs.sideTabsSlot,
                panel: $panel
            )
            .inspectorColumnWidth(
                min: MachineSidePanelState.minWidth,
                ideal: min(MachineSidePanelState.defaultWidth, maxInspectorWidth),
                max: maxInspectorWidth
            )
        }
        .background(WindowWidthObserver(inspectorPresented: inspectorPresented.wrappedValue) { windowWidth = $0 })
        .background(BrowserWindowRefObserver { hostWindow = $0 })
        .frame(
            minWidth: WindowMetrics.libraryMin.width,
            idealWidth: WindowMetrics.library.width,
            maxWidth: .infinity,
            minHeight: WindowMetrics.libraryMin.height,
            idealHeight: WindowMetrics.library.height,
            maxHeight: .infinity
        )
        .onAppear {
            if library.naming && handlesKeyShortcuts {
                windowTabs.openCreateMachine()
            } else if library.reopenAsNewTab {
                library.reopenAsNewTab = false
            } else if windowTabs.isPrimary,
                      windowTabs.tabs.count == 1,
                      windowTabs.tabs[0].kind == .newTab,
                      let disk = library.selected,
                      let machine = library.machines.first(where: { $0.disk == disk }) {
                windowTabs.openMachine(key: machine.key)
            }
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onDisappear {
            library.unregisterBrowserWindow(windowTabs.windowID)
        }
        .onChange(of: windowTabs.activeTabID) { _, _ in
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onChange(of: library.naming) { _, isNaming in
            if isNaming {
                guard handlesKeyShortcuts else { return }
                windowTabs.openCreateMachine()
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            } else {
                windowTabs.cancelCreateMachine()
                windowTabs.sync(with: library, updateLibrarySelection: false)
            }
        }
        .onChange(of: library.machines) { _, _ in
            windowTabs.sync(with: library, updateLibrarySelection: false)
        }
        .onChange(of: library.selected) { _, nextDisk in
            let ownsCreate = windowTabs.activeTab?.kind == .createMachine
            guard (windowTabs.isPrimary || ownsCreate), handlesKeyShortcuts, let nextDisk,
                  let machine = library.machines.first(where: { $0.disk == nextDisk }),
                  windowTabs.activeMachineKey != machine.key else { return }
            windowTabs.openMachine(key: machine.key)
            windowTabs.sync(with: library, updateLibrarySelection: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmNewTab)) { _ in
            guard handlesKeyShortcuts else { return }
            windowTabs.openNewTab()
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmCloseTab)) { _ in
            guard handlesKeyShortcuts, let id = windowTabs.activeTab?.id else { return }
            closeTab(id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectNextTab)) { _ in
            guard handlesKeyShortcuts else { return }
            windowTabs.selectNextTab()
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectPreviousTab)) { _ in
            guard handlesKeyShortcuts else { return }
            windowTabs.selectPreviousTab()
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectTabIndex)) { note in
            guard handlesKeyShortcuts, let index = note.object as? Int else { return }
            windowTabs.selectTab(at: index)
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmToggleInspector)) { _ in
            guard handlesKeyShortcuts, activeMachine != nil else { return }
            if !panel.isPresented && windowTabs.sideTabsSlot.session.selectedTool == .shell {
                windowTabs.sideTabsSlot.session.ensureTerminalSession()
            }
            withAnimation(.easeInOut(duration: 0.2)) {
                panel.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectInspectorTool)) { note in
            guard handlesKeyShortcuts, activeMachine != nil,
                  let raw = note.object as? String,
                  let tool = MachineSideTool(rawValue: raw) else { return }
            windowTabs.sideTabsSlot.session.selectTool(tool)
            if !panel.isPresented {
                withAnimation(.easeInOut(duration: 0.2)) {
                    panel.isPresented = true
                }
            }
        }
        .onChange(of: panel.isPresented) { _, shown in
            if handlesKeyShortcuts {
                library.inspectorShown = shown
            }
        }
    }

    private var showPauseIcon: Bool {
        activeMachine != nil && !guest.stopped && !guest.paused && !guest.starting && !guest.stopping
    }

    private var playPauseDisabled: Bool {
        activeMachine == nil || guest.starting || guest.pausing || guest.stopping
    }

    private var playPauseButton: some View {
        Button {
            guard let disk = activeMachine?.disk else { return }
            if guest.stopped || guest.paused {
                guest.bootDisk(disk, pointer: true)
            } else {
                guest.pauseGuest()
            }
        } label: {
            Image(systemName: showPauseIcon ? "pause.fill" : "play.fill")
        }
        .disabled(playPauseDisabled)
        .help(showPauseIcon ? "Pause" : (activeMachine != nil && guest.paused ? "Resume" : "Start"))
    }

    private var stopDisabled: Bool {
        activeMachine == nil || guest.stopping || (guest.stopped && !guest.paused && !guest.pausing)
    }

    private var stopButton: some View {
        Button {
            guard let disk = activeMachine?.disk else { return }
            NotificationCenter.default.post(name: .vmmRequestStop, object: disk)
        } label: {
            Image(systemName: "stop.fill")
        }
        .disabled(stopDisabled)
        .help("Stop…")
    }

    private var panelToggleButton: some View {
        Button {
            if !panel.isPresented && windowTabs.sideTabsSlot.session.selectedTool == .shell {
                windowTabs.sideTabsSlot.session.ensureTerminalSession()
            }
            withAnimation(.easeInOut(duration: 0.2)) {
                panel.toggle()
            }
        } label: {
            Image(systemName: "sidebar.trailing")
        }
        .disabled(activeMachine == nil)
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help("Show Inspector")
    }

    private var tabBar: some View {
        BrowserTabBar(
            library: library,
            windowTabs: windowTabs,
            maxWidth: tabStripMaxWidth,
            onSelect: { id in
                windowTabs.selectTab(id)
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            },
            onClose: { id in
                closeTab(id)
            },
            onNewTab: {
                windowTabs.openNewTab()
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            },
            onMoveToNewWindow: { id in
                if let key = windowTabs.detachMachineTab(id) {
                    if let machine = library.machines.first(where: { $0.key == key }) {
                        library.session(for: machine.disk).releaseScreen()
                    }
                    windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
                    openWindow(id: "browser", value: key)
                }
            },
            onCloseOthers: { id in
                windowTabs.closeOtherTabs(keeping: id)
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            }
        )
    }

    private func closeTab(_ id: UUID) {
        let closingTab = windowTabs.tabs.first(where: { $0.id == id })
        if closingTab?.kind == .createMachine {
            library.cancelName()
        }
        let closingKey: String? = {
            guard let tab = closingTab,
                  case .machine(let key) = tab.kind else { return nil }
            return key
        }()
        let shouldCloseWindow = windowTabs.closeTab(id)
        if shouldCloseWindow {
            if let key = closingKey,
               let machine = library.machines.first(where: { $0.key == key }) {
                library.session(for: machine.disk).releaseScreen()
            }
            library.markClosedLastTab(windowID: windowTabs.windowID)
            if let win = hostWindow {
                win.close()
            } else {
                dismiss()
            }
            return
        }
        windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
    }
}

/// Captures a reference to the enclosing `NSWindow` so multi-window menu shortcuts target the key window.
private struct BrowserWindowRefObserver: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> RefView {
        let view = RefView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: RefView, context: Context) {
        nsView.onWindow = onWindow
        nsView.report()
    }

    final class RefView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        private var keyMonitor: Any?

        deinit {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installKeyMonitorIfNeeded()
            report()
        }

        private func installKeyMonitorIfNeeded() {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let win = self.window, win.isKeyWindow else { return event }
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let chars = event.charactersIgnoringModifiers ?? ""
                // macOS standard: ⇧⌘] / ⇧⌘[ (also typed as ⌘} / ⌘{)
                if flags == [.command, .shift] {
                    if chars == "]" || chars == "}" {
                        NotificationCenter.default.post(name: .vmmSelectNextTab, object: nil)
                        return nil
                    }
                    if chars == "[" || chars == "{" {
                        NotificationCenter.default.post(name: .vmmSelectPreviousTab, object: nil)
                        return nil
                    }
                }
                // macOS & Chrome standard: ⌃⇥ / ⌃⇧⇥ (intercept before VZVirtualMachineView eats Tab)
                if event.keyCode == 48 { // Tab
                    if flags == [.control] {
                        NotificationCenter.default.post(name: .vmmSelectNextTab, object: nil)
                        return nil
                    }
                    if flags == [.control, .shift] {
                        NotificationCenter.default.post(name: .vmmSelectPreviousTab, object: nil)
                        return nil
                    }
                }
                // Chrome macOS standard: ⌥⌘→ / ⌥⌘←
                if flags == [.command, .option] {
                    if event.keyCode == 124 { // Right Arrow
                        NotificationCenter.default.post(name: .vmmSelectNextTab, object: nil)
                        return nil
                    }
                    if event.keyCode == 123 { // Left Arrow
                        NotificationCenter.default.post(name: .vmmSelectPreviousTab, object: nil)
                        return nil
                    }
                }
                return event
            }
        }

        func report() {
            let win = window
            DispatchQueue.main.async { [weak self] in
                self?.onWindow?(win)
            }
        }
    }
}

/// Upper-left Liquid Glass browser tab strip (max 168pt per tab, tail truncation, + New Tab circle).
private struct BrowserTabBar: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var windowTabs: BrowserWindowTabs
    var maxWidth: CGFloat
    let onSelect: (UUID) -> Void
    let onClose: (UUID) -> Void
    let onNewTab: () -> Void
    let onMoveToNewWindow: (UUID) -> Void
    let onCloseOthers: (UUID) -> Void

    @Namespace private var tabNamespace
    @State private var plusHovered = false

    private var tabWidth: CGFloat {
        let stripBudget = max(120, maxWidth - 36)
        let count = max(1, windowTabs.tabs.count)
        let gaps = CGFloat(max(0, count - 1)) * 3
        let availablePerTab = (stripBudget - gaps - 6) / CGFloat(count)
        return min(168, max(72, floor(availablePerTab)))
    }

    var body: some View {
        let stripBudget = max(120, maxWidth - 36)
        let width = tabWidth
        let totalWidth = CGFloat(windowTabs.tabs.count) * width + CGFloat(max(0, windowTabs.tabs.count - 1)) * 3

        VMMGlassContainer(spacing: 6) {
            HStack(spacing: 6) {
                Group {
                    if totalWidth > stripBudget - 6 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            tabStrip(width: width)
                                .fixedSize(horizontal: true, vertical: true)
                        }
                        .clipShape(Capsule())
                        .frame(width: stripBudget - 6)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        tabStrip(width: width)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                }
                .padding(3)
                .background { VMMGlassTabRailBackground() }

                Button(action: onNewTab) {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(plusHovered ? 0.95 : 0.78))
                        .frame(width: 30, height: 30)
                        .vmmGlassCircleSurface()
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .onHover { isHovering in
                    withAnimation(.easeOut(duration: 0.14)) { plusHovered = isHovering }
                }
                .help("New Tab")
                .accessibilityLabel("New Tab")
            }
        }
    }

    private func tabStrip(width: CGFloat) -> some View {
        HStack(spacing: 3) {
            ForEach(windowTabs.tabs) { tab in
                let machine: Machine? = {
                    if case .machine(let key) = tab.kind {
                        return library.machines.first { $0.key == key }
                    }
                    return nil
                }()
                BrowserTabItem(
                    tab: tab,
                    machine: machine,
                    session: machine.map { library.session(for: $0.disk) },
                    width: width,
                    selected: windowTabs.activeTab?.id == tab.id,
                    canCloseOthers: windowTabs.tabs.count > 1,
                    namespace: tabNamespace,
                    onSelect: {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                            onSelect(tab.id)
                        }
                    },
                    onClose: { onClose(tab.id) },
                    onMoveToNewWindow: { onMoveToNewWindow(tab.id) },
                    onCloseOthers: { onCloseOthers(tab.id) }
                )
            }
        }
    }
}

private struct BrowserTabItem: View {
    let tab: BrowserTab
    let machine: Machine?
    let session: GuestSession?
    let width: CGFloat
    let selected: Bool
    let canCloseOthers: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void
    let onMoveToNewWindow: () -> Void
    let onCloseOthers: () -> Void

    @State private var hovered = false
    @State private var closeHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var title: String {
        switch tab.kind {
        case .machine:
            return machine?.name ?? "New Tab"
        case .newTab:
            return "New Tab"
        case .createMachine:
            return "New Virtual Machine"
        }
    }

    private var inactiveInk: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.74 : 0.66)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    if let session {
                        MachineStatusDot(session: session)
                    } else {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(selected ? Color.primary : inactiveInk)
                    }
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : inactiveInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(closeHovered ? Color.primary : inactiveInk)
                    .frame(width: 16, height: 16)
                    .background(
                        Circle().fill(closeHovered ? Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12) : .clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .opacity(selected || hovered || closeHovered ? 1 : 0)
            .onHover { closeHovered = $0 }
            .help("Close Tab")
            .accessibilityLabel("Close \(title)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(width: width, height: 26)
        .vmmGlassTabSurface(active: selected, hovered: hovered, id: "browser-tab-active", namespace: namespace)
        .contentShape(Capsule())
        .onHover { hovered = $0 }
        .help(title)
        .contextMenu {
            if machine != nil {
                Button("Move Tab to New Window", action: onMoveToNewWindow)
                Divider()
            }
            Button("Close Tab", action: onClose)
            if canCloseOthers {
                Button("Close Other Tabs", action: onCloseOthers)
            }
        }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct MachineStatusDot: View {
    @ObservedObject var session: GuestSession

    private var color: Color {
        if !session.stopped && !session.paused && !session.pausing && !session.starting && !session.stopping {
            return .green
        }
        if session.paused || session.pausing || session.starting {
            return .orange
        }
        return .secondary.opacity(0.35)
    }

    private var glowColor: Color {
        if !session.stopped && !session.paused && !session.pausing && !session.starting && !session.stopping {
            return .green.opacity(0.6)
        }
        if session.paused || session.pausing || session.starting {
            return .orange.opacity(0.5)
        }
        return .clear
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .shadow(color: glowColor, radius: 4, y: 0)
    }
}

/// Unified Liquid Glass New Tab: floating Search + Grid/List switcher + New button above quiet VM cards/rows.
private struct BrowserNewTabView: View {
    private enum LayoutMode: String {
        case grid
        case list
    }

    @ObservedObject var library: LibraryModel
    @ObservedObject var windowTabs: BrowserWindowTabs
    let onOpenMachine: (String) -> Void
    let onOpenInNewWindow: (String) -> Void
    let onCreateMachine: (String?) -> Void

    @AppStorage("vmm.newTabLayout") private var layoutRaw: String = LayoutMode.grid.rawValue
    @State private var query = ""
    @State private var highlightedIndex = 0
    @FocusState private var searchFocused: Bool
    @Namespace private var layoutNamespace

    private var layout: LayoutMode {
        LayoutMode(rawValue: layoutRaw) ?? .grid
    }

    private struct RankedMachine: Identifiable {
        let machine: Machine
        let match: FuzzyMatchResult
        var id: String { machine.key }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var createDisabled: Bool {
        library.cloning || library.naming || library.renaming || library.deleting || !library.snapshotReady
    }

    private var rankedMachines: [RankedMachine] {
        let q = trimmedQuery
        return library.machines.compactMap { m in
            guard let res = FuzzyMatchResult.match(m.name, query: q) else { return nil }
            return RankedMachine(machine: m, match: res)
        }
        .sorted { lhs, rhs in
            if !q.isEmpty && lhs.match.score != rhs.match.score { return lhs.match.score > rhs.match.score }
            return lhs.machine.name.localizedCaseInsensitiveCompare(rhs.machine.name) == .orderedAscending
        }
    }

    var body: some View {
        let matches = rankedMachines
        let safeHighlight = min(highlightedIndex, max(0, matches.count - 1))

        ScrollView {
            VStack(spacing: 28) {
                commandRow(matches: matches)

                if matches.isEmpty {
                    emptyCard
                } else if layout == .grid {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 16)],
                        spacing: 16
                    ) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { idx, item in
                            BrowserNewTabGridCard(
                                session: library.session(for: item.machine.disk),
                                title: trimmedQuery.isEmpty ? AttributedString(item.machine.name) : item.match.highlighted(item.machine.name),
                                highlighted: !trimmedQuery.isEmpty && idx == safeHighlight,
                                onOpen: { onOpenMachine(item.machine.key) },
                                onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                onRename: { library.askRename(item.machine.disk) },
                                onDelete: { library.askDelete(item.machine.disk) }
                            )
                        }
                    }
                } else {
                    VMMGroup {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 {
                                VMMRowDivider(leadingInset: 156)
                            }
                            BrowserNewTabListRow(
                                session: library.session(for: item.machine.disk),
                                title: trimmedQuery.isEmpty ? AttributedString(item.machine.name) : item.match.highlighted(item.machine.name),
                                highlighted: !trimmedQuery.isEmpty && idx == safeHighlight,
                                onOpen: { onOpenMachine(item.machine.key) },
                                onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                onRename: { library.askRename(item.machine.disk) },
                                onDelete: { library.askDelete(item.machine.disk) }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: layout == .grid ? 820 : 640)
            .padding(.top, 44)
            .padding(.horizontal, 36)
            .padding(.bottom, 48)
            .frame(maxWidth: .infinity)
            .animation(.easeOut(duration: 0.18), value: layout)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RadialGradient(
                colors: [Color.accentColor.opacity(0.065), Color.clear],
                center: .top,
                startRadius: 10,
                endRadius: 340
            )
        )
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
        .onChange(of: query) { _, _ in
            highlightedIndex = 0
        }
        .onKeyPress(.downArrow) {
            guard !matches.isEmpty else { return .ignored }
            highlightedIndex = (highlightedIndex + 1) % matches.count
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !matches.isEmpty else { return .ignored }
            highlightedIndex = (highlightedIndex - 1 + matches.count) % matches.count
            return .handled
        }
        .onKeyPress(.escape) {
            guard !query.isEmpty else { return .ignored }
            query = ""
            highlightedIndex = 0
            return .handled
        }
    }

    @ViewBuilder
    private func commandRow(matches: [RankedMachine]) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($searchFocused)
                    .onSubmit { submitSelection(matches: matches) }
                if !query.isEmpty {
                    Button {
                        query = ""
                        highlightedIndex = 0
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear")
                }
            }
            .padding(.horizontal, 15)
            .frame(height: 40)
            .vmmGlassCapsule(interactive: false)

            HStack(spacing: 2) {
                layoutToggleButton(mode: .grid, systemImage: "square.grid.2x2", help: "Grid")
                layoutToggleButton(mode: .list, systemImage: "list.bullet", help: "List")
            }
            .padding(3)
            .frame(height: 40)
            .vmmGlassCapsule(interactive: false)

            Button {
                onCreateMachine(trimmedQuery.isEmpty ? nil : trimmedQuery)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text(trimmedQuery.isEmpty ? "New" : "Create")
                        .font(.system(size: 13, weight: .medium))
                }
                .padding(.horizontal, 4)
                .frame(height: 28)
            }
            .vmmGlassProminentButtonStyle(shape: .capsule)
            .controlSize(.large)
            .disabled(createDisabled)
            .help(trimmedQuery.isEmpty ? "New Virtual Machine" : "Create “\(trimmedQuery)”")
        }
    }

    @ViewBuilder
    private func layoutToggleButton(mode: LayoutMode, systemImage: String, help: String) -> some View {
        let selected = layout == mode
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                layoutRaw = mode.rawValue
            }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? .primary : .secondary)
                .frame(width: 34, height: 34)
                .vmmGlassTabSurface(active: selected, hovered: false, id: "newtab-layout-pill", namespace: layoutNamespace)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var emptyCard: some View {
        VMMGroup {
            VStack(spacing: 10) {
                Text(trimmedQuery.isEmpty ? "No virtual machines" : "No matching virtual machines")
                    .font(.system(size: 14.5, weight: .semibold))
                if !trimmedQuery.isEmpty {
                    Text("Create a new Debian 13 machine named “\(LibraryModel.prefilledName(from: trimmedQuery))”.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                Button {
                    onCreateMachine(trimmedQuery.isEmpty ? nil : trimmedQuery)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text(trimmedQuery.isEmpty ? "New Virtual Machine" : "Create “\(LibraryModel.prefilledName(from: trimmedQuery))”")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                }
                .vmmGlassProminentButtonStyle(shape: .capsule)
                .controlSize(.regular)
                .padding(.top, 4)
                .disabled(createDisabled)
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 36)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
        }
    }

    private func submitSelection(matches: [RankedMachine]) {
        if !matches.isEmpty {
            let idx = min(max(0, highlightedIndex), matches.count - 1)
            onOpenMachine(matches[idx].machine.key)
            query = ""
        } else if !trimmedQuery.isEmpty {
            onCreateMachine(trimmedQuery)
        }
    }
}

/// Concise status line (dot + state label, no IP) for New Tab cards and rows.
private struct BrowserNewTabStatusLine: View {
    @ObservedObject var session: GuestSession
    let fontSize: CGFloat

    private var label: String {
        if session.starting { return "Starting…" }
        if session.stopping { return "Stopping…" }
        if session.pausing { return "Pausing…" }
        if session.paused { return "Paused" }
        if session.stopped { return "Stopped" }
        return "Running"
    }

    private var dotColor: Color? {
        if session.starting || session.pausing || session.paused {
            return .orange
        }
        if !session.stopped && !session.stopping {
            return .green
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 6) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .shadow(color: dotColor == .green ? Color.green.opacity(0.45) : .clear, radius: 4, y: 0)
            } else {
                Circle()
                    .fill(.tertiary)
                    .frame(width: 6, height: 6)
            }
            Text(label)
                .font(.system(size: fontSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// Clean 16:10 VM preview surface used by Grid cards and List thumbnails.
private struct BrowserNewTabThumbnail: View {
    @ObservedObject var session: GuestSession
    let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    private var isActive: Bool {
        (!session.stopped && !session.stopping) || session.paused || session.pausing
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if let image = session.previewImage, isActive {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.045), Color.black.opacity(0.16)]
                        : [Color(red: 0.93, green: 0.94, blue: 0.96), Color(red: 0.89, green: 0.91, blue: 0.94)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .clipped()
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                lineWidth: 0.5
            )
        )
    }
}

/// Always-visible More menu for New Tab cards and rows (blooms into circular Liquid Glass on hover).
private struct BrowserNewTabMoreButton: View {
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    var body: some View {
        Menu {
            Button("Open in New Window", action: onOpenInNewWindow)
            Button("Rename…", action: onRename)
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background {
                    if hovered {
                        Circle()
                            .fill(Color.clear)
                            .vmmGlassCircle(interactive: true)
                    }
                }
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering in withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering } }
        .help("More")
        .accessibilityLabel("More")
    }
}

/// Sculpted quiet card (18pt outer / 11pt inner concentric) for New Tab Grid view.
private struct BrowserNewTabGridCard: View {
    @ObservedObject var session: GuestSession
    let title: AttributedString
    let highlighted: Bool
    let onOpen: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onOpen) {
                BrowserNewTabThumbnail(session: session, cornerRadius: 11)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        BrowserNewTabStatusLine(session: session, fontSize: 11.5)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                BrowserNewTabMoreButton(
                    onOpenInNewWindow: onOpenInNewWindow,
                    onRename: onRename,
                    onDelete: onDelete
                )
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 3)
        }
        .padding(7)
        .background(
            Color(nsColor: hovered || highlighted ? .tertiarySystemFill : .quaternarySystemFill),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                highlighted
                    ? AnyShapeStyle(Color.accentColor.opacity(0.75))
                    : AnyShapeStyle(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? (hovered ? 0.18 : 0.13) : 0.95),
                                Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    ),
                lineWidth: highlighted ? 1.5 : 0.5
            )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? (hovered ? 0.28 : 0.18) : (hovered ? 0.09 : 0.05)),
            radius: hovered ? 12 : 6,
            y: hovered ? 5 : 2
        )
        .offset(y: hovered ? -1.5 : 0)
        .animation(.easeOut(duration: 0.16), value: hovered)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open in New Window", action: onOpenInNewWindow)
            Button("Rename…", action: onRename)
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }
}

/// Readable row for New Tab List view (128×80 16:10 preview + active dot + name + More).
private struct BrowserNewTabListRow: View {
    @ObservedObject var session: GuestSession
    let title: AttributedString
    let highlighted: Bool
    let onOpen: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 16) {
            Button(action: onOpen) {
                HStack(spacing: 16) {
                    BrowserNewTabThumbnail(session: session, cornerRadius: 10)
                        .frame(width: 128, height: 80)
                        .shadow(
                            color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.08),
                            radius: 5,
                            y: 2
                        )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        BrowserNewTabStatusLine(session: session, fontSize: 12)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            BrowserNewTabMoreButton(
                onOpenInNewWindow: onOpenInNewWindow,
                onRename: onRename,
                onDelete: onDelete
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 100)
        .background(hovered || highlighted ? Color(nsColor: .quaternarySystemFill) : Color.clear)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open in New Window", action: onOpenInNewWindow)
            Button("Rename…", action: onRename)
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }
}

private struct BrowserInspector: View {
    let disk: String?
    @ObservedObject var guestSlot: GuestSlot
    @ObservedObject var tabsSlot: SideTabsSlot
    @Binding var panel: MachineSidePanelState

    private var guest: GuestSession { guestSlot.session }
    private var isGuestRunning: Bool { !guest.stopped && !guest.paused && !guest.pausing && !guest.starting && !guest.stopping }

    var body: some View {
        if let disk {
            MachineSidePanel(
                disk: disk,
                running: isGuestRunning,
                paused: guest.paused || guest.pausing,
                transitioning: guest.starting || guest.stopping,
                ip: guest.ip,
                sshReady: guest.sshReady,
                tabsSlot: tabsSlot,
                panel: $panel,
                onStartMachine: { guest.ensureRunning(disk, pointer: true) }
            )
        } else {
            Color.clear
        }
    }
}

/// Additional Chrome-style browser window opened via `File ▸ New Window (⌘N)` or `Move Tab to New Window`.
struct BrowserWindow: View {
    @ObservedObject var library: LibraryModel
    @StateObject private var windowTabs: BrowserWindowTabs
    @State private var panel = MachineSidePanelState()

    init(library: LibraryModel, initialMachineKey: String?) {
        self.library = library
        let initialMachine = initialMachineKey.flatMap { key in
            key.isEmpty ? nil : library.machines.first(where: { $0.key == key })
        }
        let guestSlot = initialMachine.map { GuestSlot(library.session(for: $0.disk)) } ?? GuestSlot()
        let sideTabsSlot = initialMachine.map { SideTabsSlot(library.sideTabs(for: $0.disk)) } ?? SideTabsSlot()
        _windowTabs = StateObject(wrappedValue: BrowserWindowTabs(
            isPrimary: false,
            initialMachineKey: initialMachineKey,
            guestSlot: guestSlot,
            sideTabsSlot: sideTabsSlot
        ))
    }

    var body: some View {
        BrowserWindowContent(
            library: library,
            windowTabs: windowTabs,
            panel: $panel
        )
        .background(MainWindowChrome(splash: false))
        .onAppear {
            library.appear()
        }
    }
}

/// Single-page in-tab New Virtual Machine composer matching `docs/mockups/create-vm-wizard.html`.
private struct CreateMachinePage: View {
    @ObservedObject var library: LibraryModel
    let onCancel: () -> Void

    @State private var typedGB: String = "\(LibraryModel.defaultMinDiskGB)"
    @State private var sliderGB: Double = Double(LibraryModel.defaultMinDiskGB)
    @State private var typedAtFocus: String = "\(LibraryModel.defaultMinDiskGB)"
    @State private var draggingDisk = false
    @FocusState private var nameFocused: Bool
    @FocusState private var sizeField: Bool

    private var hardwareBounds: (minCPU: Int, maxCPU: Int, minMemoryGB: Int, maxMemoryGB: Int) {
        GuestHardware.bounds
    }

    private var diskLower: Int { LibraryModel.defaultMinDiskGB }
    private var diskUpper: Int { LibraryModel.defaultMaxDiskGB }

    private var trimmedName: String {
        library.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Group {
            if library.cloning {
                creatingView
            } else {
                formView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            syncDiskControls(from: library.draftDiskGB)
            DispatchQueue.main.async { nameFocused = true }
        }
        .onChange(of: library.draftDiskGB) { _, next in
            if !draggingDisk {
                syncDiskControls(from: next)
            }
        }
    }

    private var formView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 11) {
                    Button(action: onCancel) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .vmmGlassCircle()
                    .help("Back")
                    .accessibilityLabel("Back")

                    Text("New Virtual Machine")
                        .font(.system(size: 19, weight: .semibold))
                }
                .padding(.bottom, 2)

                // Name
                VMMGroup {
                    VStack(alignment: .trailing, spacing: 0) {
                        HStack(spacing: 12) {
                            Text("Name")
                                .fontWeight(.medium)
                            Spacer(minLength: 12)
                            TextField("Name", text: $library.draftName)
                                .labelsHidden()
                                .vmmGlassInput(cornerRadius: 10, height: 30, focused: nameFocused)
                                .frame(maxWidth: 300)
                                .focused($nameFocused)
                                .onSubmit { submit() }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 46)

                        if let error = library.error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 14)
                                .padding(.bottom, 10)
                        }
                    }
                }

                // Hardware (identical slider grammar to MachineSettings)
                VMMSection {
                    VMMSectionHeader {
                        VMMSectionTitle("Hardware")
                    } trailing: {
                        EmptyView()
                    }
                } content: {
                    sliderRow(
                        title: "CPU",
                        systemImage: "cpu",
                        valueText: MachineSettings.cores(library.draftCPU),
                        minText: MachineSettings.cores(hardwareBounds.minCPU),
                        maxText: MachineSettings.cores(hardwareBounds.maxCPU),
                        value: $library.draftCPU,
                        range: hardwareBounds.minCPU...hardwareBounds.maxCPU
                    )
                    VMMRowDivider()
                    sliderRow(
                        title: "Memory",
                        systemImage: "memorychip",
                        valueText: "\(library.draftMemoryGB) GB",
                        minText: "\(hardwareBounds.minMemoryGB) GB",
                        maxText: "\(hardwareBounds.maxMemoryGB) GB",
                        value: $library.draftMemoryGB,
                        range: hardwareBounds.minMemoryGB...hardwareBounds.maxMemoryGB
                    )
                    VMMRowDivider()
                    storageRow
                }

                // Start automatically
                VMMGroup {
                    HStack(spacing: 12) {
                        Text("Start automatically")
                            .fontWeight(.medium)
                        Spacer()
                        Toggle("Start automatically", isOn: $library.draftAutoStart)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 46)
                }

                // Actions
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel", action: onCancel)
                        .vmmGlassButtonStyle()
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)
                    Button("Create") { submit() }
                        .vmmGlassProminentButtonStyle()
                        .controlSize(.large)
                        .disabled(trimmedName.isEmpty || library.cloning)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: 480)
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .vmmSoftScrollEdge()
    }

    private var creatingView: some View {
        VStack {
            Spacer()
            VMMGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Creating “\(trimmedName.isEmpty ? "My Debian" : trimmedName)”…")
                        .font(.system(size: 14, weight: .semibold))
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 360)
            Spacer()
        }
        .padding(.bottom, 40)
    }

    private func sliderRow(
        title: String,
        systemImage: String,
        valueText: String,
        minText: String,
        maxText: String,
        value: Binding<Int>,
        range: ClosedRange<Int>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 18, alignment: .center)
                Text(title)
                    .fontWeight(.medium)
                Spacer()
                Text(valueText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            VMMGlassSlider(
                value: Binding(
                    get: { min(max(Double(value.wrappedValue), Double(range.lowerBound)), Double(range.upperBound)) },
                    set: { value.wrappedValue = min(max(Int($0.rounded()), range.lowerBound), range.upperBound) }
                ),
                trackRange: Double(range.lowerBound)...Double(range.upperBound),
                valueLabel: { raw in
                    let n = min(max(Int(raw.rounded()), range.lowerBound), range.upperBound)
                    return title == "CPU" ? MachineSettings.cores(n) : "\(n) GB"
                }
            )
            .frame(maxWidth: .infinity)
            HStack {
                Text(minText)
                Spacer()
                Text(maxText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var storageRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 18, alignment: .center)
                Text("Storage")
                    .fontWeight(.medium)
                Spacer()
                HStack(spacing: 6) {
                    TextField("GB", text: $typedGB)
                        .labelsHidden()
                        .vmmGlassInput(cornerRadius: 8, height: 26, focused: sizeField)
                        .frame(width: 62)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($sizeField)
                        .onSubmit { commitTypedDisk() }
                    Text("GB")
                        .foregroundStyle(.secondary)
                }
            }
            VMMGlassSlider(
                value: $sliderGB,
                trackRange: 0...Double(diskUpper),
                allowedRange: Double(diskLower)...Double(diskUpper),
                valueLabel: { "\(wholeDisk($0)) GB" },
                onEditingChanged: { editing in
                    draggingDisk = editing
                    if !editing {
                        let gb = wholeDisk(sliderGB)
                        library.draftDiskGB = gb
                        if !sizeField { typedGB = "\(gb)" }
                    }
                }
            )
            StorageScaleLayout(minimum: diskLower, maximum: diskUpper) {
                if diskLower < diskUpper {
                    Text("\(diskLower) GB")
                }
                Text("\(diskUpper) GB")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .onChange(of: sizeField) { _, focused in
            if focused {
                typedAtFocus = typedGB
            } else if typedGB == typedAtFocus || typedGB == "\(library.draftDiskGB)" {
                typedGB = "\(library.draftDiskGB)"
            } else {
                commitTypedDisk()
            }
        }
        .onChange(of: sliderGB) { _, value in
            let gb = wholeDisk(value)
            library.draftDiskGB = gb
            if !sizeField { typedGB = "\(gb)" }
        }
    }

    private func wholeDisk(_ value: Double) -> Int {
        min(max(Int(value.rounded()), diskLower), diskUpper)
    }

    private func syncDiskControls(from gb: Int) {
        let clamped = min(max(gb, diskLower), diskUpper)
        sliderGB = Double(clamped)
        if !sizeField { typedGB = "\(clamped)" }
    }

    private func commitTypedDisk() {
        let digits = typedGB.trimmingCharacters(in: .whitespaces)
        guard let parsed = Int(digits) else {
            typedGB = "\(library.draftDiskGB)"
            typedAtFocus = typedGB
            NSSound.beep()
            return
        }
        let gb = min(max(parsed, diskLower), diskUpper)
        if gb != parsed {
            NSSound.beep()
        }
        library.draftDiskGB = gb
        typedGB = "\(gb)"
        typedAtFocus = typedGB
        sliderGB = Double(gb)
    }

    private func submit() {
        if sizeField {
            commitTypedDisk()
        }
        library.createNamed()
    }
}

/// Rename sheet for an existing virtual machine.
private struct NameMachine: View {
    @ObservedObject var library: LibraryModel
    @FocusState private var nameFocused: Bool

    private var renamingName: String {
        library.machines.first { $0.disk == (library.renamingDisk ?? library.selected) }?.name ?? library.draftName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(library.renaming ? "Rename Virtual Machine" : "New Virtual Machine")
                .font(.headline)
            Text(library.renaming
                 ? "Choose a new name for “\(renamingName)”."
                 : "A copy of the Debian 13 snapshot is created with this name.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            TextField("Name", text: $library.draftName)
                .vmmGlassInput(cornerRadius: 12, height: 34, focused: nameFocused)
                .focused($nameFocused)
                .onSubmit { library.createNamed() }
                .padding(.top, 14)
                .onAppear {
                    DispatchQueue.main.async { nameFocused = true }
                }
            if let error = library.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    library.cancelName()
                }
                .vmmGlassButtonStyle()
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
                Button(library.renaming ? "Rename" : "Create") { library.createNamed() }
                    .vmmGlassProminentButtonStyle()
                    .controlSize(.large)
                    .disabled(library.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || library.cloning)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 20)
        }
        .padding(22)
        .frame(width: 340)
    }
}

/// A machine window with no guest. Opening it is not the wizard, so it does not ask to create a virtual machine.
struct EmptyMachineWindow: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        Color.black
            .frame(minWidth: Guest.installerMin.width, minHeight: Guest.installerMin.height)
            .onAppear { library.noteBlankMachine(true) }
            .onDisappear { library.noteBlankMachine(false) }
    }
}

/// The machine, outside the sidebar. Closing it does not stop the guest. The library still owns the session.
struct MachineWindow: View {
    @ObservedObject var library: LibraryModel
    let machineKey: String
    @Environment(\.dismiss) private var dismiss
    @State private var looked = false

    private var machine: Machine? {
        library.machines.first { $0.key == machineKey }
    }

    var body: some View {
        Group {
            if let machine {
                Install(
                    disk: machine.disk,
                    machineName: machine.name,
                    windowed: true,
                    slot: library.windowSlot(for: machine.key, disk: machine.disk),
                    tabsSlot: library.windowSideTabsSlot(for: machine.key, disk: machine.disk)
                )
                .navigationTitle(machine.name)
            } else if looked {
                Color.black.onAppear { dismiss() }
            } else {
                Color.black
            }
        }
        .frame(minWidth: Guest.installerMin.width, minHeight: Guest.installerMin.height)
        .background(GuestWindowChrome(title: machine?.name ?? "Debian", onShow: restoreScreen))
        .onAppear {
            library.appear()
            looked = true
            if let disk = machine?.disk {
                library.session(for: disk).claimScreen()
                library.setDedicatedWindow(disk, open: true)
            }
        }
        .onDisappear {
            // Closing the window gives the guest view back to the library. Do not clear this later, or a new open loses the flag.
            // Replace the closed window's view so the library mounts a fresh VZVirtualMachineView.
            if let disk = library.machines.first(where: { $0.key == machineKey })?.disk {
                library.session(for: disk).claimScreen()
                library.setDedicatedWindow(disk, open: false)
            }
        }
        .onChange(of: library.machines.map(\.key)) { _, keys in
            if looked, !keys.contains(machineKey) { dismiss() }
        }
    }

    /// The window came back without a new Open. The guest view from the closed window is blank, so mount another.
    private func restoreScreen() {
        guard let disk = machine?.disk else { return }
        let session = library.session(for: disk)
        session.claimScreen()
        library.setDedicatedWindow(disk, open: true)
    }
}

/// Splash stays the compact card. The library is a normal resizable window.
/// The title is applied before the window is shown, so it does not pop in after the first frame.
private struct MainWindowChrome: NSViewRepresentable {
    var splash: Bool

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.splash = splash
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.splash = splash
        view.apply()
    }
}

/// viewDidMoveToWindow runs before the window is shown. The old async apply hid the title after launch.
private final class ChromeView: WindowLifecycleView {
    var splash = false
    private weak var configuredWindow: NSWindow?
    private var configuredSplash: Bool?
    private var initialShowPending = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        locksIconOnlyToolbar = true
    }

    required init?(coder: NSCoder) { nil }

    override func didAttachWindow() {
        apply()
    }

    override func windowWillClose() {
        configuredWindow = nil
        configuredSplash = nil
        initialShowPending = true
    }

    override func windowDidBecomeKey(reopened: Bool) {
        if reopened {
            apply()
        } else if initialShowPending, let window {
            initialShowPending = false
            applyModeFrame(window, force: true)
        }
    }

    private func applyModeFrame(_ window: NSWindow, force: Bool) {
        if splash {
            AppWindow.prepareSplashFrame(window, recenter: force)
        } else {
            AppWindow.prepareLibraryFrame(window, fillScreen: force)
        }
    }

    func apply() {
        guard let window else { return }
        if splash {
            window.styleMask.remove(.fullSizeContentView)
        } else {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = false
        enforceToolbar(window)
        let modeChanged = (configuredWindow !== window) || (configuredSplash != splash)
        configuredWindow = window
        configuredSplash = splash
        if modeChanged {
            initialShowPending = !window.isVisible
        }
        applyModeFrame(window, force: modeChanged)
        if modeChanged {
            let targetSplash = splash
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.splash == targetSplash else { return }
                self.enforceToolbar(window)
                self.applyModeFrame(window, force: true)
                if window.isVisible {
                    self.initialShowPending = false
                }
            }
        }
    }
}

/// Title is the machine name. The size stays whatever the user made it. A forced frame would fight the resize.
/// A restored window may not run onAppear. This view moves into that window, so it can mount the guest again.
private struct GuestWindowChrome: NSViewRepresentable {
    var title: String
    var onShow: () -> Void

    func makeNSView(context: Context) -> GuestChromeView {
        let view = GuestChromeView()
        view.title = title
        view.onShow = onShow
        return view
    }

    func updateNSView(_ view: GuestChromeView, context: Context) {
        view.title = title
        view.onShow = onShow
        view.apply()
    }
}

private final class GuestChromeView: WindowLifecycleView {
    var title = "Debian"
    var onShow: () -> Void = {}
    private var fullObserver: NSObjectProtocol?
    private var leaveObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        locksIconOnlyToolbar = true
    }

    required init?(coder: NSCoder) { nil }

    override func didAttachWindow() {
        apply()
        if let fullObserver { NotificationCenter.default.removeObserver(fullObserver) }
        if let leaveObserver { NotificationCenter.default.removeObserver(leaveObserver) }
        fullObserver = nil
        leaveObserver = nil
        guard let window else { return }
        fullObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willEnterFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.hideBar(window)
        }
        leaveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.showBar(window)
        }
        window.makeKeyAndOrderFront(nil)
    }

    override func windowDidBecomeKey(reopened: Bool) {
        if reopened { onShow() }
    }

    deinit {
        if let fullObserver { NotificationCenter.default.removeObserver(fullObserver) }
        if let leaveObserver { NotificationCenter.default.removeObserver(leaveObserver) }
    }

    func apply() {
        guard let window else { return }
        window.title = title
        window.styleMask.insert([.resizable, .fullSizeContentView])
        let min = NSSize(width: Guest.installerMin.width, height: Guest.installerMin.height)
        if window.contentMinSize != min {
            window.contentMinSize = min
        }
        if window.styleMask.contains(.fullScreen) {
            hideBar(window)
        } else {
            showBar(window)
        }
    }

    private func hideBar(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar?.isVisible = false
        window.styleMask.insert(.fullSizeContentView)
    }

    private func showBar(_ window: NSWindow) {
        window.toolbar?.isVisible = true
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        enforceToolbar(window)
    }
}
