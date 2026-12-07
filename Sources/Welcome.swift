import SwiftUI
import AppKit

extension Notification.Name {
    static let libraryDidChange = Notification.Name("LibraryDidChange")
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
            if let disk = selected {
                detailSlot.select(session(for: disk))
                detailSideTabsSlot.select(sideTabs(for: disk))
            } else {
                detailSlot.select(GuestSession())
                detailSideTabsSlot.select(MachineSideTabs(openDefaultTab: false))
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
    @Published var draftName = "My Debian"
    /// Disk being renamed or deleted. The folder under machines/ moves or goes away.
    private var renamingDisk: String?
    fileprivate var deletingDisk: String?
    @Published var snapshotReady = SupportDir.goldenReady
    /// The wizard asked to open the main window. That window may not exist yet, so the notification can be missed.
    private static var pendingFirstName = false
    static var hasPendingFirstName: Bool { pendingFirstName }
    /// Running clones. The detail view is one machine; this keeps the others alive.
    private var sessions: [String: GuestSession] = [:]
    private var sideTabsByMachine: [String: MachineSideTabs] = [:]
    private var libraryObserver: NSObjectProtocol?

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

    /// A machine is not created until the name is chosen. The + button uses this same popup.
    func askName() {
        guard !cloning, !naming, !renaming, !deleting, snapshotReady else { return }
        naming = true
        draftName = Worker.suggestName()
        error = nil
    }

    /// The + button asks for a name, the same popup as the first machine.
    func cloneNew() {
        guard !cloning, !renaming, !deleting, snapshotReady else { return }
        askName()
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
        release(disk)
        let dir = SupportDir.url
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Worker.deleteMachine(dir: dir, disk: disk)
            DispatchQueue.main.async {
                self.cloning = false
                switch result {
                case .success:
                    self.deleting = false
                    self.deletingDisk = nil
                    self.refresh()
                case .failure(let message):
                    self.error = message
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
    private func release(_ disk: String) {
        let key = sessionKey(for: disk)
        windowSlots.removeValue(forKey: key)
        windowSideTabsSlots.removeValue(forKey: key)
        sideTabsByMachine.removeValue(forKey: key)?.disconnectAll()
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.releaseScreen()
        session.stop()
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
        DispatchQueue.global(qos: .userInitiated).async {
            self.create(name: name, dir: dir)
        }
    }

    private func create(name: String?, dir: URL) {
        let result = Worker.cloneMachine(dir: dir, name: name)
        DispatchQueue.main.async {
            self.cloning = false
            switch result {
            case .success(let disk):
                self.naming = false
                self.refresh()
                self.selected = disk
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
        if selected == nil || !found.contains(where: { $0.disk == selected }) {
            selected = found.first?.disk
        } else if let disk = selected {
            detailSlot.select(session(for: disk))
            detailSideTabsSlot.select(sideTabs(for: disk))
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
        if let newTab = tabs.activeTab, newTab.tool == .newTab {
            return tabs.replaceTab(newTab.id, with: .shell).shellSlot!.session
        }
        return tabs.addTab(.shell).shellSlot!.session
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
}

/// Defers app termination while running virtual machines save their paused state to disk.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var library: LibraryModel?
    private var terminating = false
    /// Test hook so `applicationShouldTerminate` can be verified without exiting the test process.
    var replyToTerminate: ((NSApplication, Bool) -> Void)?
    var terminationTimeout: TimeInterval = 60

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
            || window.title == "Quick start"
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
            if item.toolTip == "Hide Right Panel" || item.toolTip == "Show Right Panel" {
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
        window.titleVisibility = .visible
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
        window.title = "Quick start"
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
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var panel = MachineSidePanelState()
    @State private var windowWidth: CGFloat = WindowMetrics.library.width

    init(library: LibraryModel, wizard: Wizard = Wizard()) {
        self.library = library
        self.wizard = wizard
    }

    private var showsLibrary: Bool { library.snapshotReady || !library.machines.isEmpty }

    var body: some View {
        Group {
            if showsLibrary {
                librarySplit
            } else {
                splash
            }
        }
        .background(MainWindowChrome(splash: !showsLibrary))
        .sheet(isPresented: Binding(get: { library.naming || library.renaming }, set: { shown in
            if !shown { library.cancelName() }
        })) {
            NameMachine(library: library)
        }
        .sheet(isPresented: Binding(get: { library.deleting }, set: { shown in
            if !shown { library.cancelDelete() }
        })) {
            DeleteMachine(library: library)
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
            if showsLibrary {
                columnVisibility = .all
            }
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
            if shown {
                columnVisibility = .all
                if !wizard.isActive {
                    AppWindow.closeQuickStart()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.appear()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidChange)) { note in
            guard let disk = note.object as? String else { return }
            if disk == "prepare" || disk == "name" {
                columnVisibility = .all
            }
            if (library.snapshotReady || !library.machines.isEmpty) && !wizard.isActive {
                AppWindow.closeQuickStart()
            }
        }
    }

    private static let appIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let image = NSImage(contentsOfFile: "Resources/AppIcon.icns") {
            return image
        }
        return nil
    }()

    /// Same splash as master. Quick start is how a first snapshot is made.
    private var splash: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            if let icon = Self.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 76, height: 76)
            } else {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.blue.gradient))
            }
            Text("Welcome")
                .font(.title2.weight(.semibold))
                .padding(.top, 16)
            Button(action: openQuickStart) {
                VStack(spacing: 2) {
                    Text("Quick start")
                        .font(.body.weight(.semibold))
                    Text("Download Debian 13 for this Mac.")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 22)
            Spacer(minLength: 28)
        }
        .padding(.horizontal, 36)
        .frame(width: WindowMetrics.splashWidth)
    }

    private var inspectorPresented: Binding<Bool> {
        Binding(
            get: { panel.isPresented && library.selected != nil },
            set: {
                guard !WindowWidthObserver.isSettlingInspector else { return }
                panel.isPresented = $0
            }
        )
    }

    private var maxInspectorWidth: CGFloat {
        guard windowWidth > 1 else { return MachineSidePanelState.maxWidth }
        let sidebarReserve: CGFloat = columnVisibility == .detailOnly ? 0 : 240
        let available = windowWidth - sidebarReserve - MachineSidePanelState.minMainWidth
        return min(MachineSidePanelState.maxWidth, max(MachineSidePanelState.minWidth, available))
    }

    private var librarySplit: some View {
        let maxInspector = maxInspectorWidth
        return NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $library.selected) {
                ForEach(library.machines) { machine in
                    SidebarMachineRow(name: machine.name, session: library.session(for: machine.disk))
                        .tag(machine.disk)
                        .contextMenu {
                            Button("Open in New Window") { openMachine(machine.key) }
                            Button("Rename…") { library.askRename(machine.disk) }
                            Divider()
                            Button("Delete…", role: .destructive) { library.askDelete(machine.disk) }
                        }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { openMachine(machine.key) })
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
            .toolbar {
                // Keep sidebar rows below the traffic lights.
                ToolbarItem(placement: .navigation) { EmptyView() }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        library.cloneNew()
                    } label: {
                        Label("New virtual machine", systemImage: "plus")
                    }
                    .help("New virtual machine")
                    .disabled(library.cloning || library.naming || library.renaming || library.deleting || !library.snapshotReady)
                }
            }
        } detail: {
            LibraryDetail(library: library, panel: $panel, openMachine: openMachine)
                .frame(minWidth: MachineSidePanelState.minMainWidth)
                .navigationTitle("Virtual Machine Manager")
        }
        .inspector(isPresented: inspectorPresented) {
            LibraryInspector(
                library: library,
                guestSlot: library.detailSlot,
                tabsSlot: library.detailSideTabsSlot,
                panel: $panel
            )
            .inspectorColumnWidth(
                min: MachineSidePanelState.minWidth,
                ideal: min(MachineSidePanelState.defaultWidth, maxInspector),
                max: maxInspector
            )
        }
        .background(WindowWidthObserver(inspectorPresented: inspectorPresented.wrappedValue) { windowWidth = $0 })
        .frame(minWidth: WindowMetrics.libraryMin.width, idealWidth: WindowMetrics.library.width, maxWidth: .infinity, minHeight: WindowMetrics.libraryMin.height, idealHeight: WindowMetrics.library.height, maxHeight: .infinity)
    }

