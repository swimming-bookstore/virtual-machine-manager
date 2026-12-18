import SwiftUI
import Combine
import AppKit

/// All panes available in the right-side Inspector (`docs/ui-spec.md` §3.5).
/// Only `.settings` is built-in (`isPluginTool == false`); all 7 other bundled tools are Plugins (`isPluginTool == true`).
enum MachineSideTool: String, CaseIterable, Identifiable, Hashable {
    case shell
    case backups
    case checkpoints
    case updates
    case ports
    case shares
    case memory
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shell: return "Terminal"
        case .backups: return "Backups"
        case .checkpoints: return "Checkpoints"
        case .updates: return "Updates"
        case .ports: return "Port Forwards"
        case .shares: return "Shared Folders"
        case .memory: return "Memory"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .shell: return "terminal"
        case .backups: return "archivebox"
        case .checkpoints: return "clock.arrow.circlepath"
        case .updates: return "arrow.triangle.2.circlepath"
        case .ports: return "link"
        case .shares: return "folder"
        case .memory: return "brain"
        case .settings: return "gearshape"
        }
    }

    /// Menu bar & Jump-Bar keyboard shortcut digit (`⌥⌘1`–`⌥⌘8`).
    var shortcutDigit: Character {
        switch self {
        case .shell: return "1"
        case .backups: return "2"
        case .checkpoints: return "3"
        case .updates: return "4"
        case .ports: return "5"
        case .shares: return "6"
        case .memory: return "7"
        case .settings: return "8"
        }
    }

    var shortcutDisplay: String {
        "⌥⌘\(String(shortcutDigit))"
    }

    /// Only `.settings` is built-in; all 7 other bundled tools are plugins.
    var isPluginTool: Bool {
        self != .settings
    }

    var isRustBackedPlugin: Bool {
        switch self {
        case .memory, .shares, .ports, .checkpoints:
            return true
        case .shell, .backups, .updates, .settings:
            return false
        }
    }

    var pluginID: String? {
        switch self {
        case .shell: return "vmm-terminal"
        case .backups: return "vmm-backups"
        case .checkpoints: return "vmm-checkpoints"
        case .updates: return "vmm-updates"
        case .ports: return "vmm-ports"
        case .shares: return "vmm-share"
        case .memory: return "vmm-memory"
        case .settings: return nil
        }
    }

    static func fromPluginID(_ id: String) -> MachineSideTool? {
        switch id {
        case "vmm-terminal": return .shell
        case "vmm-backups": return .backups
        case "vmm-checkpoints": return .checkpoints
        case "vmm-updates": return .updates
        case "vmm-ports": return .ports
        case "vmm-share": return .shares
        case "vmm-memory": return .memory
        default: return nil
        }
    }

    static let bundledPluginOrder: [MachineSideTool] = [
        .shell, .backups, .checkpoints, .updates, .ports, .shares, .memory
    ]

    static let menuOrder: [MachineSideTool] = [
        .shell, .backups, .checkpoints, .updates, .ports, .shares, .memory, .settings
    ]

    static func visibleCases(
        shellEnabled: Bool = true,
        backupsEnabled: Bool = true,
        checkpointsEnabled: Bool = true,
        updatesEnabled: Bool = true,
        portsEnabled: Bool = true,
        sharesEnabled: Bool = true,
        memoryEnabled: Bool = true
    ) -> [MachineSideTool] {
        var out: [MachineSideTool] = []
        if shellEnabled { out.append(.shell) }
        if backupsEnabled { out.append(.backups) }
        if checkpointsEnabled { out.append(.checkpoints) }
        if updatesEnabled { out.append(.updates) }
        if portsEnabled { out.append(.ports) }
        if sharesEnabled { out.append(.shares) }
        if memoryEnabled { out.append(.memory) }
        out.append(.settings)
        return out
    }
}

enum MemoryFileTab: String, CaseIterable, Identifiable {
    case memory = "MEMORY.md"
    case soul = "SOUL.md"
    case skills = "skills/"
    case daily = "daily/"

    var id: String { rawValue }
}

/// One terminal session sub-tab inside the Terminal tool.
struct MachineTerminalSubtab: Identifiable, Equatable {
    let id: UUID
    let shellSlot: ShellSlot

    static func == (lhs: MachineTerminalSubtab, rhs: MachineTerminalSubtab) -> Bool {
        lhs.id == rhs.id && lhs.shellSlot === rhs.shellSlot
    }
}

/// Per-machine inspector state: selected tool (or custom plugin), Terminal sub-tabs, shared stores, and bar-driven composers.
final class MachineSideTabs: ObservableObject {
    @Published private(set) var selectedTool: MachineSideTool
    @Published private(set) var selectedCustomPluginID: String? = nil
    @Published private(set) var lastSelectedPlugin: MachineSideTool? = nil
    @Published private(set) var terminalSubtabs: [MachineTerminalSubtab] = []
    @Published var activeTerminalSubtabID: UUID? = nil

    // 42pt Header Bar -> Embedded Row 1 Composer state
    @Published var addingCheckpoint: Bool = false
    @Published var addingShare: Bool = false
    @Published var memorySelectedTab: MemoryFileTab = .memory
    @Published var addingMemorySkill: Bool = false
    @Published var memoryDirPath: String = ""

    let aptSlot: AptSlot
    let backupStore = BackupChannelStore()

