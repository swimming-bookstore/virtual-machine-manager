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
            library.openMainWindow = { openWindow(id: "main") }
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

    init(
        library: LibraryModel,
        windowTabs: BrowserWindowTabs,
        panel: Binding<MachineSidePanelState>,
        initialSidebarOpen: Bool = true
    ) {
        self.library = library
        self.windowTabs = windowTabs
        self.guestSlot = windowTabs.guestSlot
        self._panel = panel
        self._sidebarOpen = State(initialValue: initialSidebarOpen)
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
                            panel: $panel,
                            onDeleteMachine: { library.askDelete(machine.disk) }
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
        .vmmHiddenWindowToolbarBackground()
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
                        Text(machine.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, sidebarOpen ? 0 : 2)
                    }
                }

                Spacer(minLength: 12)

                // Stationary right-anchored control: [ Inspector ] (0px shift)
                WorkspaceTopCircleButton(
                    systemImage: "sidebar.trailing",
                    active: panel.isPresented && activeMachine != nil,
                    disabled: activeMachine == nil,
                    help: panel.isPresented ? "Hide Inspector" : "Show Inspector"
                ) {
                    toggleInspector()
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
        session.claimScreen()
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
struct WorkspaceTopCircleButton: View {
    let systemImage: String
    let active: Bool
    let disabled: Bool
    let help: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            let icon = Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? AnyShapeStyle(.tertiary)
                        : (active ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
                )
                .frame(width: 30, height: 30)

            Group {
                if active && !disabled {
                    icon
                        .background {
                            Circle()
                                .fill(Color.accentColor)
                                .shadow(color: Color.accentColor.opacity(0.32), radius: 5, y: 1.5)
                        }
                } else {
                    icon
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
struct WindowDragHandle: NSViewRepresentable {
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

// MARK: - Dedicated Guest Window & Window Chrome

struct MainWindowChrome: NSViewRepresentable {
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

final class ChromeView: WindowLifecycleView {
    var splash = false
    var fitTrigger = 0
    private weak var configuredWindow: NSWindow?
    private var configuredSplash: Bool?
    private var initialShowPending = false
    private var transparentObserver: NSKeyValueObservation?
    private var titleVisibilityObserver: NSKeyValueObservation?
    private var occlusionObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        locksIconOnlyToolbar = true
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        transparentObserver?.invalidate()
        titleVisibilityObserver?.invalidate()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
    }

    override func viewDidMoveToWindow() {
        transparentObserver?.invalidate()
        transparentObserver = nil
        titleVisibilityObserver?.invalidate()
        titleVisibilityObserver = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        super.viewDidMoveToWindow()
        if let window {
            transparentObserver = window.observe(\.titlebarAppearsTransparent, options: [.new]) { [weak self, weak window] _, _ in
                guard let self, let window, !self.splash, !window.titlebarAppearsTransparent else { return }
                AppWindow.applyLibraryChrome(window)
            }
            titleVisibilityObserver = window.observe(\.titleVisibility, options: [.new]) { [weak self, weak window] _, _ in
                guard let self, let window, !self.splash, window.titleVisibility != .hidden else { return }
                AppWindow.applyLibraryChrome(window)
            }
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                guard let self, let window, !self.splash else { return }
                AppWindow.applyLibraryChrome(window)
            }
        }
    }

    override func layout() {
        super.layout()
        if !splash, let window {
            AppWindow.applyLibraryChrome(window)
        }
    }

    override func enforceToolbar(_ window: NSWindow) {
        if !splash {
            if window.toolbar == nil {
                AppWindow.applyLibraryChrome(window)
                return
            }
            if window.toolbar?.showsBaselineSeparator != false {
                window.toolbar?.showsBaselineSeparator = false
            }
            if !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
        }
        super.enforceToolbar(window)
    }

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
        } else if let window {
            if initialShowPending {
                initialShowPending = false
                applyModeFrame(window, force: true)
            } else if !splash {
                AppWindow.applyLibraryChrome(window)
            }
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
            AppWindow.applyLibraryChrome(window)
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
