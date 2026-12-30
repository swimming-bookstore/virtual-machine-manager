import SwiftUI
import Combine
import AppKit

// MARK: - App-Wide `Settings` Window (`⌘,`, Iconless 2-Column Sidebar: `Port Forwards` | `Plugins`)

enum AppSettingsTab: String, CaseIterable, Identifiable {
    case ports = "ports"
    case plugins = "plugins"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ports: return "Port Forwards"
        case .plugins: return "Plugins"
        }
    }

    static func loadPersisted(in dir: URL = SupportDir.url) -> AppSettingsTab {
        AppSettingsTab(rawValue: RustBridge.loadSettingsTab(dir: dir)) ?? .ports
    }

    static func savePersisted(_ tab: AppSettingsTab, in dir: URL = SupportDir.url) {
        _ = RustBridge.saveSettingsTab(tab.rawValue, dir: dir)
    }
}

struct AppSettingsView: View {
    @ObservedObject var library: LibraryModel
    private let persistsSelection: Bool
    private let externalTab: Binding<AppSettingsTab>?
    @State private var internalSelectedTab: AppSettingsTab
    @State private var hoveredTab: AppSettingsTab? = nil
    @Environment(\.colorScheme) private var colorScheme

    init(
        library: LibraryModel,
        initialTab: AppSettingsTab? = nil,
        selectedTab: Binding<AppSettingsTab>? = nil,
        persistsSelection: Bool? = nil
    ) {
        self.library = library
        self.persistsSelection = persistsSelection ?? (initialTab == nil && selectedTab == nil)
        self.externalTab = selectedTab
        _internalSelectedTab = State(
            initialValue: selectedTab?.wrappedValue ?? initialTab ?? AppSettingsTab.loadPersisted()
        )
    }

    private var activeTab: AppSettingsTab {
        externalTab?.wrappedValue ?? internalSelectedTab
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 152)

            Divider()