    private var disk: String

    init(disk: String = "", initialShell: ShellSession? = nil, initialTool: MachineSideTool = .shell) {
        self.disk = disk
        self.aptSlot = AptSlot(AptRunnerStore(disk: disk))
        if let initialShell {
            selectedTool = .shell
            let subtab = MachineTerminalSubtab(id: UUID(), shellSlot: ShellSlot(initialShell))
            terminalSubtabs = [subtab]
            activeTerminalSubtabID = subtab.id
        } else {
            selectedTool = initialTool
            if initialTool.isPluginTool {
                lastSelectedPlugin = initialTool
            }
        }
    }

    var activeTerminalSubtab: MachineTerminalSubtab? {
        if let activeTerminalSubtabID,
           let match = terminalSubtabs.first(where: { $0.id == activeTerminalSubtabID }) {
            return match
        }
        return terminalSubtabs.first
    }

    var activeShellSlot: ShellSlot? {
        activeTerminalSubtab?.shellSlot
    }

    var shellSessions: [ShellSession] {
        terminalSubtabs.map { $0.shellSlot.session }
    }

    var primaryShellSession: ShellSession? {
        activeShellSlot?.session
    }

    func selectTool(_ tool: MachineSideTool) {
        selectedCustomPluginID = nil
        if tool == .shell && terminalSubtabs.isEmpty {
            ensureInitialTerminalSubtab()
        }
        if tool.isPluginTool {
            lastSelectedPlugin = tool
        }
        if selectedTool != tool {
            selectedTool = tool
        }
    }

    func selectCustomPlugin(_ pluginID: String) {
        selectedCustomPluginID = pluginID
    }

    @discardableResult
    func addTerminalSubtab(session: ShellSession? = nil) -> MachineTerminalSubtab {
        selectedCustomPluginID = nil
        selectedTool = .shell
        let subtab = MachineTerminalSubtab(id: UUID(), shellSlot: ShellSlot(session ?? ShellSession(disk: disk)))
        terminalSubtabs.append(subtab)
        activeTerminalSubtabID = subtab.id
        return subtab
    }

    func selectTerminalSubtab(_ id: UUID) {
        guard terminalSubtabs.contains(where: { $0.id == id }) else { return }
        activeTerminalSubtabID = id
    }

    /// Closes one Terminal session. Closing the last one leaves a fresh session, so Terminal is never empty.
    func closeTerminalSubtab(_ id: UUID) {
        guard let index = terminalSubtabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = terminalSubtabs.remove(at: index)
        removed.shellSlot.session.disconnect()
        if terminalSubtabs.isEmpty {
            ensureInitialTerminalSubtab()
        } else if activeTerminalSubtabID == id {
            activeTerminalSubtabID = terminalSubtabs[min(index, terminalSubtabs.count - 1)].id
        }
    }

    @discardableResult
    func ensureTerminalSession() -> ShellSession {
        if let existing = primaryShellSession {
            return existing
        }
        return ensureInitialTerminalSubtab().shellSlot.session
    }

    @discardableResult
    private func ensureInitialTerminalSubtab() -> MachineTerminalSubtab {
        let subtab = MachineTerminalSubtab(id: UUID(), shellSlot: ShellSlot(ShellSession(disk: disk)))
        terminalSubtabs = [subtab]
        activeTerminalSubtabID = subtab.id
        return subtab
    }

    func retarget(_ newDisk: String) {
        disk = newDisk
        for session in shellSessions {
            session.retarget(newDisk)
        }
        aptSlot.session.retarget(newDisk)
    }

    func stopAllForGuestHalt(paused: Bool = false) {
        for session in shellSessions {
            session.stopForGuestHalt(paused: paused)
        }
        aptSlot.session.stopForGuestHalt()
    }

    func disconnectAll() {
        for session in shellSessions {
            session.disconnect()
        }
        aptSlot.session.stopAndRelease()
        backupStore.disconnect()
    }
}

typealias SideTabsSlot = ObjectSlot<MachineSideTabs>

extension ObjectSlot where Session == MachineSideTabs {
    convenience init() { self.init(MachineSideTabs()) }
}

/// Visibility and width state for the right-side Inspector (`340pt` default).
struct MachineSidePanelState: Equatable {
    static let defaultWidth: CGFloat = 340
    static let minWidth: CGFloat = 320
    static let maxWidth: CGFloat = 640
    static let minMainWidth: CGFloat = 320

    var isPresented: Bool = false
    var width: CGFloat = defaultWidth

    func clampedWidth(for containerWidth: CGFloat) -> CGFloat {
        CGFloat(vmm_clamped_panel_width(
            Double(width),
            Double(containerWidth),
            Double(Self.minWidth),
            Double(Self.maxWidth),
            Double(Self.minMainWidth)
        ))
    }

    mutating func toggle() {
        isPresented.toggle()
    }

    mutating func hide() {
        isPresented = false
    }
}

// MARK: - Right Inspector Shell (`42pt` [ Tool ▾ ] Jump-Bar + Bar Actions + Stationary Switch)

