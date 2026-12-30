import SwiftUI
import Combine
import AppKit

extension Notification.Name {
    static let libraryDidChange = Notification.Name("LibraryDidChange")
    /// Menu bar: toggle the active workspace window's left sidebar (⌃⌘S).
    static let vmmToggleSidebar = Notification.Name("VMMToggleSidebar")
    /// Menu bar: toggle the active workspace window's right inspector (⌥⌘I).
    static let vmmToggleInspector = Notification.Name("VMMToggleInspector")
    /// Menu bar: focus the left sidebar's Search field (⌘F).
    static let vmmFocusSearch = Notification.Name("VMMFocusSearch")
    /// Menu bar: select an inspector tool (`MachineSideTool.rawValue`) and show the inspector (⌥⌘1–⌥⌘8).
    static let vmmSelectInspectorTool = Notification.Name("VMMSelectInspectorTool")
    /// App Settings (`⌘,`): select a specific settings tab (`AppSettingsTab.rawValue`).
    static let vmmSelectSettingsTab = Notification.Name("VMMSelectSettingsTab")
    /// App Settings (`⌘,`): broadcast whenever the Settings window is presented or re-shown.
    static let vmmSettingsWindowDidShow = Notification.Name("VMMSettingsWindowDidShow")
    /// Menu bar / Top bar: ask the visible guest pane for `object` (disk path) to confirm Stop.
    static let vmmRequestStop = Notification.Name("VMMRequestStop")
    /// Broadcast when global or per-VM plugin enablement or installation changes.
    static let vmmPluginsChanged = Notification.Name("VMMPluginsChanged")
    /// Broadcast when a VM's VirtioFS shared folders (`shares.json`) change in the UI.
    static let vmmSharesChanged = Notification.Name("VMMSharesChanged")
    /// Broadcast when a VM's persisted SSH port forwards (`ports.json`) change in the UI.
    static let vmmPortsChanged = Notification.Name("VMMPortsChanged")
    /// Broadcast when a VM's APFS checkpoints change, or immediately before/after an in-place checkpoint restore.
    static let vmmCheckpointsChanged = Notification.Name("VMMCheckpointsChanged")
    /// Broadcast when a VM's maintenance memory (`MEMORY.md`, `SOUL.md`, `skills/`, `daily/`) changes.
    static let vmmMemoryChanged = Notification.Name("VMMMemoryChanged")
    /// Broadcast when a VM's Delete Protection state (`delete-protected`) changes in Settings or elsewhere.
    static let vmmDeleteProtectionChanged = Notification.Name("VMMDeleteProtectionChanged")
    /// Broadcast when a VM's Memory Balloon toggle (`memory-balloon-off`) changes in Settings or via control API.
    static let vmmMemoryBalloonChanged = Notification.Name("VMMMemoryBalloonChanged")
    /// Broadcast when macOS host memory pressure transitions between `.normal`, `.warning`, and `.critical`.
    static let vmmHostMemoryPressureChanged = Notification.Name("VMMHostMemoryPressureChanged")
}

struct Machine: Identifiable, Hashable {
    let name: String
    let disk: String
    /// Kept across a rename so the open guest is not created again.
    var key: String
    var deleteProtected = false
    var id: String { key }
}

final class LibraryModel: ObservableObject {
    @Published var machines: [Machine] = []
    @Published private(set) var pinnedMachineKeys: Set<String> = []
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
    @Published var error: String?
    @Published var cloning = false
    @Published var naming = false
    @Published var renaming = false
    @Published var deleting = false
    /// Mirrors the key workspace window's left sidebar & right inspector visibility for the View menu titles.
    @Published var sidebarShown = true
    @Published var inspectorShown = false
    /// A failed delete. Shown as an "OK" error alert; the confirmation alert has already closed.
    @Published var deleteError: String?
    /// Disk for which `Delete…` was requested while Delete Protection is enabled; shows the `Open Settings` alert.
    @Published var deleteProtectedAlertDisk: String?
    static let defaultMinDiskGB = 8
    static let defaultMaxDiskGB = 510