            VStack(spacing: 0) {
                detailHeader
                Divider()

                switch activeTab {
                case .ports:
                    AppSettingsPortsPane(library: library)
                case .plugins:
                    PluginsSettingsView()
                        .background(VMMWindowHitProbe(id: "settings-plugins-pane"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
        .vmmHiddenWindowToolbarBackground()
        .background(SettingsWindowChrome(selectedTab: activeTab))
        .onReceive(NotificationCenter.default.publisher(for: .vmmSelectSettingsTab)) { note in
            if let raw = note.object as? String,
               let tab = AppSettingsTab(rawValue: raw) {
                selectTab(tab)
            }
        }
        .frame(minWidth: 560, idealWidth: 600, maxWidth: .infinity, minHeight: 420, idealHeight: 468, maxHeight: .infinity)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragHandle()
                .frame(maxWidth: .infinity)
                .frame(height: 44)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(AppSettingsTab.allCases) { tab in
                    sidebarRow(tab)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 0)
        }
        .background(
            colorScheme == .dark
                ? Color(red: 0.122, green: 0.122, blue: 0.137).opacity(0.94)
                : Color(red: 0.933, green: 0.933, blue: 0.953).opacity(0.92),
            ignoresSafeAreaEdges: []
        )
    }

    @ViewBuilder
    private func sidebarRow(_ tab: AppSettingsTab) -> some View {
        let selected = activeTab == tab
        let hovered = hoveredTab == tab
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        Button {
            selectTab(tab)
        } label: {
            HStack(spacing: 6) {
                Text(tab.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                selected
                    ? Color.accentColor.opacity(0.18)
                    : (hovered ? Color(nsColor: .quaternarySystemFill) : Color.clear),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background(VMMWindowHitProbe(id: "settings-tab-\(tab.rawValue)"))
        .onHover { inside in
            hoveredTab = inside ? tab : (hoveredTab == tab ? nil : hoveredTab)
        }
        .accessibilityLabel(tab.title)
        .accessibilityIdentifier("settings-tab-\(tab.rawValue)")
    }

    private var detailHeader: some View {
        ZStack {
            WindowDragHandle()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                Text(activeTab.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 44)
    }

    private func selectTab(_ tab: AppSettingsTab) {
        guard activeTab != tab else { return }
        if let externalTab {
            externalTab.wrappedValue = tab
        } else {
            internalSelectedTab = tab
        }
        if persistsSelection {
            AppSettingsTab.savePersisted(tab)
        }
    }
}

// MARK: - Dedicated AppKit `Settings` Window (`⌘,`, Bypassing SwiftUI `PreferencesBridge` Sizing Clamps)

final class AppSettingsWindow: NSWindow {
    private static let requiredStyleMask: NSWindow.StyleMask = [
        .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView
    ]
    private static let unboundedMax = NSSize(
        width: CGFloat.greatestFiniteMagnitude,
        height: CGFloat.greatestFiniteMagnitude
    )

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override var styleMask: NSWindow.StyleMask {
        get { super.styleMask }
        set { super.styleMask = newValue.union(Self.requiredStyleMask) }
    }

    override var contentMaxSize: NSSize {
        get { super.contentMaxSize }
        set {
            super.contentMaxSize = NSSize(
                width: newValue.width < 10_000 ? Self.unboundedMax.width : newValue.width,
                height: newValue.height < 10_000 ? Self.unboundedMax.height : newValue.height
            )
        }
    }

    override var maxSize: NSSize {
        get { super.maxSize }
        set {
            super.maxSize = NSSize(
                width: newValue.width < 10_000 ? Self.unboundedMax.width : newValue.width,
                height: newValue.height < 10_000 ? Self.unboundedMax.height : newValue.height
            )
        }
    }

    override var collectionBehavior: NSWindow.CollectionBehavior {
        get { super.collectionBehavior }
        set {
            var adjusted = newValue
            adjusted.remove(.fullScreenNone)
            adjusted.remove(.fullScreenAuxiliary)
            adjusted.insert(.fullScreenPrimary)
            super.collectionBehavior = adjusted
        }
    }

    override func update() {
        super.update()
        if let zoom = standardWindowButton(.zoomButton) {
            if zoom.isHidden { zoom.isHidden = false }
            if zoom.alphaValue < 1.0 { zoom.alphaValue = 1.0 }
            if !zoom.isEnabled { zoom.isEnabled = true }
        }
    }
}

final class AppSettingsWindowController {
    static let shared = AppSettingsWindowController()

    private weak var boundLibrary: LibraryModel?
    private var window: AppSettingsWindow?
    private var hostingController: NSHostingController<AppSettingsView>?
    private weak var hostedLibrary: LibraryModel?

    init() {}

    func bind(_ library: LibraryModel) {
        boundLibrary = library
    }

    var currentWindow: NSWindow? { window }

    @discardableResult
    func show(library: LibraryModel? = nil, tab: AppSettingsTab? = nil, activateApp: Bool = true) -> NSWindow? {
        if let library {
            boundLibrary = library
        }
        guard let resolvedLibrary = boundLibrary else { return nil }

        if let tab {
            AppSettingsTab.savePersisted(tab)
        }

        let win: AppSettingsWindow
        if let existing = window {
            win = existing
            if hostedLibrary !== resolvedLibrary {
                let hc = NSHostingController(
                    rootView: AppSettingsView(
                        library: resolvedLibrary,
                        initialTab: tab,
                        persistsSelection: true
                    )
                )
                hc.sizingOptions = []
                hostingController = hc
                hostedLibrary = resolvedLibrary
                win.contentViewController = hc
            }
        } else {
            let hc = NSHostingController(
                rootView: AppSettingsView(
                    library: resolvedLibrary,
                    initialTab: tab,
                    persistsSelection: true
                )
            )
            hc.sizingOptions = []
            let created = AppSettingsWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 468),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.identifier = NSUserInterfaceItemIdentifier("vmm-settings")
            created.isReleasedWhenClosed = false
            created.contentMinSize = NSSize(width: 560, height: 420)
            created.contentMaxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            created.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            created.collectionBehavior = [.fullScreenPrimary]
            created.contentViewController = hc
            created.setContentSize(NSSize(width: 600, height: 468))
            created.center()
            AppWindow.applySettingsChrome(created)
            hostingController = hc
            hostedLibrary = resolvedLibrary
            window = created
            win = created
        }

        hostingController?.sizingOptions = []
        AppWindow.applySettingsChrome(win)

        if let tab {
            NotificationCenter.default.post(
                name: .vmmSelectSettingsTab,
                object: tab.rawValue
            )
        }

        if activateApp {
            NSApp.activate(ignoringOtherApps: true)
        }
        win.makeKeyAndOrderFront(nil)
        AppWindow.applySettingsChrome(win)
        NotificationCenter.default.post(name: .vmmSettingsWindowDidShow, object: win)
        return win
    }

    func close() {
        window?.close()
    }
}

private struct SettingsWindowChrome: NSViewRepresentable {
    var selectedTab: AppSettingsTab

    func makeNSView(context: Context) -> SettingsChromeView {
        let view = SettingsChromeView()
        view.lastTab = selectedTab
        return view
    }

    func updateNSView(_ nsView: SettingsChromeView, context: Context) {
        let tabChanged = (nsView.lastTab != selectedTab)
        nsView.lastTab = selectedTab
        nsView.apply()
        if tabChanged {
            DispatchQueue.main.async { [weak nsView] in
                nsView?.apply()
            }
        }
    }

    final class SettingsChromeView: NSView {
        var lastTab: AppSettingsTab?
        private var transparentObserver: NSKeyValueObservation?
        private var titleVisibilityObserver: NSKeyValueObservation?
        private var styleMaskObserver: NSKeyValueObservation?
        private var contentMaxSizeObserver: NSKeyValueObservation?
        private var windowDidUpdateObserver: NSObjectProtocol?

        deinit {
            invalidateObservers()
        }

        private func invalidateObservers() {
            transparentObserver?.invalidate()
            transparentObserver = nil
            titleVisibilityObserver?.invalidate()
            titleVisibilityObserver = nil
            styleMaskObserver?.invalidate()
            styleMaskObserver = nil
            contentMaxSizeObserver?.invalidate()
            contentMaxSizeObserver = nil
            if let windowDidUpdateObserver {
                NotificationCenter.default.removeObserver(windowDidUpdateObserver)
                self.windowDidUpdateObserver = nil
            }
        }

        private static func stripHostingSizingClamps(_ window: NSWindow) {
            if let hc = window.contentViewController as? NSHostingController<AppSettingsView>,
               !hc.sizingOptions.isEmpty {
                hc.sizingOptions = []
            }
        }

        override func viewDidMoveToWindow() {
            invalidateObservers()
            super.viewDidMoveToWindow()
            guard let window, window.styleMask.contains(.titled) else { return }
            Self.stripHostingSizingClamps(window)
            AppWindow.applySettingsChrome(window)
            transparentObserver = window.observe(\.titlebarAppearsTransparent, options: [.new]) { [weak window] _, _ in
                guard let window, !window.titlebarAppearsTransparent else { return }
                AppWindow.applySettingsChrome(window)
            }
            titleVisibilityObserver = window.observe(\.titleVisibility, options: [.new]) { [weak window] _, _ in
                guard let window, window.titleVisibility != .hidden else { return }
                AppWindow.applySettingsChrome(window)
            }
            styleMaskObserver = window.observe(\.styleMask, options: [.new]) { [weak window] _, _ in
                guard let window,
                      window.styleMask.contains(.titled),
                      (!window.styleMask.contains(.resizable) || !window.styleMask.contains(.fullSizeContentView)) else {
                    return
                }
                DispatchQueue.main.async { [weak window] in
                    guard let window else { return }
                    Self.stripHostingSizingClamps(window)
                    AppWindow.applySettingsChrome(window)
                }
            }
            contentMaxSizeObserver = window.observe(\.contentMaxSize, options: [.new]) { [weak window] _, _ in
                guard let window,
                      (window.contentMaxSize.width < 10_000 || window.contentMaxSize.height < 10_000) else {
                    return
                }
                DispatchQueue.main.async { [weak window] in
                    guard let window else { return }
                    Self.stripHostingSizingClamps(window)
                    AppWindow.applySettingsChrome(window)
                }
            }
            windowDidUpdateObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didUpdateNotification,
                object: window,
                queue: .main
            ) { [weak window] _ in
                guard let window, window.styleMask.contains(.titled) else { return }
                Self.stripHostingSizingClamps(window)
                if !window.styleMask.contains(.resizable)
                    || !window.styleMask.contains(.fullSizeContentView)
                    || window.maxSize.width < 10_000
                    || window.maxSize.height < 10_000
                    || window.contentMaxSize.width < 10_000
                    || window.contentMaxSize.height < 10_000
                    || window.collectionBehavior.contains(.fullScreenNone)
                    || (window.standardWindowButton(.zoomButton)?.isEnabled == false)
                    || (window.standardWindowButton(.zoomButton)?.isHidden == true) {
                    AppWindow.applySettingsChrome(window)
                }
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let window, window.styleMask.contains(.titled) else { return }
            Self.stripHostingSizingClamps(window)
            AppWindow.applySettingsChrome(window)
        }
    }
}

// MARK: - Centralized Cross-VM Port Forwards Pane (`Settings → Port Forwards`)

private final class SettingsWeakWindowBox {
    weak var window: NSWindow?
}

private struct SettingsHostingWindowReader: NSViewRepresentable {
    let box: SettingsWeakWindowBox

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.box = box
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.box = box
        if nsView.window != nil {
            box.window = nsView.window
        }
    }

    final class ReaderView: NSView {
        var box: SettingsWeakWindowBox?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }
}

enum AppPortForwardsFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case active = "Active"
    case conflicts = "Conflicts"

    var id: String { rawValue }
}

struct AppSettingsPortsPane: View {
    private enum EditingPortSide: Equatable {
        case mac
        case vm
    }

    private struct EditingRuleKey: Equatable {
        let disk: String
        let hostPort: Int
        let side: EditingPortSide
    }

    private struct MachineForwardEntry: Identifiable {
        let machine: Machine
        let rule: PortForwardItem
        let machinePluginOn: Bool
        var id: String { "\(machine.key):\(rule.hostPort)" }
    }

    private struct MachineDetectedEntry: Identifiable {
        let machine: Machine
        let port: Int
        var id: String { "\(machine.key):det:\(port)" }
    }

    private enum MachineRunState {
        case running
        case paused
        case stopped
    }

    @ObservedObject var library: LibraryModel

    @State private var windowBox = SettingsWeakWindowBox()
    @State private var globalPortsEnabled: Bool = true
    @State private var rulesByDisk: [String: [PortForwardItem]] = [:]
    @State private var machinePluginByDisk: [String: Bool] = [:]
    @State private var detectedByDisk: [String: [Int]] = [:]
    @State private var probingDisks: Set<String> = []
    @State private var sessionTick: UInt64 = 0

    @State private var searchQuery: String = ""
    @FocusState private var searchFocused: Bool
    @State private var filter: AppPortForwardsFilter = .all
    @State private var hoveredFilter: AppPortForwardsFilter? = nil
    @Namespace private var filterNamespace

    @State private var addingForward: Bool = false
    @State private var targetMachineKey: String = ""
    @State private var newHostPort: String = ""
    @State private var newGuestPort: String = ""
    @FocusState private var hostPortFocused: Bool
    @FocusState private var guestPortFocused: Bool

    @State private var editingKey: EditingRuleKey? = nil
    @State private var inlinePortDraft: String = ""
    @FocusState private var inlinePortFocused: Bool

    @State private var pendingRemove: MachineForwardEntry? = nil
    @State private var inUseNotice: PortForwardInUseNotice? = nil
    @State private var errorMessage: String? = nil

    private let refreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    private func runState(for machine: Machine) -> MachineRunState {
        let _ = sessionTick
        let s = library.session(for: machine.disk)
        if !s.stopped && !s.paused && !s.starting && !s.stopping {
            return .running
        }
        if s.paused || s.pausing {
            return .paused
        }
        return .stopped
    }

    private var allEntries: [MachineForwardEntry] {
        var out: [MachineForwardEntry] = []
        for m in library.machines {
            let list = rulesByDisk[m.disk] ?? []
            let plugOn = machinePluginByDisk[m.disk] ?? true
            for r in list {
                out.append(MachineForwardEntry(machine: m, rule: r, machinePluginOn: plugOn))
            }
        }
        out.sort { lhs, rhs in
            if lhs.rule.hostPort != rhs.rule.hostPort {
                return lhs.rule.hostPort < rhs.rule.hostPort
            }
            return lhs.machine.name.localizedCaseInsensitiveCompare(rhs.machine.name) == .orderedAscending
        }
        return out
    }

    private var conflictingHostPorts: Set<Int> {
        guard globalPortsEnabled else { return [] }
        var counts: [Int: Int] = [:]
        for entry in allEntries where entry.machinePluginOn {
            counts[entry.rule.hostPort, default: 0] += 1
        }
        return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }

    private func isEntryLive(_ entry: MachineForwardEntry) -> Bool {
        globalPortsEnabled
            && entry.machinePluginOn
            && entry.rule.enabled
            && runState(for: entry.machine) == .running
    }

    private var filteredEntries: [MachineForwardEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let conflicts = conflictingHostPorts
        return allEntries.filter { entry in
            if !q.isEmpty {
                let matchesName = entry.machine.name.lowercased().contains(q)
                let matchesHost = "\(entry.rule.hostPort)".contains(q)
                let matchesGuest = "\(entry.rule.guestPort)".contains(q)
                if !matchesName && !matchesHost && !matchesGuest {
                    return false
                }
            }
            switch filter {
            case .all:
                return true
            case .active:
                return isEntryLive(entry)
            case .conflicts:
                return entry.machinePluginOn && conflicts.contains(entry.rule.hostPort)
            }
        }
    }

    private var filteredDetectedEntries: [MachineDetectedEntry] {
        guard globalPortsEnabled, filter != .conflicts else { return [] }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out: [MachineDetectedEntry] = []
        for m in library.machines {
            guard runState(for: m) == .running, (machinePluginByDisk[m.disk] ?? true) else { continue }
            let forwardedGuest = Set((rulesByDisk[m.disk] ?? []).map(\.guestPort))
            for port in (detectedByDisk[m.disk] ?? []) where !forwardedGuest.contains(port) && port != 22 {
                if !q.isEmpty && !m.name.lowercased().contains(q) && !"\(port)".contains(q) {
                    continue
                }
                out.append(MachineDetectedEntry(machine: m, port: port))
            }
        }
        out.sort { lhs, rhs in
            if lhs.port != rhs.port { return lhs.port < rhs.port }
            return lhs.machine.name.localizedCaseInsensitiveCompare(rhs.machine.name) == .orderedAscending
        }
        return out
    }

    private var resolvedTargetMachine: Machine? {
        if let found = library.machines.first(where: { $0.key == targetMachineKey }) {
            return found
        }
        if let selDisk = library.selected,
           let found = library.machines.first(where: { $0.disk == selDisk }) {
            return found
        }
        return library.machines.first
    }

    private var canAddForward: Bool {
        guard resolvedTargetMachine != nil,
              let hp = Int(newHostPort.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(hp) else {
            return false
        }
        let gpRaw = newGuestPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if gpRaw.isEmpty { return true }
        guard let gp = Int(gpRaw), (1...65535).contains(gp) else { return false }
        return true
    }

    var body: some View {
        Group {
            if !globalPortsEnabled {
                VStack(spacing: 10) {
                    Text("Port Forwards Off")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Button("Enable in Plugins") {
                        do {
                            try VMMPluginsBridge.setToolEnabled(.ports, enabled: true)
                            reloadAll()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .controlSize(.small)
                    .vmmGlassButtonStyle()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        filterBar
                        forwardsSection
                        let detected = filteredDetectedEntries
                        if !detected.isEmpty {
                            detectedSection(detected)
                        }
                    }
                    .padding(16)
                }
                .vmmSoftScrollEdge()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(SettingsHostingWindowReader(box: windowBox))
        .onAppear {
            library.appear()
            ensureValidTargetMachine()
            reloadAll()
            probeAllRunningMachines()
        }
        .onChange(of: library.machines) { _, _ in
            ensureValidTargetMachine()
            reloadAll()
            probeAllRunningMachines()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSettingsWindowDidShow)) { _ in
            reloadAll()
            probeAllRunningMachines()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPortsChanged)) { _ in
            reloadAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            reloadAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDidChange)) { _ in
            reloadAll()
        }
        .onReceive(refreshTimer) { _ in
            guard windowBox.window?.isVisible == true else { return }
            sessionTick &+= 1
            probeAllRunningMachines()
        }
        .vmmConfirmationSheet(
            presenting: $pendingRemove,
            title: { entry in "Remove “\(entry.rule.hostPort) → \(entry.rule.guestPort)”?" },
            message: { entry in
                "This port forward will be removed from “\(entry.machine.name)”."
            },
            confirmTitle: "Remove",
            destructive: true,
            onConfirm: { entry in
                removeRule(disk: entry.machine.disk, hostPort: entry.rule.hostPort)
            }
        )
        .vmmNoticeSheet(
            presenting: $inUseNotice,
            title: { notice in "Port \(notice.hostPort) Is in Use" },
            message: { notice in
                if let target = notice.targetMachineName {
                    return "Turn off port \(notice.hostPort) on “\(notice.ownerMachineName)” to enable it on “\(target)”."
                }
                return "Turn off port \(notice.hostPort) on “\(notice.ownerMachineName)” to enable it on this virtual machine."
            }
        )
        .alert(
            "Couldn’t Update Port Forwards",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            ),
            presenting: errorMessage
        ) { _ in
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { msg in
            Text(msg)
        }
    }

    private var filterBar: some View {
        let hasConflicts = !conflictingHostPorts.isEmpty
        return HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFocused)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 17, height: 17)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .vmmGlassCapsule(interactive: false)

            VMMGlassContainer(spacing: 2) {
                HStack(spacing: 2) {
                    ForEach(AppPortForwardsFilter.allCases) { item in
                        let active = filter == item
                        let hovered = hoveredFilter == item
                        Button {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                                filter = item
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(item.rawValue)
                                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? .primary : .secondary)
                                if item == .conflicts && hasConflicts {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 7, height: 7)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 23)
                            .contentShape(Capsule())
                            .vmmGlassTabSurface(
                                active: active,
                                hovered: hovered,
                                id: "app-settings-ports-filter",
                                namespace: filterNamespace
                            )
                        }
                        .buttonStyle(.plain)
                        .background(VMMWindowHitProbe(id: "settings-ports-filter-\(item.rawValue.lowercased())"))
                        .onHover { inside in
                            hoveredFilter = inside ? item : (hoveredFilter == item ? nil : hoveredFilter)
                        }
                        .accessibilityLabel(item.rawValue)
                        .accessibilityIdentifier("settings-ports-filter-\(item.rawValue.lowercased())")
                    }
                }
                .padding(2.5)
                .background { VMMGlassTabRailBackground() }
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var forwardsSection: some View {
        let visible = filteredEntries

        VMMSection(
            "Forwards",
            trailing: {
                VMMHeaderAddButton(
                    help: "Add Port Forward",
                    active: addingForward,
                    disabled: library.machines.isEmpty
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        addingForward.toggle()
                        if addingForward {
                            cancelInlineEdit()
                            ensureValidTargetMachine()
                        } else {
                            resetComposer()
                        }
                    }
                    if addingForward {
                        DispatchQueue.main.async { hostPortFocused = true }
                    }
                }
                .background(VMMWindowHitProbe(id: "settings-ports-add"))
            }
        ) {
            if addingForward {
                composerRow
                    .background(VMMWindowHitProbe(id: "settings-ports-composer"))
                if !visible.isEmpty {
                    VMMRowDivider()
                }
            }

            if visible.isEmpty && !addingForward {
                VMMRow(title: "None")
                    .background(VMMWindowHitProbe(id: "settings-ports-empty"))
            } else {
                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, entry in
                    if idx > 0 { VMMRowDivider() }
                    forwardRow(entry)
                        .background(VMMWindowHitProbe(id: "settings-ports-row-\(entry.rule.hostPort)"))
                }
            }
        }
    }