struct MachineSidePanel: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool = false
    var ip: String? = nil
    var sshReady: Bool = false
    @ObservedObject var tabsSlot: SideTabsSlot
    @Binding var panel: MachineSidePanelState
    var onStartMachine: (() -> Void)? = nil

    private var tabs: MachineSideTabs { tabsSlot.session }

    var body: some View {
        MachineSidePanelContent(
            disk: disk,
            running: running,
            paused: paused,
            transitioning: transitioning,
            ip: ip,
            sshReady: sshReady,
            tabs: tabs,
            panel: $panel,
            onStartMachine: onStartMachine
        )
    }
}

private struct MachineSidePanelContent: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool
    var ip: String?
    var sshReady: Bool
    @ObservedObject var tabs: MachineSideTabs
    @Binding var panel: MachineSidePanelState
    var onStartMachine: (() -> Void)?

    @State private var builtInEntries: [VMMBuiltInPluginEntry] = []
    @State private var customPlugins: [VMMPluginItem] = []
    @State private var pluginError: String? = nil

    private var visibleBundledPlugins: [VMMBuiltInPluginEntry] {
        builtInEntries.filter(\.globalEnabled)
    }

    private var visibleCustomPlugins: [VMMPluginItem] {
        customPlugins.filter(\.globalEnabled)
    }

    private var activeCustomPlugin: VMMPluginItem? {
        guard let customID = tabs.selectedCustomPluginID else { return nil }
        return visibleCustomPlugins.first { $0.id == customID }
    }

    private var activeTitle: String {
        if let custom = activeCustomPlugin { return custom.name }
        return tabs.selectedTool.title
    }

    private var activeIcon: String {
        if activeCustomPlugin != nil { return "puzzlepiece.extension" }
        return tabs.selectedTool.systemImage
    }

    private var isActiveToolPlugin: Bool {
        if activeCustomPlugin != nil { return true }
        return tabs.selectedTool.isPluginTool
    }

    private var isActiveToolEnabledOnVM: Bool {
        if let custom = activeCustomPlugin {
            return custom.enabled
        }
        guard tabs.selectedTool.isPluginTool else { return true }
        if let entry = builtInEntries.first(where: { $0.tool == tabs.selectedTool }) {
            return entry.enabled
        }
        return VMMPluginsBridge.isToolEnabled(tabs.selectedTool, for: disk)
    }

    private var resolvedMemoryDir: String {
        if !tabs.memoryDirPath.isEmpty { return tabs.memoryDirPath }
        guard !disk.isEmpty else { return "" }
        return URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .appendingPathComponent("memory")
            .path
    }

    private func refreshPluginState() {
        builtInEntries = VMMPluginsBridge.builtInPluginEntries(disk: disk.isEmpty ? nil : disk)
        customPlugins = VMMPluginsBridge.installedCustomPlugins(disk: disk.isEmpty ? nil : disk)

        if let customID = tabs.selectedCustomPluginID {
            if !visibleCustomPlugins.contains(where: { $0.id == customID }) {
                let fallback = visibleBundledPlugins.first?.tool ?? .settings
                tabs.selectTool(fallback)
            }
            return
        }

        if tabs.selectedTool.isPluginTool {
            let globallyOn = builtInEntries.first(where: { $0.tool == tabs.selectedTool })?.globalEnabled ?? true
            if !globallyOn {
                let fallback = visibleBundledPlugins.first?.tool ?? .settings
                tabs.selectTool(fallback)
            }
        }
    }

    private func setActivePluginVMEnabled(_ on: Bool) {
        do {
            if let custom = activeCustomPlugin {
                _ = try VMMPluginsBridge.setEnabled(id: custom.id, enabled: on, disk: disk.isEmpty ? nil : disk)
            } else if tabs.selectedTool.isPluginTool {
                try VMMPluginsBridge.setToolEnabled(tabs.selectedTool, enabled: on, disk: disk.isEmpty ? nil : disk)
                if !on {
                    switch tabs.selectedTool {
                    case .checkpoints: tabs.addingCheckpoint = false
                    case .shares: tabs.addingShare = false
                    case .memory: tabs.addingMemorySkill = false
                    default: break
                    }
                }
            }
            refreshPluginState()
        } catch {
            pluginError = error.localizedDescription
            refreshPluginState()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if panel.isPresented {
                inspectorHeaderBar
                Divider()
                toolBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: [])
        .onAppear {
            refreshPluginState()
            if panel.isPresented && tabs.selectedTool == .shell && tabs.selectedCustomPluginID == nil {
                tabs.ensureTerminalSession()
            }
        }
        .onChange(of: disk) { _, _ in
            tabs.addingCheckpoint = false
            tabs.addingShare = false
            tabs.addingMemorySkill = false
            tabs.memoryDirPath = ""
            refreshPluginState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            refreshPluginState()
        }
        .onChange(of: panel.isPresented) { _, presented in
            if presented && tabs.selectedTool == .shell && tabs.selectedCustomPluginID == nil {
                tabs.ensureTerminalSession()
            }
        }
        .onChange(of: tabs.selectedTool) { _, tool in
            if panel.isPresented && tool == .shell && tabs.selectedCustomPluginID == nil {
                tabs.ensureTerminalSession()
            }
        }
        .alert(
            "Plugin Error",
            isPresented: Binding(
                get: { pluginError != nil },
                set: { if !$0 { pluginError = nil } }
            ),
            presenting: pluginError
        ) { _ in
            Button("OK", role: .cancel) { pluginError = nil }
        } message: { msg in
            Text(msg)
        }
    }

    // MARK: - 42pt Unified Inspector Header Bar

    private var inspectorHeaderBar: some View {
        let isOn = isActiveToolEnabledOnVM
        return HStack(spacing: 6) {
            // Leading Jump-Bar Menu: [ <Icon> <Tool Title> ▾ ]
            Menu {
                ForEach(visibleBundledPlugins) { entry in
                    let isSelected = activeCustomPlugin == nil && tabs.selectedTool == entry.tool
                    Button {
                        tabs.selectTool(entry.tool)
                    } label: {
                        Label(
                            entry.enabled ? "\(entry.title)  \(entry.tool.shortcutDisplay)" : "\(entry.title)  Off",
                            systemImage: isSelected ? "checkmark" : entry.systemImage
                        )
                    }
                }

                ForEach(visibleCustomPlugins) { custom in
                    let isSelected = activeCustomPlugin?.id == custom.id
                    Button {
                        tabs.selectCustomPlugin(custom.id)
                    } label: {
                        Label(
                            custom.enabled ? custom.name : "\(custom.name)  Off",
                            systemImage: isSelected ? "checkmark" : "puzzlepiece.extension"
                        )
                    }
                }

                Divider()

                Button {
                    tabs.selectTool(.settings)
                } label: {
                    Label(
                        "Settings  \(MachineSideTool.settings.shortcutDisplay)",
                        systemImage: (activeCustomPlugin == nil && tabs.selectedTool == .settings) ? "checkmark" : "gearshape"
                    )
                }

                SettingsLink {
                    Label("Plugins…", systemImage: "puzzlepiece.extension")
                }
            } label: {
                Label(activeTitle, systemImage: activeIcon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 28)
            .vmmGlassCapsule(interactive: true)
            .help("Select Inspector Tool")
            .accessibilityLabel("Inspector Tool: \(activeTitle)")

            Spacer(minLength: 4)

            // Trailing Cluster: Contextual Bar Actions + Stationary Per-VM Switch
            HStack(spacing: 6) {
                VMMGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        contextualBarActions(isOn: isOn)
                    }
                }

                if isActiveToolPlugin {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { isOn },
                            set: { setActivePluginVMEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(disk.isEmpty)
                    .help("Enable \(activeTitle) for this virtual machine")
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    @ViewBuilder
    private func contextualBarActions(isOn: Bool) -> some View {
        if let custom = activeCustomPlugin {
            if isOn, !custom.dir.isEmpty {
                VMMBarIconButton(systemImage: "folder", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: custom.dir)])
                }
            }
        } else {
            switch tabs.selectedTool {
            case .shell:
                if isOn {
                    VMMBarIconButton(systemImage: "plus", help: "New Terminal Tab") {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            _ = tabs.addTerminalSubtab()
                        }
                    }
                    SidePanelOpenTerminalAppButton(
                        disk: disk,
                        running: running,
                        paused: paused,
                        transitioning: transitioning,
                        ip: ip,
                        sshReady: sshReady,
                        tabs: tabs,
                        onStartMachine: onStartMachine
                    )
                    if let shellSlot = tabs.activeShellSlot {
                        SidePanelReconnectButton(disk: disk, running: running, paused: paused, ip: ip, slot: shellSlot)
                    }
                }
            case .checkpoints:
                if isOn {
                    VMMBarIconButton(
                        systemImage: tabs.addingCheckpoint ? "xmark" : "plus",
                        help: tabs.addingCheckpoint ? "Cancel" : "New Checkpoint",
                        disabled: disk.isEmpty || transitioning
                    ) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            tabs.addingCheckpoint.toggle()
                        }
                    }
                }
            case .shares:
                if isOn {
                    VMMBarIconButton(
                        systemImage: tabs.addingShare ? "xmark" : "plus",
                        help: tabs.addingShare ? "Cancel" : "Add Shared Folder",
                        disabled: disk.isEmpty
                    ) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            tabs.addingShare.toggle()
                        }
                    }
                }
            case .memory:
                if isOn {
                    if tabs.memorySelectedTab == .skills {
                        VMMBarIconButton(
                            systemImage: tabs.addingMemorySkill ? "xmark" : "plus",
                            help: tabs.addingMemorySkill ? "Cancel" : "New Skill",
                            disabled: disk.isEmpty
                        ) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                tabs.addingMemorySkill.toggle()
                            }
                        }
                    }
                    VMMBarIconButton(
                        systemImage: "folder",
                        help: "Show in Finder",
                        disabled: resolvedMemoryDir.isEmpty
                    ) {
                        let dir = resolvedMemoryDir
                        guard !dir.isEmpty else { return }
                        let url = URL(fileURLWithPath: dir)
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            case .settings:
                if running || paused || transitioning {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .help("Stop VM to edit hardware")
                }
                VMMBarIconButton(
                    systemImage: "folder",
                    help: "Show in Finder",
                    disabled: disk.isEmpty
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: disk)])
                }
            case .backups, .updates, .ports:
                EmptyView()
            }
        }
    }

    // MARK: - Tool Body

    @ViewBuilder
    private var toolBody: some View {
        if isActiveToolPlugin && !isActiveToolEnabledOnVM {
            VStack {
                Spacer()
                Text("\(activeTitle) Off")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let custom = activeCustomPlugin {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VMMGroup {
                        VMMRow(title: custom.name, value: custom.version)
                    }
                }
                .padding(14)
            }
            .vmmSoftScrollEdge()
        } else {
            switch tabs.selectedTool {
            case .shell:
                VStack(spacing: 0) {
                    if tabs.terminalSubtabs.count > 1 && running && !paused {
                        SidePanelTerminalSubtabBar(tabs: tabs)
                    }
                    if let activeSubtab = tabs.activeTerminalSubtab {
                        MachineShellPane(
                            disk: disk,
                            running: running,
                            paused: paused,
                            transitioning: transitioning,
                            ip: ip,
                            sshReady: sshReady,
                            active: panel.isPresented && tabs.selectedTool == .shell,
                            slot: activeSubtab.shellSlot,
                            onStartMachine: onStartMachine
                        )
                        .id(activeSubtab.id)
                    }
                }
                .background(
                    Color(nsColor: TerminalPalette.background),
                    ignoresSafeAreaEdges: [.bottom, .leading, .trailing]
                )
            case .backups:
                MachineBackupsView(
                    disk: disk,
                    running: running,
                    paused: paused,
                    transitioning: transitioning,
                    sshReady: sshReady,
                    store: tabs.backupStore,
                    onStartMachine: onStartMachine
                )
            case .checkpoints:
                MachineCheckpointsView(
                    disk: disk,
                    running: running,
                    paused: paused,
                    transitioning: transitioning,
                    addingCheckpoint: $tabs.addingCheckpoint
                )
            case .updates:
                MachineUpdatesView(
                    disk: disk,
                    running: running,
                    paused: paused,
                    transitioning: transitioning,
                    ip: ip,
                    sshReady: sshReady,
                    slot: tabs.aptSlot,
                    onStartMachine: onStartMachine
                )
            case .ports:
                MachinePortsView(
                    disk: disk,
                    running: running,
                    paused: paused,
                    ip: ip,
                    sshReady: sshReady
                )
            case .shares:
                MachineSharesView(
                    disk: disk,
                    addingFolder: $tabs.addingShare
                )
            case .memory:
                MachineMemoryView(
                    disk: disk,
                    selectedTab: $tabs.memorySelectedTab,
                    addingSkill: $tabs.addingMemorySkill,
                    envDirPath: $tabs.memoryDirPath
                )
            case .settings:
                MachineSettings(
                    disk: disk,
                    running: running,
                    paused: paused,
                    transitioning: transitioning
                )
            }
        }
    }
}