    @Published var draftName = "My Debian"
    @Published var draftCPU = GuestHardware.defaultCPU
    @Published var draftMemoryGB = GuestHardware.defaultMemoryGB
    @Published var draftDiskGB = LibraryModel.defaultMinDiskGB
    @Published var draftAutoStart = true
    @Published var draftDeleteProtected = true
    /// Disk being renamed or deleted. The folder under machines/ moves or goes away.
    private(set) var renamingDisk: String?
    private(set) var deletingDisk: String?
    @Published var snapshotReady = SupportDir.goldenReady
    /// The wizard asked to open the main window. That window may not exist yet, so the notification can be missed.
    private static var pendingFirstName = false
    static var hasPendingFirstName: Bool { pendingFirstName }
    /// Running clones. The detail view is one machine; this keeps the others alive.
    private var sessions: [String: GuestSession] = [:]
    private var sessionStateCancellables: [String: AnyCancellable] = [:]
    private var sideTabsByMachine: [String: MachineSideTabs] = [:]
    private var libraryObserver: NSObjectProtocol?
    private var deleteProtectionObserver: NSObjectProtocol?
    /// Tracks which machine keys each open workspace window currently displays.
    @Published private(set) var openBrowserWindows: [UUID: Set<String>] = [:]
    var reopenAsNewTab = false
    /// Reopens the primary workspace window when MCP starts a VM while all windows are closed.
    var openMainWindow: (() -> Void)?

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

    private static let pinnedMachinesFilename = "pinned-machines.json"

    private static func pinnedMachinesURL(in dir: URL = SupportDir.url) -> URL {
        dir.appendingPathComponent(pinnedMachinesFilename)
    }

    private static func loadPinnedMachineKeys(in dir: URL = SupportDir.url) -> Set<String> {
        let url = pinnedMachinesURL(in: dir)
        guard let data = try? Data(contentsOf: url),
              let keys = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(keys.filter { !$0.isEmpty })
    }

    private static func savePinnedMachineKeys(_ keys: Set<String>, in dir: URL = SupportDir.url) {
        let url = pinnedMachinesURL(in: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(keys.sorted())
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal UI preference write failure.
        }
    }

    func isPinned(_ key: String) -> Bool {
        pinnedMachineKeys.contains(key)
    }

    func setPinned(_ key: String, pinned: Bool) {
        guard !key.isEmpty else { return }
        var updated = pinnedMachineKeys
        if pinned {
            updated.insert(key)
        } else {
            updated.remove(key)
        }
        guard updated != pinnedMachineKeys else { return }
        pinnedMachineKeys = updated
        Self.savePinnedMachineKeys(updated)
    }

    func togglePin(_ key: String) {
        setPinned(key, pinned: !isPinned(key))
    }

    func isDeleteProtected(_ disk: String) -> Bool {
        if let machine = machines.first(where: { $0.disk == disk }) {
            return machine.deleteProtected
        }
        return Worker.isDeleteProtected(disk: URL(fileURLWithPath: disk))
    }

    func setDeleteProtected(_ disk: String, protected: Bool) {
        if let err = Worker.setDeleteProtected(disk: URL(fileURLWithPath: disk), protected: protected) {
            deleteError = err
        }
        refresh()
        NotificationCenter.default.post(name: .vmmDeleteProtectionChanged, object: disk)
    }

    func toggleDeleteProtected(_ disk: String) {
        setDeleteProtected(disk, protected: !isDeleteProtected(disk))
    }