    /// The guest window is keyed by the stable machine id, not the folder. Rename moves the folder and must not open a second window.
    private func openMachine(_ key: String) {
        guard let machine = library.machines.first(where: { $0.key == key }) else { return }
        // Let go of the guest view before the other window embeds it. Two panes cannot share that view.
        library.session(for: machine.disk).inDedicatedWindow = true
        openWindow(id: "machine", value: key)
    }

    private func openQuickStart() {
        openWindow(id: "quick-start")
        DispatchQueue.main.async {
            dismissWindow(id: "main")
            AppWindow.closeMain()
        }
    }
}

private struct SidebarMachineRow: View {
    let name: String
    @ObservedObject var session: GuestSession

    private var indicatorColor: Color {
        if !session.stopped && !session.paused && !session.pausing && !session.starting && !session.stopping {
            return .green
        }
        if session.paused || session.pausing || session.starting {
            return .orange
        }
        return .secondary.opacity(0.32)
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 7, height: 7)
            Text(name)
                .lineLimit(1)
        }
    }
}

private struct LibraryDetail: View {
    @ObservedObject var library: LibraryModel
    @Binding var panel: MachineSidePanelState
    let openMachine: (String) -> Void

    var body: some View {
        Group {
            if let disk = library.selected {
                Install(
                    disk: disk,
                    machineName: library.machines.first(where: { $0.disk == disk })?.name,
                    slot: library.detailSlot,
                    tabsSlot: library.detailSideTabsSlot,
                    panel: $panel,
                    onDelete: { library.askDelete(disk) },
                    deleteDisabled: library.cloning || library.naming || library.renaming || library.deleting,
                    onOpen: {
                        if let key = library.machines.first(where: { $0.disk == disk })?.key {
                            openMachine(key)
                        }
                    }
                )
            } else if library.cloning {
                // Creating the next machine. An empty library is not this; the last delete already finished.
                ProgressView()
            } else {
                Color.clear
            }
        }
    }
}