/// Bar icon button that opens the guest in Terminal.app, starting the machine first when needed.
private struct SidePanelOpenTerminalAppButton: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool
    var ip: String?
    var sshReady: Bool
    @ObservedObject var tabs: MachineSideTabs
    var onStartMachine: (() -> Void)?

    @State private var waiting = false
    @State private var sawStarting = false

    private var activeIP: String? {
        GuestSSH.activeIP(running: running, paused: paused, primary: ip, fallback: tabs.primaryShellSession?.ip)
    }

    private func openIfReady() {
        guard waiting, running, !paused, let resolvedIP = activeIP else { return }
        waiting = false
        sawStarting = false
        GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: resolvedIP)
    }

    var body: some View {
        Group {
            if waiting {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 26, height: 26)
            } else {
                VMMBarIconButton(
                    systemImage: "arrow.up.right",
                    help: "Open in Terminal.app",
                    disabled: disk.isEmpty
                ) {
                    if running && !paused, let resolvedIP = activeIP {
                        waiting = false
                        sawStarting = false
                        GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: resolvedIP)
                    } else {
                        waiting = true
                        sawStarting = false
                        onStartMachine?()
                    }
                }
            }
        }
        .onChange(of: disk) { _, _ in
            waiting = false
            sawStarting = false
        }
        .onChange(of: activeIP) { _, _ in openIfReady() }
        .onChange(of: running) { _, _ in openIfReady() }
        .onChange(of: paused) { _, _ in openIfReady() }
        .onChange(of: sshReady) { _, _ in openIfReady() }
        .onChange(of: transitioning) { wasTransitioning, isTransitioning in
            guard waiting else { return }
            if !wasTransitioning && isTransitioning {
                sawStarting = true
            } else if wasTransitioning && !isTransitioning && sawStarting && !running {
                waiting = false
                sawStarting = false
            }
        }
    }
}