    init() {
        pinnedMachineKeys = Self.loadPinnedMachineKeys()
        libraryObserver = NotificationCenter.default.addObserver(
            forName: .libraryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let disk = note.object as? String else { return }
            self.refresh()
            if disk == "prepare" {
                // Pre-loads snapshotReady = true before transitioning into the workspace window.
            } else if disk == "name" {
                self.askFromWizard()
            } else {
                self.selected = disk
            }
        }
        deleteProtectionObserver = NotificationCenter.default.addObserver(
            forName: .vmmDeleteProtectionChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            if let disk = note.object as? String,
               let protected = note.userInfo?["protected"] as? Bool,
               let idx = self.machines.firstIndex(where: { $0.disk == disk }) {
                self.machines[idx].deleteProtected = protected
            }
            self.refresh()
        }
    }

    deinit {
        if let libraryObserver {
            NotificationCenter.default.removeObserver(libraryObserver)
        }
        if let deleteProtectionObserver {
            NotificationCenter.default.removeObserver(deleteProtectionObserver)
        }
    }

    func appear() {
        refresh()
    }

    func offerFirstName() {
        appear()
        guard Self.pendingFirstName else { return }
        askFromWizard()
    }

    func askFromWizard() {
        Self.pendingFirstName = false
        guard machines.isEmpty else { return }
        askName()
    }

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

    /// Live client-side validation for New Virtual Machine and Rename Virtual Machine sheets.
    func validateCandidateName(_ raw: String, excludingDisk: String? = nil) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "." || trimmed == ".." || trimmed.contains("/") || trimmed.contains("\\") {
            return "Name cannot contain slashes or be a relative dot path."
        }
        let conflict = machines.contains { machine in
            if let excludingDisk, machine.disk == excludingDisk { return false }
            return machine.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if conflict {
            return "A virtual machine named “\(trimmed)” already exists."
        }
        return nil
    }