private struct LibraryInspector: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var guestSlot: GuestSlot
    @ObservedObject var tabsSlot: SideTabsSlot
    @Binding var panel: MachineSidePanelState

    private var guest: GuestSession { guestSlot.session }
    private var isGuestRunning: Bool { !guest.stopped && !guest.paused && !guest.pausing && !guest.starting && !guest.stopping }

    var body: some View {
        if let disk = library.selected {
            MachineSidePanel(
                disk: disk,
                running: isGuestRunning,
                paused: guest.paused || guest.pausing,
                transitioning: guest.starting || guest.stopping,
                ip: guest.ip,
                sshReady: guest.sshReady,
                tabsSlot: tabsSlot,
                panel: $panel
            )
        } else {
            Color.clear
        }
    }
}

/// Create copies the snapshot under this name. The + button uses this same popup.
private struct NameMachine: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(library.renaming ? "Rename this virtual machine" : "Name this virtual machine")
                .font(.headline)
            TextField("Name", text: $library.draftName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { library.createNamed() }
            if let error = library.error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    library.cancelName()
                }
                Button(library.renaming ? "Rename" : "Create") { library.createNamed() }
                    .buttonStyle(.borderedProminent)
                    .disabled(library.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || library.cloning)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }
}

/// Delete removes the machine folder. The confirm is required; Cancel leaves the guest running.
private struct DeleteMachine: View {
    @ObservedObject var library: LibraryModel

    private var name: String {
        let target = library.deletingDisk ?? library.selected
        return library.machines.first { $0.disk == target }?.name ?? "this virtual machine"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete this virtual machine?")
                .font(.headline)
            Text("\(name) will be removed. This cannot be undone.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = library.error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    library.cancelDelete()
                }
                .keyboardShortcut(.cancelAction)
                Button("Delete") { library.confirmDelete() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(library.cloning)
            }
        }
        .padding(20)
        .frame(width: 320)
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