private struct SidePanelReconnectButton: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var ip: String?
    @ObservedObject var slot: ShellSlot

    private var shell: ShellSession { slot.session }
    private var activeIP: String? {
        GuestSSH.activeIP(running: running, paused: paused, primary: ip, fallback: shell.ip)
    }

    var body: some View {
        if running && !paused && !shell.connected && !shell.connecting && (shell.error != nil || shell.exitedRemotely) {
            VMMBarIconButton(systemImage: "arrow.clockwise", help: "Reconnect") {
                shell.connect(disk: disk, ip: activeIP)
            }
        }
    }
}

// MARK: - Auto-Hiding Terminal Sub-Tab Bar (shown only when `terminalSubtabs.count > 1`)

private struct SidePanelTerminalSubtabBar: View {
    @ObservedObject var tabs: MachineSideTabs
    @Namespace private var subtabNamespace

    var body: some View {
        HStack(spacing: 6) {
            VMMGlassContainer(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    subtabStrip
                    ScrollView(.horizontal, showsIndicators: false) {
                        subtabStrip
                    }
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(red: 0.09, green: 0.10, blue: 0.12))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
        }
        .environment(\.colorScheme, .dark)
    }

    private var subtabStrip: some View {
        HStack(spacing: 2) {
            ForEach(tabs.terminalSubtabs) { subtab in
                SidePanelTerminalSubtabItem(
                    subtab: subtab,
                    selected: tabs.activeTerminalSubtab?.id == subtab.id,
                    namespace: subtabNamespace,
                    onSelect: {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                            tabs.selectTerminalSubtab(subtab.id)
                        }
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            tabs.closeTerminalSubtab(subtab.id)
                        }
                    }
                )
            }
        }
        .padding(2.5)
        .background { VMMGlassTabRailBackground() }
    }
}