    /// Opens the New Virtual Machine sheet with clean defaults.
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
        draftDeleteProtected = true
        error = nil
    }

    /// Opens the New Virtual Machine sheet, optionally pre-filling the name from a search query.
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

    func askDelete(_ disk: String) {
        guard !cloning, !naming, !renaming, !deleting else { return }
        guard let machine = machines.first(where: { $0.disk == disk }) else { return }
        if machine.deleteProtected {
            deleteProtectedAlertDisk = disk
            return
        }
        deleteProtectedAlertDisk = nil
        deletingDisk = disk
        deleting = true
        error = nil
    }

    func dismissDeleteProtectedAlert() {
        deleteProtectedAlertDisk = nil
    }

    func askRename(_ disk: String) {
        guard !cloning, !naming, !renaming, !deleting else { return }
        guard let machine = machines.first(where: { $0.disk == disk }) else { return }
        renamingDisk = disk
        renaming = true
        draftName = machine.name
        error = nil
    }

    func createNamed() {
        let typed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty { return }
        if let validationError = validateCandidateName(typed, excludingDisk: renaming ? renamingDisk : nil) {
            error = validationError
            return
        }
        if renaming {
            rename(to: typed)
        } else {
            create(name: typed)
        }
    }

    private func rename(to name: String) {
        guard let disk = renamingDisk, !cloning else { return }
        if let current = machines.first(where: { $0.disk == disk }), current.name == name {
            renaming = false
            renamingDisk = nil
            error = nil
            return
        }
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
        let vmDir = URL(fileURLWithPath: disk).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: vmDir.path) else {
            return disk
        }
        let idURL = vmDir.appendingPathComponent("id")
        if let raw = try? String(contentsOf: idURL, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               trimmed.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }) {
                return trimmed
            }
        }
        return Worker.status(disk: URL(fileURLWithPath: disk)).key ?? disk
    }

    private func release(_ disk: String, completion: (() -> Void)? = nil) {
        let key = sessionKey(for: disk)
        sessionStateCancellables.removeValue(forKey: key)
        sideTabsByMachine.removeValue(forKey: key)?.disconnectAll()
        guard let session = sessions.removeValue(forKey: key) else {
            completion?()
            return
        }
        session.releaseScreen()
        session.stop(completion: completion)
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
        let deleteProtected = draftDeleteProtected
        DispatchQueue.global(qos: .userInitiated).async {
            self.create(
                name: name,
                dir: dir,
                cpu: hardware.cpu,
                memoryGB: hardware.memoryGB,
                diskGB: diskGB,
                autoStart: autoStart,
                deleteProtected: deleteProtected
            )
        }
    }

    private func create(
        name: String?,
        dir: URL,
        cpu: Int,
        memoryGB: Int,
        diskGB: Int,
        autoStart: Bool,
        deleteProtected: Bool
    ) {
        let result = Worker.cloneMachine(dir: dir, name: name)
        if case .success(let disk) = result {
            let diskURL = URL(fileURLWithPath: disk)
            if cpu != GuestHardware.defaultCPU || memoryGB != GuestHardware.defaultMemoryGB {
                _ = Worker.hardware(disk: diskURL, cpu: cpu, memoryGB: memoryGB)
            }
            if diskGB > Self.defaultMinDiskGB {
                _ = Worker.resizeDisk(disk: diskURL, gb: diskGB)
            }
            if deleteProtected {
                _ = Worker.setDeleteProtected(disk: diskURL, protected: true)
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
            Machine(
                name: item.name,
                disk: item.disk,
                key: item.key ?? item.disk,
                deleteProtected: item.deleteProtected ?? false
            )
        }
        let liveKeys = Set(found.map(\.key))
        if machines != found {
            machines = found
        }
        let prunedPins = pinnedMachineKeys.intersection(liveKeys)
        if prunedPins != pinnedMachineKeys {
            pinnedMachineKeys = prunedPins
            Self.savePinnedMachineKeys(prunedPins)
        }
        for key in sessions.keys.filter({ !liveKeys.contains($0) }) {
            sessions[key]?.stop()
            sessions.removeValue(forKey: key)
            sessionStateCancellables.removeValue(forKey: key)
        }
        for key in sideTabsByMachine.keys.filter({ !liveKeys.contains($0) }) {
            sideTabsByMachine[key]?.disconnectAll()
            sideTabsByMachine.removeValue(forKey: key)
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

    private func bindGuestCallbacks(_ guest: GuestSession, key: String) {
        guest.onStopOrPause = { [weak self] isPaused in
            self?.sideTabsByMachine[key]?.stopAllForGuestHalt(paused: isPaused)
        }
        sessionStateCancellables[key] = Publishers.MergeMany(
            guest.$stopped.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            guest.$paused.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            guest.$starting.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            guest.$pausing.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            guest.$stopping.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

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
        sideTabs(for: disk).ensureTerminalSession()
    }

    var hasRunningMachinesToPause: Bool {
        sessions.values.contains(where: \.needsPauseOnQuit)
    }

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

    private func deleteProtectionRejection(for disk: String, dir: URL) -> String? {
        guard isDeleteProtected(disk) else { return nil }
        if case .failure(let message) = Worker.deleteMachine(dir: dir, disk: disk) {
            return message
        }
        return nil
    }

    private func finishDeleteResult(_ result: ClonedDisk) -> String? {
        refresh()
        switch result {
        case .success:
            return nil
        case .failure(let message):
            return message
        }
    }

    func removeHeadless(_ disk: String) -> String? {
        let dir = SupportDir.url
        if let err = deleteProtectionRejection(for: disk, dir: dir) {
            return err
        }
        release(disk)
        return finishDeleteResult(Worker.deleteMachine(dir: dir, disk: disk))
    }

    func removeHeadless(_ disk: String, completion: @escaping (String?) -> Void) {
        let dir = SupportDir.url
        if let err = deleteProtectionRejection(for: disk, dir: dir) {
            completion(err)
            return
        }
        release(disk) {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Worker.deleteMachine(dir: dir, disk: disk)
                DispatchQueue.main.async {
                    completion(self.finishDeleteResult(result))
                }
            }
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
    var replyToTerminate: ((NSApplication, Bool) -> Void)?
    var terminationTimeout: TimeInterval = 60

    @MainActor
    func bind(_ model: LibraryModel) {
        AppSettingsWindowController.shared.bind(model)
        if library !== model {
            library = model
            controlServer?.stop()
            if ProcessInfo.processInfo.environment["VMM_DISABLE_CONTROL_SERVER"] != "1" {
                controlServer = ControlServer(library: model)
            }
        }
    }

    @MainActor
    @objc func showSettingsWindow(_ sender: Any?) {
        _ = AppSettingsWindowController.shared.show(library: library)
    }

    @MainActor
    @objc func showPreferencesWindow(_ sender: Any?) {
        _ = AppSettingsWindowController.shared.show(library: library)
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
    static func closeQuickStart() {
        for window in NSApp.windows where isQuickStart(window) && window.isVisible { window.close() }
    }

    static func isMain(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id == "main"
            || id.hasPrefix("main-")
            || window.title == "Virtual Machine Manager"
            || window.title == "Set Up Debian 13"
            || window.title == "Welcome"
    }

    static func isQuickStart(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id == "quick-start"
            || id.hasPrefix("quick-start-")
            || window.title == "Quick Start"
    }

    static func isSettings(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id == "vmm-settings" || window.title == "Settings"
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
    }

    static func prepareSplashFrame(_ window: NSWindow, recenter: Bool = true) {
        window.title = "Set Up Debian 13"
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        window.styleMask.remove([.resizable, .fullSizeContentView])
        window.toolbar = nil
        window.isRestorable = false
        window.contentView?.layoutSubtreeIfNeeded()
        let height = max(window.contentView?.fittingSize.height ?? 0, 260)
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
            let screen = WindowMetrics.visibleFrame(for: window)
            var frame = NSRect(
                x: round(window.frame.midX - frameSize.width / 2),
                y: round(window.frame.maxY - frameSize.height),
                width: frameSize.width,
                height: frameSize.height
            )
            if frame.minY < screen.minY { frame.origin.y = screen.minY }
            if frame.maxY > screen.maxY { frame.origin.y = screen.maxY - frameSize.height }
            window.setFrame(frame, display: window.isVisible)
        }
    }

    /// Enforces transparent full-size unified titlebar chrome so AppKit/SwiftUI never draws an opaque
    /// `NSTitlebarBackgroundView` over the custom 50pt workspace top bar or leaves `contentView` clipped below it.
    static func applyLibraryChrome(_ window: NSWindow) {
        if window.title != "Virtual Machine Manager" {
            window.title = "Virtual Machine Manager"
        }
        if !window.styleMask.contains(.resizable) || !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert([.resizable, .fullSizeContentView])
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.tabbingMode != .disallowed {
            window.tabbingMode = .disallowed
        }
        if window.isRestorable {
            window.isRestorable = false
        }
        if window.toolbar == nil {
            let emptyToolbar = NSToolbar(identifier: "VMMStationaryWindowToolbar")
            emptyToolbar.showsBaselineSeparator = false
            emptyToolbar.allowsUserCustomization = false
            emptyToolbar.autosavesConfiguration = false
            emptyToolbar.displayMode = .iconOnly
            if #available(macOS 15.0, *) {
                emptyToolbar.allowsDisplayModeCustomization = false
            }
            window.toolbar = emptyToolbar
        }
        if window.toolbar?.showsBaselineSeparator != false {
            window.toolbar?.showsBaselineSeparator = false
        }
        lockIconOnlyToolbar(window)
        syncFullSizeContentViewFrame(window)
    }

    /// Enforces transparent full-size unified titlebar chrome on the 2-column App `Settings` (`⌘,`) window.
    static func applySettingsChrome(_ window: NSWindow) {
        guard window.styleMask.contains(.titled) else { return }
        if window.title != "Settings" {
            window.title = "Settings"
        }
        if !window.styleMask.contains(.resizable) || !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert([.resizable, .fullSizeContentView])
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.tabbingMode != .disallowed {
            window.tabbingMode = .disallowed
        }
        if window.isRestorable {
            window.isRestorable = false
        }
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        if window.toolbar == nil {
            let emptyToolbar = NSToolbar(identifier: "VMMSettingsWindowToolbar")
            emptyToolbar.showsBaselineSeparator = false
            emptyToolbar.allowsUserCustomization = false
            emptyToolbar.autosavesConfiguration = false
            emptyToolbar.displayMode = .iconOnly
            if #available(macOS 15.0, *) {
                emptyToolbar.allowsDisplayModeCustomization = false
            }
            window.toolbar = emptyToolbar
        }
        if window.toolbar?.showsBaselineSeparator != false {
            window.toolbar?.showsBaselineSeparator = false
        }
        let minSize = NSSize(width: 560, height: 420)
        if window.contentMinSize != minSize {
            window.contentMinSize = minSize
        }
        let curContent = window.contentRect(forFrameRect: window.frame).size
        if curContent.width < minSize.width || curContent.height < minSize.height {
            window.setContentSize(NSSize(
                width: max(curContent.width, 600),
                height: max(curContent.height, 468)
            ))
        }
        let unbounded = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        if window.contentMaxSize.width < 10_000 || window.contentMaxSize.height < 10_000 {
            window.contentMaxSize = unbounded
        }
        if window.maxSize.width < 10_000 || window.maxSize.height < 10_000 {
            window.maxSize = unbounded
        }
        if window.collectionBehavior.contains(.fullScreenNone)
            || window.collectionBehavior.contains(.fullScreenAuxiliary)
            || !window.collectionBehavior.contains(.fullScreenPrimary) {
            var behavior = window.collectionBehavior
            behavior.remove(.fullScreenNone)
            behavior.remove(.fullScreenAuxiliary)
            behavior.insert(.fullScreenPrimary)
            window.collectionBehavior = behavior
        }
        lockIconOnlyToolbar(window)
        syncFullSizeContentViewFrame(window)
        if let zoom = window.standardWindowButton(.zoomButton) {
            if zoom.isHidden { zoom.isHidden = false }
            if zoom.alphaValue < 1.0 { zoom.alphaValue = 1.0 }
            if !zoom.isEnabled { zoom.isEnabled = true }
        }
    }

    static func syncFullSizeContentViewFrame(_ window: NSWindow) {
        guard window.styleMask.contains(.fullSizeContentView),
              !window.styleMask.contains(.fullScreen),
              let contentView = window.contentView,
              let container = contentView.superview else { return }
        if !contentView.autoresizingMask.contains([.width, .height]) {
            contentView.autoresizingMask.insert([.width, .height])
        }
        if contentView.frame != container.bounds {
            contentView.frame = container.bounds
            contentView.needsLayout = true
        }
    }

    static func prepareLibraryFrame(_ window: NSWindow, fillScreen: Bool = false) {
        applyLibraryChrome(window)
        let minSize = NSSize(width: WindowMetrics.libraryMin.width, height: WindowMetrics.libraryMin.height)
        if window.contentMinSize != minSize {
            window.contentMinSize = minSize
        }
        let screen = WindowMetrics.visibleFrame(for: window)
        let minW = min(WindowMetrics.libraryMin.width, screen.width)
        let minH = min(WindowMetrics.libraryMin.height, screen.height)
        let tooSmall = window.frame.width < minW || window.frame.height < minH
        if (fillScreen && window.attachedSheet == nil) || tooSmall {
            if window.frame != screen {
                window.setFrame(screen, display: window.isVisible)
            }
        }
        syncFullSizeContentViewFrame(window)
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