    @ViewBuilder
    private var composerRow: some View {
        HStack(spacing: 6) {
            if let target = resolvedTargetMachine {
                Menu {
                    ForEach(library.machines) { machine in
                        Button {
                            targetMachineKey = machine.key
                        } label: {
                            if machine.key == target.key {
                                Label(machine.name, systemImage: "checkmark")
                            } else {
                                Text(machine.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(target.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .vmmGlassCapsule(interactive: true)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            TextField("Mac Port", text: $newHostPort)
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .vmmGlassInput(cornerRadius: 9, height: 26, focused: hostPortFocused)
                .focused($hostPortFocused)
                .onSubmit { addForward() }

            Image(systemName: "arrow.right")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField("VM Port", text: $newGuestPort)
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .vmmGlassInput(cornerRadius: 9, height: 26, focused: guestPortFocused)
                .focused($guestPortFocused)
                .onSubmit { addForward() }

            Button("Add") {
                addForward()
            }
            .controlSize(.small)
            .vmmGlassProminentButtonStyle()
            .disabled(!canAddForward)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.05))
    }

    @ViewBuilder
    private func forwardRow(_ entry: MachineForwardEntry) -> some View {
        let vmState = runState(for: entry.machine)
        let activeRule = entry.rule.enabled && entry.machinePluginOn
        let editMac = editingKey == EditingRuleKey(disk: entry.machine.disk, hostPort: entry.rule.hostPort, side: .mac)
        let editVM  = editingKey == EditingRuleKey(disk: entry.machine.disk, hostPort: entry.rule.hostPort, side: .vm)

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    if editMac {
                        inlinePortField(disk: entry.machine.disk, originalHostPort: entry.rule.hostPort, side: .mac)
                    } else {
                        portChip(text: "\(entry.rule.hostPort)", secondary: false) {
                            beginInlineEdit(entry: entry, side: .mac)
                        }
                    }

                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if editVM {
                        inlinePortField(disk: entry.machine.disk, originalHostPort: entry.rule.hostPort, side: .vm)
                    } else {
                        portChip(text: "\(entry.rule.guestPort)", secondary: true) {
                            beginInlineEdit(entry: entry, side: .vm)
                        }
                    }
                }
                .monospacedDigit()
                .opacity(activeRule ? 1.0 : 0.45)

                Text(entry.machine.name)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            VMMRowIconButton(systemImage: "arrow.up.right", help: "Open in Browser") {
                openInBrowser(hostPort: entry.rule.hostPort)
            }

            Toggle(
                "",
                isOn: Binding(
                    get: { entry.rule.enabled },
                    set: { on in setRuleEnabled(disk: entry.machine.disk, hostPort: entry.rule.hostPort, enabled: on) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .background(VMMWindowHitProbe(id: "settings-ports-switch-\(entry.machine.name)-\(entry.rule.hostPort)"))

            VMMRowIconButton(systemImage: "minus", help: "Remove", destructive: true) {
                pendingRemove = entry
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .contextMenu {
            Button("Open in Browser") {
                openInBrowser(hostPort: entry.rule.hostPort)
            }
            Button("Copy Local URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("http://127.0.0.1:\(entry.rule.hostPort)", forType: .string)
            }
            if !entry.machinePluginOn {
                Button("Enable for “\(entry.machine.name)”") {
                    enablePortsPlugin(for: entry.machine)
                }
            } else if vmState == .paused {
                Button("Resume “\(entry.machine.name)”") {
                    bootMachine(entry.machine)
                }
            } else if vmState == .stopped {
                Button("Start “\(entry.machine.name)”") {
                    bootMachine(entry.machine)
                }
            }
            Divider()
            Button("Remove…", role: .destructive) {
                pendingRemove = entry
            }
        }
    }

    @ViewBuilder
    private func detectedSection(_ entries: [MachineDetectedEntry]) -> some View {
        VMMSection("Detected") {
            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { VMMRowDivider() }
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: MachinePortsView.detectedPortLabel(item.port))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                        Text(item.machine.name)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("Forward") {
                        quickForwardDetected(machine: item.machine, port: item.port)
                    }
                    .controlSize(.small)
                    .vmmGlassButtonStyle()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    private func portChip(text: String, secondary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(secondary ? .secondary : .primary)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))
                )
        }
        .buttonStyle(.plain)
        .help(secondary ? "Edit VM Port" : "Edit Mac Port")
    }

    @ViewBuilder
    private func inlinePortField(disk: String, originalHostPort: Int, side: EditingPortSide) -> some View {
        let key = EditingRuleKey(disk: disk, hostPort: originalHostPort, side: side)
        TextField("", text: $inlinePortDraft)
            .font(.system(size: 11.5, design: .monospaced))
            .monospacedDigit()
            .vmmGlassInput(cornerRadius: 6, height: 22, focused: inlinePortFocused)
            .frame(width: 56)
            .focused($inlinePortFocused)
            .onSubmit { commitInlinePortEdit(key: key) }
            .onKeyPress(.escape) {
                cancelInlineEdit()
                return .handled
            }
            .onChange(of: inlinePortFocused) { _, focused in
                if !focused && editingKey == key {
                    commitInlinePortEdit(key: key)
                }
            }
    }

    // MARK: - Actions & Persistence

    private func ensureValidTargetMachine() {
        if let resolved = resolvedTargetMachine {
            targetMachineKey = resolved.key
        }
    }

    private func reloadAll() {
        globalPortsEnabled = VMMPluginsBridge.isToolInstalledGlobally(.ports)
        var nextRules: [String: [PortForwardItem]] = [:]
        var nextPluginOn: [String: Bool] = [:]
        for m in library.machines {
            nextRules[m.disk] = Worker.ports(disk: URL(fileURLWithPath: m.disk))
            nextPluginOn[m.disk] = VMMPluginsBridge.isToolEnabled(.ports, for: m.disk)
        }
        rulesByDisk = nextRules
        machinePluginByDisk = nextPluginOn

        if let currentEdit = editingKey,
           !(nextRules[currentEdit.disk]?.contains(where: { $0.hostPort == currentEdit.hostPort }) ?? false) {
            cancelInlineEdit()
        }
    }

    private func probeAllRunningMachines() {
        guard globalPortsEnabled, (windowBox.window?.isVisible ?? true) else { return }
        for m in library.machines {
            let s = library.session(for: m.disk)
            let isRunning = !s.stopped && !s.paused && !s.starting && !s.stopping
            guard isRunning, s.sshReady,
                  let ip = s.ip?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ip.isEmpty else {
                if !isRunning, detectedByDisk[m.disk] != nil {
                    detectedByDisk.removeValue(forKey: m.disk)
                }
                continue
            }
            guard !probingDisks.contains(m.disk) else { continue }
            let targetDisk = m.disk
            probingDisks.insert(targetDisk)
            MachinePortsView.probeListeningGuestPorts(disk: targetDisk, ip: ip) { ports in
                self.probingDisks.remove(targetDisk)
                if self.detectedByDisk[targetDisk] != ports {
                    self.detectedByDisk[targetDisk] = ports
                }
            }
        }
    }

    private func commit(disk: String, updated: [PortForwardItem]) -> Bool {
        guard !disk.isEmpty else { return false }
        let s = library.session(for: disk)
        let isRunning = !s.stopped && !s.paused && !s.starting && !s.stopping
        let (saved, err) = Worker.savePorts(
            disk: URL(fileURLWithPath: disk),
            items: updated,
            checkHost: isRunning
        )
        if let err {
            errorMessage = err
            return false
        }
        rulesByDisk[disk] = saved
        NotificationCenter.default.post(name: .vmmPortsChanged, object: disk)
        return true
    }

    private func activeOwnerInLibrary(of hostPort: Int, excludingDisk: String) -> PortForwardConflictOwner? {
        PortForwardConflict.activeOwner(of: hostPort, excludingDisk: excludingDisk)
    }

    private func addForward() {
        guard let target = resolvedTargetMachine else { return }
        let hpText = newHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let gpText = newGuestPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hp = Int(hpText), (1...65535).contains(hp) else {
            NSSound.beep()
            return
        }
        let gp: Int
        if gpText.isEmpty {
            gp = hp
        } else if let parsed = Int(gpText), (1...65535).contains(parsed) {
            gp = parsed
        } else {
            NSSound.beep()
            return
        }
        var updated = rulesByDisk[target.disk] ?? []
        if updated.contains(where: { $0.hostPort == hp }) {
            NSSound.beep()
            return
        }
        let shouldEnable = (activeOwnerInLibrary(of: hp, excludingDisk: target.disk) == nil)
        updated.append(PortForwardItem(hostPort: hp, guestPort: gp, label: "", enabled: shouldEnable))
        if commit(disk: target.disk, updated: updated) {
            addingForward = false
            resetComposer()
        }
    }

    private func resetComposer() {
        newHostPort = ""
        newGuestPort = ""
    }

    private func beginInlineEdit(entry: MachineForwardEntry, side: EditingPortSide) {
        addingForward = false
        resetComposer()
        editingKey = EditingRuleKey(disk: entry.machine.disk, hostPort: entry.rule.hostPort, side: side)
        inlinePortDraft = side == .mac ? "\(entry.rule.hostPort)" : "\(entry.rule.guestPort)"
        DispatchQueue.main.async { inlinePortFocused = true }
    }

    private func cancelInlineEdit() {
        editingKey = nil
        inlinePortDraft = ""
    }

    private func commitInlinePortEdit(key: EditingRuleKey) {
        let raw = inlinePortDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelInlineEdit()
        guard let parsed = Int(raw), (1...65535).contains(parsed) else {
            NSSound.beep()
            return
        }
        var updated = rulesByDisk[key.disk] ?? []
        guard let idx = updated.firstIndex(where: { $0.hostPort == key.hostPort }) else { return }
        if key.side == .mac {
            if parsed == key.hostPort { return }
            if updated.contains(where: { $0.hostPort == parsed }) {
                NSSound.beep()
                return
            }
            updated[idx].hostPort = parsed
            if updated[idx].enabled,
               let owner = activeOwnerInLibrary(of: parsed, excludingDisk: key.disk) {
                updated[idx].enabled = false
                if commit(disk: key.disk, updated: updated) {
                    let targetName = library.machines.first(where: { $0.disk == key.disk })?.name
                    inUseNotice = PortForwardInUseNotice(
                        hostPort: parsed,
                        ownerMachineName: owner.machineName,
                        targetMachineName: targetName
                    )
                }
                return
            }
        } else {
            if parsed == updated[idx].guestPort { return }
            updated[idx].guestPort = parsed
        }
        _ = commit(disk: key.disk, updated: updated)
    }

    private func setRuleEnabled(disk: String, hostPort: Int, enabled: Bool) {
        if enabled, let owner = activeOwnerInLibrary(of: hostPort, excludingDisk: disk) {
            let targetName = library.machines.first(where: { $0.disk == disk })?.name
            inUseNotice = PortForwardInUseNotice(
                hostPort: hostPort,
                ownerMachineName: owner.machineName,
                targetMachineName: targetName
            )
            return
        }
        var updated = rulesByDisk[disk] ?? []
        guard let idx = updated.firstIndex(where: { $0.hostPort == hostPort }) else { return }
        updated[idx].enabled = enabled
        _ = commit(disk: disk, updated: updated)
    }

    private func removeRule(disk: String, hostPort: Int) {
        if editingKey?.disk == disk && editingKey?.hostPort == hostPort {
            cancelInlineEdit()
        }
        let updated = (rulesByDisk[disk] ?? []).filter { $0.hostPort != hostPort }
        _ = commit(disk: disk, updated: updated)
    }

    private func quickForwardDetected(machine: Machine, port: Int) {
        var updated = rulesByDisk[machine.disk] ?? []
        if updated.contains(where: { $0.hostPort == port }) {
            NSSound.beep()
            return
        }
        let shouldEnable = (activeOwnerInLibrary(of: port, excludingDisk: machine.disk) == nil)
        updated.append(PortForwardItem(hostPort: port, guestPort: port, label: "", enabled: shouldEnable))
        _ = commit(disk: machine.disk, updated: updated)
    }

    private func bootMachine(_ machine: Machine) {
        library.session(for: machine.disk).bootDisk(machine.disk, pointer: true)
        sessionTick &+= 1
    }

    private func enablePortsPlugin(for machine: Machine) {
        do {
            PortForwardConflict.pauseConflictingRulesBeforePluginEnable(on: machine.disk)
            try VMMPluginsBridge.setToolEnabled(.ports, enabled: true, disk: machine.disk)
            reloadAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openInBrowser(hostPort: Int) {
        guard let url = URL(string: "http://127.0.0.1:\(hostPort)") else { return }
        NSWorkspace.shared.open(url)
    }
}