private struct SidePanelTerminalSubtabItem: View {
    let subtab: MachineTerminalSubtab
    let selected: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                SidePanelShellTabLabel(baseTitle: "Terminal", slot: subtab.shellSlot, selected: selected)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.72))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if selected {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .frame(width: 15, height: 15)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close Terminal Tab")
                .accessibilityLabel("Close Terminal Tab")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, selected ? 4 : 9)
        .frame(height: 22)
        .vmmGlassTabSurface(active: selected, hovered: hovered, id: "terminal-subtab-active", namespace: namespace)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SidePanelShellTabLabel: View {
    let baseTitle: String
    @ObservedObject var slot: ShellSlot
    let selected: Bool

    private var shell: ShellSession { slot.session }

    private var title: String {
        if shell.connected, !shell.shellName.isEmpty {
            return shell.shellName
        }
        return baseTitle
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
            .lineLimit(1)
    }
}

/// Observes the enclosing `NSWindow` width.
struct WindowWidthObserver: NSViewRepresentable {
    static var isSettlingInspector = false
    var inspectorPresented: Bool = false
    var onWidth: (CGFloat) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onWidth = onWidth
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onWidth = onWidth
        nsView.reportWidth()
    }

    final class ObserverView: NSView {
        var onWidth: ((CGFloat) -> Void)?
        private var resizeObserver: NSObjectProtocol?
        private var lastReported: CGFloat = 0

        deinit {
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
                self.resizeObserver = nil
            }
            guard let window else { return }
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.reportWidth()
            }
            reportWidth()
        }

        func reportWidth() {
            guard let window else { return }
            let width = window.contentLayoutRect.width
            guard width > 1, abs(width - lastReported) > 0.5 else { return }
            lastReported = width
            DispatchQueue.main.async { [weak self] in
                self?.onWidth?(width)
            }
        }
    }
}

// MARK: - Unified Plugins Architecture Bridge (7 Bundled Plugins + User-Installed Plugins)

struct VMMPluginItem: Identifiable, Equatable {
    let id: String
    let name: String
    let version: String
    let description: String
    let enabled: Bool
    let globalEnabled: Bool
    let machineEnabled: Bool
    let source: String
    let dir: String
    let dataDir: String

    init?(dict: [String: Any]) {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        self.name = (dict["name"] as? String) ?? id
        self.version = (dict["version"] as? String) ?? "0.1.0"
        self.description = (dict["description"] as? String) ?? ""
        self.enabled = (dict["enabled"] as? Bool) ?? false
        self.globalEnabled = (dict["globalEnabled"] as? Bool) ?? self.enabled
        self.machineEnabled = (dict["machineEnabled"] as? Bool) ?? true
        self.source = (dict["source"] as? String) ?? "user"
        self.dir = (dict["dir"] as? String) ?? ""
        self.dataDir = (dict["dataDir"] as? String) ?? ""
    }
}

struct VMMBuiltInPluginEntry: Identifiable, Equatable {
    let tool: MachineSideTool
    let id: String
    let title: String
    let systemImage: String
    let globalEnabled: Bool
    let machineEnabled: Bool
    let revealPath: String

    var enabled: Bool { globalEnabled && machineEnabled }
}

struct VMMPluginError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum VMMPluginsBridge {
    private static let uiConfigFilename = "ui-plugins.json"

    private static func globalUIConfigURL() -> URL {
        SupportDir.url.appendingPathComponent(uiConfigFilename)
    }

    private static func machineUIConfigURL(for disk: String) -> URL {
        URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .appendingPathComponent(uiConfigFilename)
    }

