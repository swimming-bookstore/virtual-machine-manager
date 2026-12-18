import SwiftUI
import Combine
import AppKit

// MARK: - Primary Welcome / Unified First-Run Setup & Workspace Window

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
        let initialKey: String? = library.reopenAsNewTab ? nil : (
            library.selected.flatMap { disk in
                library.machines.first(where: { $0.disk == disk })?.key
            } ?? library.machines.first?.key
        )
        _windowTabs = StateObject(wrappedValue: BrowserWindowTabs(
            isPrimary: true,
            initialMachineKey: initialKey,
            guestSlot: library.detailSlot,
            sideTabsSlot: library.detailSideTabsSlot
        ))
    }

    private var showsLibrary: Bool { library.snapshotReady || !library.machines.isEmpty }
    private var setupInProgress: Bool {
        wizard.phase != .idle || wizard.cancelled || wizard.error != nil
    }

    var body: some View {
        Group {
            if showsLibrary {
                BrowserWindowContent(
                    library: library,
                    windowTabs: windowTabs,
                    panel: $panel
                )
            } else {
                firstRunSetupView
            }
        }
        .background(MainWindowChrome(splash: !showsLibrary, fitTrigger: setupInProgress ? wizard.visibleSteps.count + (wizard.downloading ? 10 : 0) + (wizard.machine != nil ? 100 : 0) : 0))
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
        .onChange(of: wizard.finishedToLibrary) { _, finished in
            if finished {
                wizard.presentLibraryAndCloseWizard()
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

    /// Single-window First-Run Debian 13 Setup (`docs/ui-spec.md` §3.1):
    /// shows `Set Up` upfront and transitions smoothly in-place to the step checklist.
    @ViewBuilder
    private var firstRunSetupView: some View {
        if setupInProgress {
            QuickStartChecklistView(wizard: wizard, compactWindow: true)
        } else {
            VStack(spacing: 0) {
                Spacer(minLength: 24)
                Image(nsImage: Self.appIcon ?? NSImage())
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 84, height: 84)
                Text("Set Up Debian 13")
                    .font(.system(size: 19, weight: .semibold))
                    .padding(.top, 16)
                Text("Download Debian 13 for this Mac · About 10 minutes")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                Button(action: { wizard.start() }) {
                    Text("Set Up")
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
    }
}

// MARK: - Fuzzy Subsequence Search & Per-Window Workspace Selection State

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

/// Fuzzy subsequence matching for the Left Sidebar `Search` field.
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

    func highlighted(_ text: String, fontSize: CGFloat = 12.5, selected: Bool = false) -> AttributedString {
        var result = AttributedString()
        for (idx, ch) in text.enumerated() {
            var part = AttributedString(String(ch))
            if matchedIndices.contains(idx) {
                part.foregroundColor = .accentColor
                part.font = .system(size: fontSize, weight: .semibold)
            } else if selected {
                part.font = .system(size: fontSize, weight: .semibold)
            }
            result.append(part)
        }
        return result
    }
}

/// Per-window active VM selection state (supports independent multi-window VM selection and preserves existing model contracts).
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

    func selectMachine(key: String) {
        let tab = BrowserTab(id: activeTabID, kind: .machine(key: key))
        tabs = [tab]
        activeTabID = tab.id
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

    func selectTab(at index: Int) {
        guard !tabs.isEmpty else { return }
        if index < 0 {
            activeTabID = tabs[tabs.count - 1].id
        } else if tabs.indices.contains(index) {
            activeTabID = tabs[index].id
        }
    }

    func openNewTab() {
        let tab = BrowserTab(kind: .newTab)
        tabs.append(tab)
        activeTabID = tab.id
    }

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

    func cancelCreateMachine() {
        for idx in tabs.indices where tabs[idx].kind == .createMachine {
            tabs[idx].kind = .newTab
        }
    }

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
            } else if !library.reopenAsNewTab, let firstMachine = library.machines.first {
                let tab = BrowserTab(kind: .machine(key: firstMachine.key))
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
        } else if updateLibrarySelection && library.selected != nil {
            library.selected = nil
        }
    }
}

// MARK: - Full-Width 50pt Stationary Top Bar + 3-Pane Workspace Window

struct BrowserWindowContent: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var library: LibraryModel
    @ObservedObject var windowTabs: BrowserWindowTabs
    @ObservedObject private var guestSlot: GuestSlot
    @Binding var panel: MachineSidePanelState

    @State private var sidebarOpen: Bool = true
    @State private var searchQuery: String = ""
    @FocusState private var searchFocused: Bool
    @State private var windowWidth: CGFloat = WindowMetrics.library.width
    @State private var hostWindow: NSWindow?
    @State private var isFullScreen: Bool = false
    @State private var trafficLightInset: CGFloat = 96
    @State private var stoppingSidebarMachine: Machine?

    init(library: LibraryModel, windowTabs: BrowserWindowTabs, panel: Binding<MachineSidePanelState>) {
        self.library = library
        self.windowTabs = windowTabs
        self.guestSlot = windowTabs.guestSlot
        self._panel = panel
    }

    private var guest: GuestSession { guestSlot.session }

    private var activeMachine: Machine? {
        if let key = windowTabs.activeMachineKey,
           let match = library.machines.first(where: { $0.key == key }) {
            return match
        }
        return library.machines.first
    }

    private var handlesKeyShortcuts: Bool {
        if let win = hostWindow {
            if win.isKeyWindow { return true }
            if let keyWin = NSApp.keyWindow, AppWindow.isMain(keyWin) {
                return keyWin === win
            }
            return windowTabs.isPrimary
        }
        return windowTabs.isPrimary
    }

    private var sidebarWidth: CGFloat { sidebarOpen ? 216 : 0 }

    private var detailContainerWidth: CGFloat {
        max(360, windowWidth - sidebarWidth)
    }

    private var resolvedInspectorWidth: CGFloat {
        panel.clampedWidth(for: detailContainerWidth)
    }

    private var deletingName: String {
        let target = library.deletingDisk ?? library.selected
        return library.machines.first { $0.disk == target }?.name ?? "this virtual machine"
    }

    private var protectedAlertMachine: Machine? {
        guard let disk = library.deleteProtectedAlertDisk else { return nil }
        return library.machines.first { $0.disk == disk }
    }

    private var isOwnedByAnotherWindow: Bool {
        guard let machine = activeMachine else { return false }
        let session = library.session(for: machine.disk)
        if session.inDedicatedWindow { return true }
        if let ownerWin = session.activePane?.window,
           let hostWindow,
           ownerWin !== hostWindow,
           ownerWin.isVisible {
            return true
        }
        return false
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarOpen {
                WorkspaceLeftSidebar(
                    library: library,
                    activeMachineKey: activeMachine?.key,
                    isFullScreen: isFullScreen,
                    trafficLightInset: trafficLightInset,
                    searchQuery: $searchQuery,
                    searchFocused: $searchFocused,
                    onToggleSidebar: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            sidebarOpen.toggle()
                        }
                    },
                    onSelectMachine: { key in
                        selectMachine(key: key)
                    },
                    onOpenInNewWindow: { key in
                        openMachineInNewWindow(key: key)
                    }
                )
                .frame(width: 216)
                Divider()
            }

            VStack(spacing: 0) {
                topBar
                    .zIndex(1)
                Divider()
                    .zIndex(1)
                HStack(spacing: 0) {
                    centerCanvas
                        .frame(minWidth: MachineSidePanelState.minMainWidth, maxWidth: .infinity, maxHeight: .infinity)

                    if panel.isPresented, let machine = activeMachine {
                        Divider()
                        BrowserInspector(
                            disk: machine.disk,
                            guestSlot: windowTabs.guestSlot,
                            tabsSlot: windowTabs.sideTabsSlot,
                            panel: $panel
                        )
                        .frame(width: resolvedInspectorWidth)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowWidthObserver(inspectorPresented: panel.isPresented) { windowWidth = $0 })
        .background(BrowserWindowRefObserver(
            onWindow: { win in
                hostWindow = win
                isFullScreen = win?.styleMask.contains(.fullScreen) ?? false
            },
            onFullScreenChange: { full in
                isFullScreen = full
            },
            onTrafficLightInset: { inset in
                if abs(trafficLightInset - inset) > 0.5 {
                    trafficLightInset = inset
                }
            }
        ))
        .frame(
            minWidth: WindowMetrics.libraryMin.width,
            idealWidth: WindowMetrics.library.width,
            maxWidth: .infinity,
            minHeight: WindowMetrics.libraryMin.height,
            idealHeight: WindowMetrics.library.height,
            maxHeight: .infinity
        )
        .sheet(isPresented: Binding(
            get: { library.naming && handlesKeyShortcuts },
            set: { shown in if !shown { library.cancelName() } }
        )) {
            CreateMachineSheet(library: library)
        }
        .sheet(isPresented: Binding(
            get: { library.renaming && handlesKeyShortcuts },
            set: { shown in if !shown { library.cancelName() } }
        )) {
            NameMachine(library: library)
        }
        .alert(
            "Delete “\(deletingName)”?",
            isPresented: Binding(
                get: { library.deleting && !library.cloning && handlesKeyShortcuts },
                set: { shown in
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
            "“\(protectedAlertMachine?.name ?? "This Virtual Machine")” Is Protected",
            isPresented: Binding(
                get: { library.deleteProtectedAlertDisk != nil && handlesKeyShortcuts },
                set: { shown in
                    if !shown { library.dismissDeleteProtectedAlert() }
                }
            )
        ) {
            Button("Cancel", role: .cancel) { library.dismissDeleteProtectedAlert() }
            Button("Open Settings") {
                if let machine = protectedAlertMachine {
                    library.dismissDeleteProtectedAlert()
                    selectMachine(key: machine.key)
                    windowTabs.sideTabsSlot.session.selectTool(.settings)
                    if !panel.isPresented {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            panel.isPresented = true
                        }
                    }
                } else {
                    library.dismissDeleteProtectedAlert()
                }
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text("Turn off Delete Protection in Settings to delete this virtual machine.")
        }
        .alert(
            "Couldn’t Delete Virtual Machine",
            isPresented: Binding(
                get: { library.deleteError != nil && handlesKeyShortcuts },
                set: { if !$0 { library.deleteError = nil } }
            ),
            presenting: library.deleteError
        ) { _ in
            Button("OK", role: .cancel) { library.deleteError = nil }
        } message: { message in
            Text(message)
        }
        .alert(
            "Stop “\(stoppingSidebarMachine?.name ?? "this virtual machine")”?",
            isPresented: Binding(
                get: { stoppingSidebarMachine != nil && handlesKeyShortcuts },
                set: { if !$0 { stoppingSidebarMachine = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { stoppingSidebarMachine = nil }
            Button("Stop", role: .destructive) {
                if let target = stoppingSidebarMachine {
                    stoppingSidebarMachine = nil
                    library.session(for: target.disk).halt()
                }
            }
        } message: {
            Text("The virtual machine will be powered off immediately. Unsaved work in the guest may be lost.")
        }
        .onAppear {
            if windowTabs.activeMachineKey == nil {
                if let selectedDisk = library.selected,
                   let match = library.machines.first(where: { $0.disk == selectedDisk }) {
                    windowTabs.selectMachine(key: match.key)
                } else if let first = library.machines.first {
                    windowTabs.selectMachine(key: first.key)
                }
            }
            library.reopenAsNewTab = false
            windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            if handlesKeyShortcuts {
                library.sidebarShown = sidebarOpen
                library.inspectorShown = panel.isPresented && activeMachine != nil
            }
        }
        .onDisappear {
            library.unregisterBrowserWindow(windowTabs.windowID)
        }
        .onChange(of: library.machines) { _, machines in
            if handlesKeyShortcuts,
               let sel = library.selected,
               let match = machines.first(where: { $0.disk == sel }) {
                if windowTabs.activeMachineKey != match.key {
                    windowTabs.selectMachine(key: match.key)
                }
                windowTabs.sync(with: library, updateLibrarySelection: false)
            } else if windowTabs.activeMachineKey == nil, let first = machines.first {
                windowTabs.selectMachine(key: first.key)
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
            } else {
                windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts && library.selected == nil)
            }
        }
        .onChange(of: library.selected) { _, nextDisk in
            guard handlesKeyShortcuts, let nextDisk,
                  let machine = library.machines.first(where: { $0.disk == nextDisk }),
                  windowTabs.activeMachineKey != machine.key else { return }
            windowTabs.selectMachine(key: machine.key)
            windowTabs.sync(with: library, updateLibrarySelection: false)
        }
        .onChange(of: sidebarOpen) { _, open in
            if handlesKeyShortcuts { library.sidebarShown = open }
        }
        .onChange(of: panel.isPresented) { _, shown in
            if handlesKeyShortcuts { library.inspectorShown = shown && activeMachine != nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmToggleSidebar)) { _ in
            guard handlesKeyShortcuts else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                sidebarOpen.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmFocusSearch)) { _ in
            guard handlesKeyShortcuts else { return }
            if !sidebarOpen {
                withAnimation(.easeInOut(duration: 0.18)) { sidebarOpen = true }
            }
            DispatchQueue.main.async { searchFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmToggleInspector)) { _ in
            guard handlesKeyShortcuts, activeMachine != nil else { return }
            toggleInspector()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectInspectorTool)) { note in
            guard handlesKeyShortcuts, activeMachine != nil,
                  let raw = note.object as? String,
                  let tool = MachineSideTool(rawValue: raw),
                  VMMPluginsBridge.isToolInstalledGlobally(tool) else { return }
            windowTabs.sideTabsSlot.session.selectTool(tool)
            if !panel.isPresented {
                withAnimation(.easeInOut(duration: 0.18)) {
                    panel.isPresented = true
                }
            }
        }
    }

    // MARK: - Full-Width 50pt Stationary Top Bar (0px Right-Control Shift)

    private var showPauseIcon: Bool {
        activeMachine != nil && !guest.stopped && !guest.paused && !guest.starting && !guest.stopping
    }

    private var playPauseDisabled: Bool {
        activeMachine == nil || guest.starting || guest.pausing || guest.stopping
    }

    private var stopDisabled: Bool {
        activeMachine == nil || guest.stopping || (guest.stopped && !guest.paused && !guest.pausing)
    }

    private var topBar: some View {
        ZStack {
            WindowDragHandle()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    if !sidebarOpen {
                        WorkspaceTopCircleButton(
                            systemImage: "sidebar.leading",
                            active: false,
                            disabled: false,
                            help: "Show Sidebar"
                        ) {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                sidebarOpen.toggle()
                            }
                        }
                    }

                    if let machine = activeMachine {
                        HStack(spacing: 6) {
                            Text(machine.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            WorkspaceMachineMoreMenu(
                                machine: machine,
                                session: guest,
                                pinned: library.isPinned(machine.key),
                                onToggleRun: { toggleRunState(for: machine) },
                                onStop: { requestStop(for: machine) },
                                onTogglePin: { library.togglePin(machine.key) },
                                onOpenInNewWindow: { openMachineInNewWindow(key: machine.key) },
                                onRename: { library.askRename(machine.disk) },
                                onDelete: { library.askDelete(machine.disk) }
                            )
                        }
                        .padding(.leading, sidebarOpen ? 0 : 2)
                    }
                }

                Spacer(minLength: 12)

                // Stationary right-anchored controls: [ Play/Pause | Stop ] + [ Inspector ] (0px shift)
                HStack(spacing: 8) {
                    HStack(spacing: 0) {
                        Button {
                            if let machine = activeMachine {
                                toggleRunState(for: machine)
                            }
                        } label: {
                            Image(systemName: showPauseIcon ? "pause.fill" : "play.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(playPauseDisabled ? .tertiary : .primary)
                                .frame(width: 30, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(playPauseDisabled)
                        .help(showPauseIcon ? "Pause" : (activeMachine != nil && guest.paused ? "Resume" : "Start"))
                        .accessibilityLabel(showPauseIcon ? "Pause" : (activeMachine != nil && guest.paused ? "Resume" : "Start"))

                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: 0.5, height: 14)

                        Button {
                            if let machine = activeMachine {
                                requestStop(for: machine)
                            }
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(stopDisabled ? .tertiary : .primary)
                                .frame(width: 30, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(stopDisabled)
                        .help("Stop…")
                        .accessibilityLabel("Stop")
                    }
                    .frame(width: 62, height: 30)
                    .vmmGlassCapsule(interactive: true)

                    WorkspaceTopCircleButton(
                        systemImage: "sidebar.trailing",
                        active: panel.isPresented && activeMachine != nil,
                        disabled: activeMachine == nil,
                        help: panel.isPresented ? "Hide Inspector" : "Show Inspector"
                    ) {
                        toggleInspector()
                    }
                }
            }
            .padding(.leading, sidebarOpen ? 14 : (isFullScreen ? 14 : trafficLightInset))
            .padding(.trailing, 14)
        }
        .frame(height: 50)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Center Guest Canvas

    @ViewBuilder
    private var centerCanvas: some View {
        if let machine = activeMachine {
            Install(
                disk: machine.disk,
                machineName: machine.name,
                ownedByOtherWindow: isOwnedByAnotherWindow,
                isActiveWindow: handlesKeyShortcuts,
                slot: windowTabs.guestSlot,
                tabsSlot: windowTabs.sideTabsSlot,
                onOpen: { focusOtherWindow(for: machine) }
            )
        } else {
            ZStack {
                Color(red: 0.043, green: 0.047, blue: 0.055)
                Button {
                    library.cloneNew()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text("New Virtual Machine")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                }
                .vmmGlassProminentButtonStyle(shape: .capsule)
                .controlSize(.large)
                .disabled(!library.snapshotReady || library.cloning)
            }
        }
    }

    // MARK: - Actions

    private func selectMachine(key: String) {
        windowTabs.selectMachine(key: key)
        windowTabs.sync(with: library, updateLibrarySelection: handlesKeyShortcuts)
        if let machine = library.machines.first(where: { $0.key == key }) {
            library.selected = machine.disk
        }
    }

    private func openMachineInNewWindow(key: String) {
        if let machine = library.machines.first(where: { $0.key == key }) {
            library.session(for: machine.disk).releaseScreen()
        }
        openWindow(id: "browser", value: key)
    }

    private func focusOtherWindow(for machine: Machine) {
        let session = library.session(for: machine.disk)
        if let otherWin = session.activePane?.window, otherWin.isVisible {
            otherWin.makeKeyAndOrderFront(nil)
            return
        }
        session.inDedicatedWindow = false
        session.claimScreen()
    }

    private func toggleRunState(for machine: Machine) {
        let s = library.session(for: machine.disk)
        if s.stopped || s.paused {
            s.bootDisk(machine.disk, pointer: true)
        } else if !s.starting && !s.pausing && !s.stopping {
            s.pauseGuest()
        }
    }

    private func requestStop(for machine: Machine) {
        if activeMachine?.disk != machine.disk {
            let s = library.session(for: machine.disk)
            if !s.stopping && !(s.stopped && !s.paused && !s.pausing) {
                stoppingSidebarMachine = machine
            }
            return
        }
        NotificationCenter.default.post(
            name: .vmmRequestStop,
            object: machine.disk,
            userInfo: ["fromBrowserToolbar": true]
        )
    }

    private func toggleInspector() {
        guard activeMachine != nil else { return }
        if !panel.isPresented && windowTabs.sideTabsSlot.session.selectedTool == .shell {
            windowTabs.sideTabsSlot.session.ensureTerminalSession()
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            panel.toggle()
        }
    }
}

/// Circular 30pt top-bar toggle button (`Toggle Sidebar` on left, `Toggle Inspector` on right).
private struct WorkspaceTopCircleButton: View {
    let systemImage: String
    let active: Bool
    let disabled: Bool
    let help: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? AnyShapeStyle(.tertiary)
                        : (active ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
                )
                .frame(width: 30, height: 30)
                .background {
                    if active && !disabled {
                        Circle()
                            .fill(Color.accentColor)
                            .shadow(color: Color.accentColor.opacity(0.32), radius: 5, y: 1.5)
                    } else {
                        Circle()
                            .fill(hovered && !disabled ? Color.primary.opacity(0.08) : Color.clear)
                            .vmmGlassCircle(interactive: !disabled)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Allows dragging the macOS window from empty space inside the custom 50pt top bar.
private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// Captures enclosing `NSWindow` reference, full-screen transitions, and live traffic-light clearance.
private struct BrowserWindowRefObserver: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void
    var onFullScreenChange: ((Bool) -> Void)? = nil
    var onTrafficLightInset: ((CGFloat) -> Void)? = nil

    func makeNSView(context: Context) -> RefView {
        let view = RefView()
        view.onWindow = onWindow
        view.onFullScreenChange = onFullScreenChange
        view.onTrafficLightInset = onTrafficLightInset
        return view
    }

    func updateNSView(_ nsView: RefView, context: Context) {
        nsView.onWindow = onWindow
        nsView.onFullScreenChange = onFullScreenChange
        nsView.onTrafficLightInset = onTrafficLightInset
        nsView.report()
    }

    final class RefView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        var onFullScreenChange: ((Bool) -> Void)?
        var onTrafficLightInset: ((CGFloat) -> Void)?
        private var enterFS: NSObjectProtocol?
        private var exitFS: NSObjectProtocol?

        deinit {
            if let enterFS { NotificationCenter.default.removeObserver(enterFS) }
            if let exitFS { NotificationCenter.default.removeObserver(exitFS) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let enterFS { NotificationCenter.default.removeObserver(enterFS) }
            if let exitFS { NotificationCenter.default.removeObserver(exitFS) }
            enterFS = nil
            exitFS = nil
            if let window {
                enterFS = NotificationCenter.default.addObserver(
                    forName: NSWindow.willEnterFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.onFullScreenChange?(true)
                }
                exitFS = NotificationCenter.default.addObserver(
                    forName: NSWindow.didExitFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.onFullScreenChange?(false)
                    self?.reportTrafficLightInset()
                }
            }
            report()
        }

        override func layout() {
            super.layout()
            reportTrafficLightInset()
        }

        func report() {
            let win = window
            DispatchQueue.main.async { [weak self] in
                self?.onWindow?(win)
                self?.reportTrafficLightInset()
            }
        }

        private func reportTrafficLightInset() {
            guard let window,
                  !window.styleMask.contains(.fullScreen),
                  let contentView = window.contentView,
                  let zoomButton = window.standardWindowButton(.zoomButton) else {
                return
            }
            let zoomRect = zoomButton.convert(zoomButton.bounds, to: contentView)
            let inset: CGFloat = zoomRect.maxX > 20 ? ceil(zoomRect.maxX) + 14 : 96
            DispatchQueue.main.async { [weak self] in
                self?.onTrafficLightInset?(inset)
            }
        }
    }
}

// MARK: - State-Adaptive Left Sidebar (216pt: Search + Running/Paused 16:10 Previews + Stopped Rows + Footer)

private struct WorkspaceLeftSidebar: View {
    @ObservedObject var library: LibraryModel
    let activeMachineKey: String?
    let isFullScreen: Bool
    let trafficLightInset: CGFloat
    @Binding var searchQuery: String
    var searchFocused: FocusState<Bool>.Binding
    let onToggleSidebar: () -> Void
    let onSelectMachine: (String) -> Void
    let onOpenInNewWindow: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    private let previewRefresh = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()
    @State private var previewTick: UInt64 = 0

    private struct MatchedMachine: Identifiable {
        let machine: Machine
        let match: FuzzyMatchResult
        var id: String { machine.key }
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredMachines: [MatchedMachine] {
        let q = trimmedQuery
        return library.machines.compactMap { m in
            guard let res = FuzzyMatchResult.match(m.name, query: q) else { return nil }
            return MatchedMachine(machine: m, match: res)
        }
        .sorted { lhs, rhs in
            if !q.isEmpty && lhs.match.score != rhs.match.score {
                return lhs.match.score > rhs.match.score
            }
            return lhs.machine.name.localizedCaseInsensitiveCompare(rhs.machine.name) == .orderedAscending
        }
    }

    private enum SidebarSection {
        case running
        case paused
        case stopped
    }

    private func sidebarSection(for machine: Machine) -> SidebarSection {
        let s = library.session(for: machine.disk)
        if s.starting || s.pausing || (!s.stopped && !s.paused) || (s.stopping && !s.paused) {
            return .running
        }
        if s.paused {
            return .paused
        }
        return .stopped
    }

    var body: some View {
        let matches = filteredMachines
        let pinnedItems = matches.filter { library.isPinned($0.machine.key) }
        let unpinnedItems = matches.filter { !library.isPinned($0.machine.key) }
        let runningItems = unpinnedItems.filter { sidebarSection(for: $0.machine) == .running }
        let pausedItems = unpinnedItems.filter { sidebarSection(for: $0.machine) == .paused }
        let stoppedItems = unpinnedItems.filter { sidebarSection(for: $0.machine) == .stopped }

        VStack(spacing: 0) {
            // Dedicated 50pt sidebar top bar (traffic lights on leading edge, Hide Sidebar on trailing edge)
            ZStack {
                WindowDragHandle()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    WorkspaceTopCircleButton(
                        systemImage: "sidebar.leading",
                        active: false,
                        disabled: false,
                        help: "Hide Sidebar",
                        action: onToggleSidebar
                    )
                }
                .padding(.leading, isFullScreen ? 10 : trafficLightInset)
                .padding(.trailing, 10)
            }
            .frame(height: 50)

            // Top pinned Search capsule
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused(searchFocused)
                    .onSubmit {
                        submitSearch(matches: matches)
                    }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .vmmGlassCapsule(interactive: false)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)

            Divider()

            // Scrollable State-Adaptive VM list
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if matches.isEmpty && !trimmedQuery.isEmpty {
                        VMMGroup {
                            VStack(spacing: 10) {
                                Text("No matching virtual machines")
                                    .font(.system(size: 12, weight: .medium))
                                    .multilineTextAlignment(.center)
                                Button {
                                    let q = trimmedQuery
                                    searchQuery = ""
                                    library.cloneNew(prefillName: q)
                                } label: {
                                    Text("Create “\(trimmedQuery)”")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity)
                                }
                                .vmmGlassProminentButtonStyle(shape: .capsule)
                                .controlSize(.small)
                                .disabled(!library.snapshotReady || library.cloning)
                            }
                            .padding(12)
                        }
                    } else {
                        if !pinnedItems.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Pinned (\(pinnedItems.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(pinnedItems) { item in
                                    if sidebarSection(for: item.machine) == .stopped {
                                        SidebarStoppedMachineRow(
                                            machine: item.machine,
                                            session: library.session(for: item.machine.disk),
                                            title: trimmedQuery.isEmpty
                                                ? AttributedString(item.machine.name)
                                                : item.match.highlighted(item.machine.name, fontSize: 12.5, selected: item.machine.key == activeMachineKey),
                                            selected: item.machine.key == activeMachineKey,
                                            pinned: true,
                                            onSelect: { onSelectMachine(item.machine.key) },
                                            onStart: { toggleRun(item.machine) },
                                            onTogglePin: { library.togglePin(item.machine.key) },
                                            onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                            onRename: { library.askRename(item.machine.disk) },
                                            onDelete: { library.askDelete(item.machine.disk) }
                                        )
                                    } else {
                                        SidebarActiveMachineCard(
                                            machine: item.machine,
                                            session: library.session(for: item.machine.disk),
                                            title: trimmedQuery.isEmpty
                                                ? AttributedString(item.machine.name)
                                                : item.match.highlighted(item.machine.name, fontSize: 12, selected: item.machine.key == activeMachineKey),
                                            selected: item.machine.key == activeMachineKey,
                                            pinned: true,
                                            previewTick: previewTick,
                                            onSelect: { onSelectMachine(item.machine.key) },
                                            onToggleRun: { toggleRun(item.machine) },
                                            onStop: { requestStop(item.machine) },
                                            onTogglePin: { library.togglePin(item.machine.key) },
                                            onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                            onRename: { library.askRename(item.machine.disk) },
                                            onDelete: { library.askDelete(item.machine.disk) }
                                        )
                                    }
                                }
                            }
                        }

                        if !runningItems.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Running (\(runningItems.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(runningItems) { item in
                                    SidebarActiveMachineCard(
                                        machine: item.machine,
                                        session: library.session(for: item.machine.disk),
                                        title: trimmedQuery.isEmpty
                                            ? AttributedString(item.machine.name)
                                            : item.match.highlighted(item.machine.name, fontSize: 12, selected: item.machine.key == activeMachineKey),
                                        selected: item.machine.key == activeMachineKey,
                                        pinned: false,
                                        previewTick: previewTick,
                                        onSelect: { onSelectMachine(item.machine.key) },
                                        onToggleRun: { toggleRun(item.machine) },
                                        onStop: { requestStop(item.machine) },
                                        onTogglePin: { library.togglePin(item.machine.key) },
                                        onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                        onRename: { library.askRename(item.machine.disk) },
                                        onDelete: { library.askDelete(item.machine.disk) }
                                    )
                                }
                            }
                        }

                        if !pausedItems.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Paused (\(pausedItems.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(pausedItems) { item in
                                    SidebarActiveMachineCard(
                                        machine: item.machine,
                                        session: library.session(for: item.machine.disk),
                                        title: trimmedQuery.isEmpty
                                            ? AttributedString(item.machine.name)
                                            : item.match.highlighted(item.machine.name, fontSize: 12, selected: item.machine.key == activeMachineKey),
                                        selected: item.machine.key == activeMachineKey,
                                        pinned: false,
                                        previewTick: previewTick,
                                        onSelect: { onSelectMachine(item.machine.key) },
                                        onToggleRun: { toggleRun(item.machine) },
                                        onStop: { requestStop(item.machine) },
                                        onTogglePin: { library.togglePin(item.machine.key) },
                                        onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                        onRename: { library.askRename(item.machine.disk) },
                                        onDelete: { library.askDelete(item.machine.disk) }
                                    )
                                }
                            }
                        }

                        if !stoppedItems.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Stopped (\(stoppedItems.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(stoppedItems) { item in
                                    SidebarStoppedMachineRow(
                                        machine: item.machine,
                                        session: library.session(for: item.machine.disk),
                                        title: trimmedQuery.isEmpty
                                            ? AttributedString(item.machine.name)
                                            : item.match.highlighted(item.machine.name, fontSize: 12.5, selected: item.machine.key == activeMachineKey),
                                        selected: item.machine.key == activeMachineKey,
                                        pinned: false,
                                        onSelect: { onSelectMachine(item.machine.key) },
                                        onStart: { toggleRun(item.machine) },
                                        onTogglePin: { library.togglePin(item.machine.key) },
                                        onOpenInNewWindow: { onOpenInNewWindow(item.machine.key) },
                                        onRename: { library.askRename(item.machine.disk) },
                                        onDelete: { library.askDelete(item.machine.disk) }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(10)
            }
            .vmmSoftScrollEdge()

            Divider()

            // Pinned Footer: [ + New ] + [ 🧩 Plugins ]
            HStack(spacing: 8) {
                Button {
                    library.cloneNew()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text("New")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                }
                .vmmGlassButtonStyle(shape: .capsule)
                .controlSize(.small)
                .disabled(!library.snapshotReady || library.cloning || library.naming)
                .help("New Virtual Machine (⇧⌘N)")

                SettingsLink {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                        .vmmGlassCircleSurface()
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Plugins (⌘,)")
                .accessibilityLabel("Plugins")
            }
            .padding(10)
        }
        .background(
            colorScheme == .dark
                ? Color(red: 0.122, green: 0.122, blue: 0.137).opacity(0.94)
                : Color(red: 0.933, green: 0.933, blue: 0.953).opacity(0.92),
            ignoresSafeAreaEdges: []
        )
        .onKeyPress(.escape) {
            guard !searchQuery.isEmpty else { return .ignored }
            searchQuery = ""
            return .handled
        }
        .onReceive(previewRefresh) { _ in
            var anyRunning = false
            for m in library.machines {
                let s = library.session(for: m.disk)
                if !s.stopped && !s.paused {
                    s.captureLivePreview()
                    anyRunning = true
                }
            }
            if anyRunning {
                previewTick &+= 1
            }
        }
    }

    private func submitSearch(matches: [MatchedMachine]) {
        if let first = matches.first {
            onSelectMachine(first.machine.key)
            searchQuery = ""
        } else if !trimmedQuery.isEmpty {
            let q = trimmedQuery
            searchQuery = ""
            library.cloneNew(prefillName: q)
        }
    }

    private func toggleRun(_ machine: Machine) {
        let s = library.session(for: machine.disk)
        if s.stopped || s.paused {
            s.bootDisk(machine.disk, pointer: true)
        } else if !s.starting && !s.pausing && !s.stopping {
            s.pauseGuest()
        }
    }

    private func requestStop(_ machine: Machine) {
        NotificationCenter.default.post(
            name: .vmmRequestStop,
            object: machine.disk,
            userInfo: ["fromBrowserToolbar": true]
        )
    }
}

/// Active VM card in the Left Sidebar: live 16:10 preview + name + ⋯.
private struct SidebarActiveMachineCard: View {
    let machine: Machine
    @ObservedObject var session: GuestSession
    let title: AttributedString
    let selected: Bool
    let pinned: Bool
    let previewTick: UInt64
    let onSelect: () -> Void
    let onToggleRun: () -> Void
    let onStop: () -> Void
    let onTogglePin: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let _ = previewTick
        VStack(spacing: 6) {
            Button(action: onSelect) {
                SidebarLiveThumbnail(session: session)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Button(action: onSelect) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                WorkspaceMachineMoreMenu(
                    machine: machine,
                    session: session,
                    pinned: pinned,
                    onToggleRun: onToggleRun,
                    onStop: onStop,
                    onTogglePin: onTogglePin,
                    onOpenInNewWindow: onOpenInNewWindow,
                    onRename: onRename,
                    onDelete: onDelete
                )
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
        .padding(6)
        .background(
            Color(nsColor: hovered ? .tertiarySystemFill : .quaternarySystemFill),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                selected
                    ? AnyShapeStyle(Color.accentColor)
                    : AnyShapeStyle(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.08)),
                lineWidth: selected ? 2 : 0.5
            )
        )
        .onHover { hovered = $0 }
        .contextMenu {
            machineContextMenuItems(
                session: session,
                pinned: pinned,
                onToggleRun: onToggleRun,
                onStop: onStop,
                onTogglePin: onTogglePin,
                onOpenInNewWindow: onOpenInNewWindow,
                onRename: onRename,
                onDelete: onDelete
            )
        }
    }
}

/// Compact 16:10 thumbnail inside `Running (n)` and `Paused (n)` sidebar cards.
private struct SidebarLiveThumbnail: View {
    @ObservedObject var session: GuestSession

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack {
            if let image = session.previewImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .opacity(session.paused ? 0.84 : 1.0)
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.11, green: 0.21, blue: 0.39),
                        Color(red: 0.08, green: 0.12, blue: 0.22)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .clipped()
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

/// Compact single-line Stopped VM row in the Left Sidebar (zero dead black 16:10 boxes).
private struct SidebarStoppedMachineRow: View {
    let machine: Machine
    @ObservedObject var session: GuestSession
    let title: AttributedString
    let selected: Bool
    let pinned: Bool
    let onSelect: () -> Void
    let onStart: () -> Void
    let onTogglePin: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            WorkspaceMachineMoreMenu(
                machine: machine,
                session: session,
                pinned: pinned,
                onToggleRun: onStart,
                onStop: {},
                onTogglePin: onTogglePin,
                onOpenInNewWindow: onOpenInNewWindow,
                onRename: onRename,
                onDelete: onDelete
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            selected
                ? Color.accentColor.opacity(0.18)
                : (hovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
            in: shape
        )
        .onHover { hovered = $0 }
        .contextMenu {
            machineContextMenuItems(
                session: session,
                pinned: pinned,
                onToggleRun: onStart,
                onStop: {},
                onTogglePin: onTogglePin,
                onOpenInNewWindow: onOpenInNewWindow,
                onRename: onRename,
                onDelete: onDelete
            )
        }
    }
}

/// Shared `⋯` Machine Actions pop-up button used in the 50pt Top Bar and Left Sidebar items.
private struct WorkspaceMachineMoreMenu: View {
    let machine: Machine
    @ObservedObject var session: GuestSession
    let pinned: Bool
    let onToggleRun: () -> Void
    let onStop: () -> Void
    let onTogglePin: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    var body: some View {
        Menu {
            machineContextMenuItems(
                session: session,
                pinned: pinned,
                onToggleRun: onToggleRun,
                onStop: onStop,
                onTogglePin: onTogglePin,
                onOpenInNewWindow: onOpenInNewWindow,
                onRename: onRename,
                onDelete: onDelete
            )
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 23, height: 23)
                .background {
                    if hovered {
                        Circle()
                            .fill(Color.primary.opacity(0.08))
                    }
                }
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .help("Machine Actions")
        .accessibilityLabel("Machine Actions for \(machine.name)")
    }
}

@ViewBuilder
private func machineContextMenuItems(
    session: GuestSession,
    pinned: Bool,
    onToggleRun: @escaping () -> Void,
    onStop: @escaping () -> Void,
    onTogglePin: @escaping () -> Void,
    onOpenInNewWindow: @escaping () -> Void,
    onRename: @escaping () -> Void,
    onDelete: @escaping () -> Void
) -> some View {
    let isRunning = !session.stopped && !session.paused && !session.starting && !session.stopping
    let isStopped = session.stopped && !session.paused && !session.pausing && !session.starting && !session.stopping
    let toggleTitle = isRunning ? "Pause" : (session.paused ? "Resume" : "Start")

    Button(toggleTitle, action: onToggleRun)
        .disabled(session.starting || session.pausing || session.stopping)
    if !isStopped {
        Button("Stop…", action: onStop)
            .disabled(session.stopping)
    }
    Divider()
    Button(pinned ? "Unpin" : "Pin", action: onTogglePin)
    Button("Open in New Window", action: onOpenInNewWindow)
    Button("Rename…", action: onRename)
    Divider()
    Button("Delete…", role: .destructive, action: onDelete)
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

/// Additional workspace window opened via `File ▸ New Window (⌘N)` or `Open in New Window`.
struct BrowserWindow: View {
    @ObservedObject var library: LibraryModel
    @StateObject private var windowTabs: BrowserWindowTabs
    @State private var panel = MachineSidePanelState()

    init(library: LibraryModel, initialMachineKey: String?) {
        self.library = library
        let initialMachine = initialMachineKey.flatMap { key in
            key.isEmpty ? library.machines.first : library.machines.first(where: { $0.key == key })
        }
        let guestSlot = initialMachine.map { GuestSlot(library.session(for: $0.disk)) } ?? GuestSlot()
        let sideTabsSlot = initialMachine.map { SideTabsSlot(library.sideTabs(for: $0.disk)) } ?? SideTabsSlot()
        _windowTabs = StateObject(wrappedValue: BrowserWindowTabs(
            isPrimary: false,
            initialMachineKey: initialMachine?.key,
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

// MARK: - Compact Progressive New Virtual Machine Modal Sheet (`docs/ui-spec.md` §3.15)

private struct CreateMachineSheet: View {
    @ObservedObject var library: LibraryModel

    @State private var hardwareExpanded = false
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

    private var inlineError: String? {
        library.validateCandidateName(library.draftName) ?? library.error
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Virtual Machine")
                .font(.system(size: 14.5, weight: .semibold))

            if library.cloning {
                VMMGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Creating “\(trimmedName.isEmpty ? "My Debian" : trimmedName)”…")
                            .font(.system(size: 13, weight: .semibold))
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    .padding(14)
                }
            } else {
                // 1. Name + inline .red validation error
                VMMGroup {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 12) {
                            Text("Name")
                                .font(.system(size: 12.5, weight: .medium))
                            Spacer(minLength: 10)
                            TextField("Name", text: $library.draftName)
                                .labelsHidden()
                                .vmmGlassInput(cornerRadius: 9, height: 28, focused: nameFocused)
                                .frame(maxWidth: 245)
                                .focused($nameFocused)
                                .onChange(of: library.draftName) { _, _ in
                                    if library.error != nil { library.error = nil }
                                }
                                .onSubmit { submit() }
                        }
                        if let inlineError {
                            Text(inlineError)
                                .font(.system(size: 11))
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                }

                // 2. Collapsible Hardware summary row + symmetric CPU / Memory / Storage sliders
                VMMGroup {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            hardwareExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text("Hardware")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text("\(MachineSettings.cores(library.draftCPU)), \(library.draftMemoryGB) GB, \(library.draftDiskGB) GB")
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Image(systemName: hardwareExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if hardwareExpanded {
                        VMMRowDivider()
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
                }

                // 3. Creation options: Start automatically + Delete protection
                VMMGroup {
                    HStack(spacing: 12) {
                        Text("Start automatically")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Toggle("Start automatically", isOn: $library.draftAutoStart)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)

                    VMMRowDivider()

                    HStack(spacing: 12) {
                        Text("Delete protection")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Toggle("Delete protection", isOn: $library.draftDeleteProtected)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                }

                // 4. Cancel / Create
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        library.cancelName()
                    }
                    .vmmGlassButtonStyle()
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)

                    Button("Create") {
                        submit()
                    }
                    .vmmGlassProminentButtonStyle()
                    .controlSize(.large)
                    .disabled(trimmedName.isEmpty || inlineError != nil || library.cloning)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 2)
            }
        }
        .padding(18)
        .frame(width: 388)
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
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var storageRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text("Storage")
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                HStack(spacing: 6) {
                    TextField("GB", text: $typedGB)
                        .labelsHidden()
                        .vmmGlassInput(cornerRadius: 8, height: 24, focused: sizeField)
                        .frame(width: 58)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($sizeField)
                        .onSubmit { commitTypedDisk() }
                    Text("GB")
                        .font(.system(size: 12))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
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
        guard !trimmedName.isEmpty, inlineError == nil else { return }
        library.createNamed()
    }
}

// MARK: - Rename Virtual Machine Sheet (`~340pt`)

private struct NameMachine: View {
    @ObservedObject var library: LibraryModel
    @FocusState private var nameFocused: Bool

    private var renamingName: String {
        library.machines.first { $0.disk == (library.renamingDisk ?? library.selected) }?.name ?? library.draftName
    }

    private var inlineError: String? {
        library.validateCandidateName(library.draftName, excludingDisk: library.renamingDisk) ?? library.error
    }

    private var trimmedName: String {
        library.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Rename Virtual Machine")
                .font(.headline)
            Text("Choose a new name for “\(renamingName)”.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            TextField("Name", text: $library.draftName)
                .vmmGlassInput(cornerRadius: 12, height: 34, focused: nameFocused)
                .focused($nameFocused)
                .onChange(of: library.draftName) { _, _ in
                    if library.error != nil { library.error = nil }
                }
                .onSubmit {
                    if !trimmedName.isEmpty && inlineError == nil {
                        library.createNamed()
                    }
                }
                .padding(.top, 14)
                .onAppear {
                    DispatchQueue.main.async { nameFocused = true }
                }
            if let inlineError {
                Text(inlineError)
                    .font(.caption)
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
                Button("Rename") { library.createNamed() }
                    .vmmGlassProminentButtonStyle()
                    .controlSize(.large)
                    .disabled(trimmedName.isEmpty || inlineError != nil || library.cloning)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 20)
        }
        .padding(22)
        .frame(width: 340)
    }
}

// MARK: - Dedicated Guest Window & Window Chrome

struct EmptyMachineWindow: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        Color.black
            .frame(minWidth: Guest.installerMin.width, minHeight: Guest.installerMin.height)
            .onAppear { library.noteBlankMachine(true) }
            .onDisappear { library.noteBlankMachine(false) }
    }
}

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
            if let disk = library.machines.first(where: { $0.key == machineKey })?.disk {
                library.session(for: disk).claimScreen()
                library.setDedicatedWindow(disk, open: false)
            }
        }
        .onChange(of: library.machines.map(\.key)) { _, keys in
            if looked, !keys.contains(machineKey) { dismiss() }
        }
    }

    private func restoreScreen() {
        guard let disk = machine?.disk else { return }
        let session = library.session(for: disk)
        session.claimScreen()
        library.setDedicatedWindow(disk, open: true)
    }
}

private struct MainWindowChrome: NSViewRepresentable {
    var splash: Bool
    var fitTrigger: Int = 0

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.splash = splash
        view.fitTrigger = fitTrigger
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        let triggerChanged = view.fitTrigger != fitTrigger
        view.splash = splash
        view.fitTrigger = fitTrigger
        view.apply(fitOnly: triggerChanged)
    }
}

private final class ChromeView: WindowLifecycleView {
    var splash = false
    var fitTrigger = 0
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

    func apply(fitOnly: Bool = false) {
        guard let window else { return }
        if splash {
            window.styleMask.remove(.fullSizeContentView)
            window.titlebarAppearsTransparent = false
            window.toolbar = nil
        } else {
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
        }
        enforceToolbar(window)
        let modeChanged = (configuredWindow !== window) || (configuredSplash != splash)
        configuredWindow = window
        configuredSplash = splash
        if modeChanged {
            initialShowPending = !window.isVisible
        }
        applyModeFrame(window, force: modeChanged && !fitOnly)
        if modeChanged || (splash && fitOnly) {
            let targetSplash = splash
            let shouldRecenter = modeChanged
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.splash == targetSplash else { return }
                self.enforceToolbar(window)
                self.applyModeFrame(window, force: shouldRecenter)
                if window.isVisible {
                    self.initialShowPending = false
                }
            }
        }
    }
}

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