    private static func loadToggleMap(at url: URL) -> [String: Bool] {
        guard let data = try? Data(contentsOf: url),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Bool] else {
            return [:]
        }
        return dict
    }

    private static func saveToggleMap(_ map: [String: Bool], at url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: map, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    private static func parseReply(_ code: Int32, _ text: String) throws -> [String: Any] {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw VMMPluginError(message: text.isEmpty ? "Plugin operation failed." : text)
        }
        if code != 0 || (obj["event"] as? String) == "error" {
            let detail = (obj["detail"] as? String) ?? "Plugin operation failed."
            throw VMMPluginError(message: detail)
        }
        return obj
    }

    private static func decodePlugins(_ obj: [String: Any]) -> [VMMPluginItem] {
        guard let raw = obj["plugins"] as? [[String: Any]] else { return [] }
        return raw.compactMap(VMMPluginItem.init(dict:))
    }

    static func list(disk: String? = nil) -> [VMMPluginItem] {
        var req: [String: Any] = ["cmd": "plugins", "op": "list"]
        if let disk, !disk.isEmpty {
            req["disk"] = disk
        }
        let (code, text) = RustBridge.call(req)
        guard let obj = try? parseReply(code, text) else { return [] }
        return decodePlugins(obj)
    }

    static func installedCustomPlugins(disk: String? = nil) -> [VMMPluginItem] {
        list(disk: disk).filter { $0.source != "bundled" }
    }

    static func builtInPluginEntries(disk: String? = nil) -> [VMMBuiltInPluginEntry] {
        let rustItems = list(disk: disk)
        let globalUI = loadToggleMap(at: globalUIConfigURL())
        let machineUI: [String: Bool] = {
            guard let disk, !disk.isEmpty else { return [:] }
            return loadToggleMap(at: machineUIConfigURL(for: disk))
        }()
        let fallbackPath = Bundle.main.bundlePath

        return MachineSideTool.bundledPluginOrder.map { tool in
            let pid = tool.pluginID ?? tool.rawValue
            if tool.isRustBackedPlugin, let item = rustItems.first(where: { $0.id == pid }) {
                return VMMBuiltInPluginEntry(
                    tool: tool,
                    id: pid,
                    title: tool.title,
                    systemImage: tool.systemImage,
                    globalEnabled: item.globalEnabled,
                    machineEnabled: item.machineEnabled,
                    revealPath: item.dir.isEmpty ? fallbackPath : item.dir
                )
            } else {
                let gOn = globalUI[pid] ?? true
                let mOn = machineUI[pid] ?? true
                return VMMBuiltInPluginEntry(
                    tool: tool,
                    id: pid,
                    title: tool.title,
                    systemImage: tool.systemImage,
                    globalEnabled: gOn,
                    machineEnabled: mOn,
                    revealPath: fallbackPath
                )
            }
        }
    }

    static func isToolInstalledGlobally(_ tool: MachineSideTool) -> Bool {
        guard tool.isPluginTool, let pid = tool.pluginID else { return true }
        if tool.isRustBackedPlugin {
            return isRustPluginInstalledGlobally(id: pid)
        }
        return loadToggleMap(at: globalUIConfigURL())[pid] ?? true
    }

    static func isToolEnabled(_ tool: MachineSideTool, for disk: String) -> Bool {
        guard tool.isPluginTool, let pid = tool.pluginID else { return true }
        if !isToolInstalledGlobally(tool) { return false }
        guard !disk.isEmpty else { return true }
        if tool.isRustBackedPlugin {
            return isRustPluginEnabled(id: pid, for: disk)
        }
        return loadToggleMap(at: machineUIConfigURL(for: disk))[pid] ?? true
    }

    static func setToolEnabled(_ tool: MachineSideTool, enabled: Bool, disk: String? = nil) throws {
        guard tool.isPluginTool, let pid = tool.pluginID else { return }
        if tool.isRustBackedPlugin {
            _ = try setEnabled(id: pid, enabled: enabled, disk: disk)
            return
        }
        let targetURL: URL
        if let disk, !disk.isEmpty {
            targetURL = machineUIConfigURL(for: disk)
        } else {
            targetURL = globalUIConfigURL()
        }
        var map = loadToggleMap(at: targetURL)
        map[pid] = enabled
        try saveToggleMap(map, at: targetURL)
        NotificationCenter.default.post(name: .vmmPluginsChanged, object: nil)
    }

    private static func isRustPluginInstalledGlobally(id: String) -> Bool {
        guard let found = list().first(where: { $0.id == id }) else { return true }
        return found.globalEnabled
    }

    private static func isRustPluginEnabled(id: String, for disk: String) -> Bool {
        guard !disk.isEmpty else { return false }
        guard let found = list(disk: disk).first(where: { $0.id == id }) else { return true }
        return found.enabled
    }

    static func isMemoryInstalledGlobally() -> Bool { isRustPluginInstalledGlobally(id: "vmm-memory") }
    static func isMemoryEnabled(for disk: String) -> Bool { isRustPluginEnabled(id: "vmm-memory", for: disk) }
    static func isSharesInstalledGlobally() -> Bool { isRustPluginInstalledGlobally(id: "vmm-share") }
    static func isSharesEnabled(for disk: String) -> Bool { isRustPluginEnabled(id: "vmm-share", for: disk) }
    static func isPortsInstalledGlobally() -> Bool { isRustPluginInstalledGlobally(id: "vmm-ports") }
    static func isPortsEnabled(for disk: String) -> Bool { isRustPluginEnabled(id: "vmm-ports", for: disk) }
    static func isCheckpointsInstalledGlobally() -> Bool { isRustPluginInstalledGlobally(id: "vmm-checkpoints") }
    static func isCheckpointsEnabled(for disk: String) -> Bool { isRustPluginEnabled(id: "vmm-checkpoints", for: disk) }

    @discardableResult
    static func setEnabled(id: String, enabled: Bool, disk: String? = nil) throws -> [VMMPluginItem] {
        var req: [String: Any] = [
            "cmd": "plugins",
            "op": "toggle",
            "id": id,
            "enabled": enabled
        ]
        if let disk, !disk.isEmpty {
            req["disk"] = disk
        }
        let (code, text) = RustBridge.call(req)
        let obj = try parseReply(code, text)
        let items = decodePlugins(obj)
        NotificationCenter.default.post(name: .vmmPluginsChanged, object: nil)
        return items
    }

    @discardableResult
    static func install(from url: URL) throws -> [VMMPluginItem] {
        let req: [String: Any] = [
            "cmd": "plugins",
            "op": "install",
            "path": url.path
        ]
        let (code, text) = RustBridge.call(req)
        let obj = try parseReply(code, text)
        let items = decodePlugins(obj)
        NotificationCenter.default.post(name: .vmmPluginsChanged, object: nil)
        return items
    }

    @discardableResult
    static func uninstall(id: String) throws -> [VMMPluginItem] {
        let req: [String: Any] = [
            "cmd": "plugins",
            "op": "uninstall",
            "id": id
        ]
        let (code, text) = RustBridge.call(req)
        let obj = try parseReply(code, text)
        let items = decodePlugins(obj)
        NotificationCenter.default.post(name: .vmmPluginsChanged, object: nil)
        return items
    }

    static func invoke(
        id: String,
        disk: String? = nil,
        args: [String],
        stdin: String? = nil
    ) throws -> [String: Any] {
        var req: [String: Any] = [
            "cmd": "plugins",
            "op": "invoke",
            "id": id,
            "args": args
        ]
        if let disk, !disk.isEmpty {
            req["disk"] = disk
        }
        if let stdin {
            req["stdin"] = stdin
        }
        let (code, text) = RustBridge.call(req)
        let obj = try parseReply(code, text)
        return (obj["data"] as? [String: Any]) ?? [:]
    }
}

// MARK: - App-Wide `Plugins` Window (`⌘,`, `Installed` + `Built-In`)

struct PluginsSettingsView: View {
    @State private var installedPlugins: [VMMPluginItem] = []
    @State private var builtInPlugins: [VMMBuiltInPluginEntry] = []
    @State private var pendingUninstall: VMMPluginItem? = nil
    @State private var errorMessage: String? = nil

    private func reloadAll() {
        installedPlugins = VMMPluginsBridge.installedCustomPlugins()
        builtInPlugins = VMMPluginsBridge.builtInPluginEntries()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VMMSection(
                    "Installed",
                    trailing: {
                        VMMHeaderAddButton(help: "Install Plugin…") {
                            choosePluginFolder()
                        }
                    }
                ) {
                    if installedPlugins.isEmpty {
                        VMMRow(title: "None")
                    } else {
                        ForEach(Array(installedPlugins.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { VMMRowDivider() }
                            installedPluginRow(item)
                        }
                    }
                }

                VMMSection("Built-In") {
                    ForEach(Array(builtInPlugins.enumerated()), id: \.element.id) { idx, entry in
                        if idx > 0 { VMMRowDivider() }
                        builtInPluginRow(entry)
                    }
                }
            }
            .padding(16)
        }
        .vmmSoftScrollEdge()
        .frame(minWidth: 384, idealWidth: 400, minHeight: 340, idealHeight: 420)
        .onAppear { reloadAll() }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            reloadAll()
        }
        .alert(
            pendingUninstall.map { "Uninstall “\($0.name)”?" } ?? "Uninstall Plugin?",
            isPresented: Binding(
                get: { pendingUninstall != nil },
                set: { if !$0 { pendingUninstall = nil } }
            ),
            presenting: pendingUninstall
        ) { target in
            Button("Cancel", role: .cancel) { pendingUninstall = nil }
            Button("Uninstall", role: .destructive) {
                pendingUninstall = nil
                do {
                    _ = try VMMPluginsBridge.uninstall(id: target.id)
                    reloadAll()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } message: { _ in
            Text("Remove this plugin from Virtual Machine Manager?")
        }
        .alert(
            "Plugin Error",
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

    @ViewBuilder
    private func installedPluginRow(_ item: VMMPluginItem) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(item.globalEnabled ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(item.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(item.version)
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .opacity(item.globalEnabled ? 1.0 : 0.5)

            Spacer(minLength: 8)

            if !item.dir.isEmpty {
                VMMRowIconButton(systemImage: "folder", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.dir)])
                }
            }
            VMMRowIconButton(systemImage: "trash", help: "Uninstall", destructive: true) {
                pendingUninstall = item
            }
            Toggle(
                "",
                isOn: Binding(
                    get: { item.globalEnabled },
                    set: { on in
                        do {
                            _ = try VMMPluginsBridge.setEnabled(id: item.id, enabled: on)
                            reloadAll()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
    }

    @ViewBuilder
    private func builtInPluginRow(_ entry: VMMBuiltInPluginEntry) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: entry.systemImage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(entry.globalEnabled ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(entry.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
            }
            .opacity(entry.globalEnabled ? 1.0 : 0.5)

            Spacer(minLength: 8)

            if !entry.revealPath.isEmpty {
                VMMRowIconButton(systemImage: "folder", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.revealPath)])
                }
            }

            Toggle(
                "",
                isOn: Binding(
                    get: { entry.globalEnabled },
                    set: { on in
                        do {
                            try VMMPluginsBridge.setToolEnabled(entry.tool, enabled: on)
                            reloadAll()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
    }

    private func choosePluginFolder() {
        let panel = NSOpenPanel()
        panel.title = "Install Plugin"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try VMMPluginsBridge.install(from: url)
            reloadAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

