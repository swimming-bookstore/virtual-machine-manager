import SwiftUI
import AppKit

/// The tools in the right-side inspector, shown as an icon-only segmented control (⌥⌘1–⌥⌘5).
/// `.memory` appears dynamically whenever `vmm-memory` is enabled for the active virtual machine.
enum MachineSideTool: String, CaseIterable, Identifiable, Hashable {
    case shell
    case backups
    case updates
    case memory
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shell:
            return "Terminal"
        case .backups:
            return "Backups"
        case .updates:
            return "Updates"
        case .memory:
            return "Memory"
        case .settings:
            return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .shell:
            return "terminal"
        case .backups:
            return "archivebox"
        case .updates:
            return "arrow.triangle.2.circlepath"
        case .memory:
            return "brain"
        case .settings:
            return "gearshape"
        }
    }

    /// Menu and keyboard shortcut digit (⌥⌘1–⌥⌘4 fixed, ⌥⌘5 for Memory).
    var shortcutDigit: Character {
        switch self {
        case .shell: return "1"
        case .backups: return "2"
        case .updates: return "3"
        case .settings: return "4"
        case .memory: return "5"
        }
    }

    static func visibleCases(memoryEnabled: Bool) -> [MachineSideTool] {
        memoryEnabled ? [.shell, .backups, .updates, .memory, .settings] : [.shell, .backups, .updates, .settings]
    }
}

/// One terminal session sub-tab inside the Terminal tool.
struct MachineTerminalSubtab: Identifiable, Equatable {
    let id: UUID
    let shellSlot: ShellSlot

    static func == (lhs: MachineTerminalSubtab, rhs: MachineTerminalSubtab) -> Bool {
        lhs.id == rhs.id && lhs.shellSlot === rhs.shellSlot
    }
}

/// Per-machine inspector state: the selected tool, Terminal sub-tabs, and the shared `AptSlot`.
/// Exactly one tool is always selected; Terminal always keeps at least one session once opened.
final class MachineSideTabs: ObservableObject {
    @Published private(set) var selectedTool: MachineSideTool
    @Published private(set) var terminalSubtabs: [MachineTerminalSubtab] = []
    @Published var activeTerminalSubtabID: UUID? = nil
    let aptSlot: AptSlot
    /// Kept per machine so switching inspector tools never re-creates the backup worker or reloads over SSH.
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

    /// Selects one of the four tools. Selecting Terminal creates its first session on demand.
    func selectTool(_ tool: MachineSideTool) {
        if tool == .shell && terminalSubtabs.isEmpty {
            ensureInitialTerminalSubtab()
        }
        if selectedTool != tool {
            selectedTool = tool
        }
    }

    @discardableResult
    func addTerminalSubtab(session: ShellSession? = nil) -> MachineTerminalSubtab {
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

    /// Makes sure Terminal has a session without changing the selected tool.
    func ensureTerminalSession() {
        if terminalSubtabs.isEmpty {
            ensureInitialTerminalSubtab()
        }
    }

    private func ensureInitialTerminalSubtab() {
        let subtab = MachineTerminalSubtab(id: UUID(), shellSlot: ShellSlot(ShellSession(disk: disk)))
        terminalSubtabs = [subtab]
        activeTerminalSubtabID = subtab.id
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

/// Visibility and width state for the right-side utility panel.
struct MachineSidePanelState: Equatable {
    static let defaultWidth: CGFloat = 480
    static let minWidth: CGFloat = 320
    static let maxWidth: CGFloat = 820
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

/// Right-side inspector: an icon-only segmented control (Terminal, Backups, Updates, Settings) in the toolbar and the selected tool's body.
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

/// Observes the per-machine `MachineSideTabs` directly so tool switches re-render the toolbar and body.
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
    @State private var memoryEnabled = false

    private func refreshPluginState() {
        let on = VMMPluginsBridge.isMemoryInstalledGlobally()
        if memoryEnabled != on {
            memoryEnabled = on
        }
        if !on && tabs.selectedTool == .memory {
            tabs.selectTool(.settings)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if panel.isPresented {
                toolBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear {
            refreshPluginState()
            if panel.isPresented && tabs.selectedTool == .shell {
                tabs.ensureTerminalSession()
            }
        }
        .onChange(of: disk) { _, _ in
            refreshPluginState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            refreshPluginState()
        }
        .onChange(of: panel.isPresented) { _, presented in
            if presented && tabs.selectedTool == .shell {
                tabs.ensureTerminalSession()
            }
        }
        .onChange(of: tabs.selectedTool) { _, tool in
            if panel.isPresented && tool == .shell {
                tabs.ensureTerminalSession()
            }
        }
        .toolbar {
            if panel.isPresented {
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .automatic) {
                        toolPicker
                    }
                    .sharedBackgroundVisibility(.hidden)
                    ToolbarSpacer(.flexible)
                    if tabs.selectedTool == .shell {
                        ToolbarItemGroup(placement: .automatic) {
                            shellActions
                        }
                        ToolbarSpacer(.fixed)
                    }
                    ToolbarItem(placement: .automatic) {
                        hidePanelButton
                    }
                } else {
                    ToolbarItem(placement: .automatic) {
                        toolPicker
                    }
                    ToolbarItemGroup(placement: .automatic) {
                        Spacer()
                        if tabs.selectedTool == .shell {
                            shellActions
                        }
                        hidePanelButton
                    }
                }
            }
        }
    }

    private var toolPicker: some View {
        SidePanelToolPillBar(tabs: tabs, memoryEnabled: memoryEnabled)
            .fixedSize()
            .help("\(tabs.selectedTool.title)  ⌥⌘\(String(tabs.selectedTool.shortcutDigit))")
            .accessibilityLabel("Inspector Tool")
    }

    @ViewBuilder
    private var shellActions: some View {
        if let shellSlot = tabs.activeShellSlot {
            SidePanelReconnectButton(disk: disk, running: running, paused: paused, ip: ip, slot: shellSlot)
        }
    }

    private var hidePanelButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                panel.hide()
            }
        } label: {
            Image(systemName: "sidebar.trailing")
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help("Hide Inspector")
        .accessibilityLabel("Hide Inspector")
    }

    @ViewBuilder
    private var toolBody: some View {
        switch tabs.selectedTool {
        case .shell:
            VStack(spacing: 0) {
                SidePanelTerminalSubtabBar(
                    disk: disk,
                    running: running,
                    paused: paused,
                    transitioning: transitioning,
                    ip: ip,
                    sshReady: sshReady,
                    tabs: tabs,
                    onStartMachine: onStartMachine
                )
                if let activeSubtab = tabs.activeTerminalSubtab {
                    MachineShellPane(
                        disk: disk,
                        running: running,
                        paused: paused,
                        transitioning: transitioning,
                        ip: ip,
                        sshReady: sshReady,
                        active: panel.isPresented && tabs.selectedTool == .shell,
                        slot: activeSubtab.shellSlot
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
        case .memory:
            MachineMemoryView(disk: disk)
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

/// Divider-free Liquid Glass pill bar for the inspector tools (Terminal, Backups, Updates, optional Memory, Settings).
private struct SidePanelToolPillBar: View {
    @ObservedObject var tabs: MachineSideTabs
    var memoryEnabled: Bool = false
    @Namespace private var toolNamespace
    @State private var hoveredTool: MachineSideTool? = nil

    var body: some View {
        VMMGlassContainer(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(MachineSideTool.visibleCases(memoryEnabled: memoryEnabled)) { tool in
                    let isSelected = tabs.selectedTool == tool
                    let isHovered = hoveredTool == tool
                    Button {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                            tabs.selectTool(tool)
                        }
                    } label: {
                        Image(systemName: tool.systemImage)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .frame(width: 30, height: 24)
                            .contentShape(Capsule())
                            .vmmGlassTabSurface(
                                active: isSelected,
                                hovered: isHovered,
                                id: "inspector-tool-active",
                                namespace: toolNamespace
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredTool = inside ? tool : (hoveredTool == tool ? nil : hoveredTool)
                    }
                    .help("\(tool.title)  ⌥⌘\(String(tool.shortcutDigit))")
                    .accessibilityLabel(tool.title)
                }
            }
            .padding(3)
            .background { VMMGlassTabRailBackground() }
        }
    }
}

/// Toolbar button that opens the guest in Terminal.app, starting the machine first when needed.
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
        Button {
            if running && !paused, let resolvedIP = activeIP {
                waiting = false
                sawStarting = false
                GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: resolvedIP)
            } else {
                waiting = true
                sawStarting = false
                onStartMachine?()
            }
        } label: {
            Group {
                if waiting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.84))
                }
            }
            .frame(width: 26, height: 26)
            .vmmGlassCircleSurface()
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disk.isEmpty || waiting)
        .help("Open in Terminal.app")
        .accessibilityLabel("Open in Terminal.app")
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
            Button {
                shell.connect(disk: disk, ip: activeIP)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Reconnect")
            .accessibilityLabel("Reconnect")
        }
    }
}

// MARK: - Shared App-Wide Liquid Glass Helpers (WWDC25 Session 356, macOS 14+ fallback)

struct VMMGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

private struct VMMGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.06), radius: 8, y: 2)
        }
    }
}

private struct VMMGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var interactive: Bool = true
    var isCircle: Bool = false

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if isCircle {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
            } else {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
            }
        } else {
            if isCircle {
                content
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle().strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            lineWidth: 0.75
                        )
                    )
            } else {
                content
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            lineWidth: 0.75
                        )
                    )
            }
        }
    }
}

/// Lightweight translucent rail trough (no nested `.glassEffect`, so the active tab's native `.glassEffect` renders cleanly on top).
struct VMMGlassTabRailBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Capsule()
            .fill(
                reduceTransparency
                    ? Color(nsColor: .quaternarySystemFill)
                    : (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.22 : 0.72),
                            colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
            )
    }
}

/// Applies native Liquid Glass directly to a tab's foreground content so macOS renders the words ON TOP of the glass lens (never occluded by a background glass view).
private struct VMMGlassTabSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let active: Bool
    let hovered: Bool
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if active {
            if #available(macOS 26.0, *), !reduceTransparency {
                content
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID(id, in: namespace)
            } else {
                content
                    .background(
                        Capsule()
                            .fill(
                                reduceTransparency
                                    ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                                    : AnyShapeStyle(.ultraThinMaterial)
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    Color.white.opacity(colorScheme == .dark ? 0.24 : 0.78),
                                    lineWidth: 0.75
                                )
                            )
                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 5, y: 1.5)
                            .matchedGeometryEffect(id: id, in: namespace)
                    )
            }
        } else if hovered {
            content
                .background(
                    Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                )
        } else {
            content
        }
    }
}

/// Applies native Liquid Glass directly to a circular icon button so the symbol renders ON TOP of the glass lens.
private struct VMMGlassCircleSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content
                .background(
                    Circle()
                        .fill(
                            reduceTransparency
                                ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                                : AnyShapeStyle(.ultraThinMaterial)
                        )
                        .overlay(
                            Circle().strokeBorder(
                                Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10),
                                lineWidth: 0.75
                            )
                        )
                )
        }
    }
}

extension View {
    func vmmGlassTabSurface(active: Bool, hovered: Bool, id: String, namespace: Namespace.ID) -> some View {
        modifier(VMMGlassTabSurfaceModifier(active: active, hovered: hovered, id: id, namespace: namespace))
    }

    func vmmGlassCircleSurface() -> some View {
        modifier(VMMGlassCircleSurfaceModifier())
    }
    func vmmGlassCard(cornerRadius: CGFloat = 16) -> some View {
        modifier(VMMGlassCardModifier(cornerRadius: cornerRadius))
    }

    func vmmGlassCapsule(interactive: Bool = true) -> some View {
        modifier(VMMGlassCapsuleModifier(interactive: interactive, isCircle: false))
    }

    func vmmGlassCircle(interactive: Bool = true) -> some View {
        modifier(VMMGlassCapsuleModifier(interactive: interactive, isCircle: true))
    }

    @ViewBuilder
    func vmmGlassButtonStyle(shape: ButtonBorderShape = .capsule) -> some View {
        if #available(macOS 26.0, *) {
            self
                .buttonStyle(.glass)
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.bordered)
                .buttonBorderShape(shape)
        }
    }

    @ViewBuilder
    func vmmGlassProminentButtonStyle(shape: ButtonBorderShape = .capsule) -> some View {
        if #available(macOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(shape)
        }
    }

    @ViewBuilder
    func vmmSoftScrollEdge() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }

    /// Concentric translucent Liquid Glass text input styling (10pt inside 16pt cards, 12pt inside 22pt sheets).
    func vmmGlassInput(cornerRadius: CGFloat = 10, height: CGFloat = 30, focused: Bool = false) -> some View {
        modifier(VMMGlassInputModifier(cornerRadius: cornerRadius, height: height, focused: focused))
    }
}

private struct VMMGlassInputModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var cornerRadius: CGFloat
    var height: CGFloat
    var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: height)
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .textBackgroundColor))
                } else {
                    shape.fill(
                        colorScheme == .dark
                            ? Color.black.opacity(0.24)
                            : Color.white.opacity(0.76)
                    )
                }
            }
            .overlay {
                shape.strokeBorder(
                    focused
                        ? Color.accentColor
                        : (colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.11)),
                    lineWidth: focused ? 1.25 : 0.75
                )
            }
            .overlay(alignment: .top) {
                if !reduceTransparency {
                    Capsule()
                        .fill(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.75))
                        .frame(height: 0.75)
                        .padding(.horizontal, max(4, cornerRadius * 0.5))
                        .padding(.top, 0.5)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: focused ? Color.accentColor.opacity(colorScheme == .dark ? 0.40 : 0.28) : .clear,
                radius: focused ? 4 : 0
            )
            .animation(.easeOut(duration: 0.14), value: focused)
    }
}

/// Luminous Liquid Glass linear progress bar (determinate when `value != nil`, indeterminate when `nil`).
struct VMMGlassProgressBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var value: Double? = nil

    @State private var phase: CGFloat = -0.45

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .quaternarySystemFill)
                            : (colorScheme == .dark ? Color.black.opacity(0.30) : Color.black.opacity(0.07))
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07),
                            lineWidth: 0.5
                        )
                    )

                if let value {
                    let frac = min(max(value, 0), 1)
                    let fillW = max(frac > 0 ? 6 : 0, w * frac)
                    glassFill
                        .frame(width: fillW)
                } else {
                    let barW = max(36, w * 0.36)
                    glassFill
                        .frame(width: barW)
                        .offset(x: phase * (w + barW) - barW)
                        .onAppear {
                            phase = 0
                            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: false)) {
                                phase = 1.05
                            }
                        }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
    }

    @ViewBuilder
    private var glassFill: some View {
        let base = Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color.accentColor.opacity(0.95),
                        Color.accentColor.opacity(0.76),
                        Color.accentColor.opacity(0.90)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.55))
                    .frame(height: 1.5)
                    .padding(.horizontal, 2)
                    .padding(.top, 0.75)
            }
            .shadow(color: Color.accentColor.opacity(0.35), radius: 5, y: 0)

        if #available(macOS 26.0, *), !reduceTransparency {
            base.glassEffect(.regular.tint(.accentColor), in: .capsule)
        } else {
            base
        }
    }
}

/// Liquid Glass drag bar: translucent channel + blue tinted Liquid Glass fill + always-transparent clear glass capsule thumb that expands on drag.
struct VMMGlassSlider: View {
    @Binding var value: Double
    let trackRange: ClosedRange<Double>
    var allowedRange: ClosedRange<Double>? = nil
    var valueLabel: ((Double) -> String)? = nil
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isDragging = false

    private var effectiveAllowed: ClosedRange<Double> {
        allowedRange ?? trackRange
    }

    private func clampValue(_ raw: Double) -> Double {
        min(max(raw, effectiveAllowed.lowerBound), effectiveAllowed.upperBound)
    }

    private func fraction(for v: Double) -> CGFloat {
        let span = max(0.0001, trackRange.upperBound - trackRange.lowerBound)
        return CGFloat(min(max((v - trackRange.lowerBound) / span, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let clamped = clampValue(value)
            let frac = fraction(for: clamped)
            let thumbW: CGFloat = isDragging ? 36 : 30
            let thumbH: CGFloat = isDragging ? 22 : 18
            let travel = max(1, width - thumbW)
            let thumbCenterX = thumbW / 2 + frac * travel
            let fillWidth = max(thumbH / 2, thumbCenterX)
            let lockedFrac = effectiveAllowed.lowerBound > trackRange.lowerBound
                ? fraction(for: effectiveAllowed.lowerBound)
                : 0

            ZStack(alignment: .leading) {
                // Translucent glass channel
                Capsule()
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .quaternarySystemFill)
                            : (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065))
                    )
                    .frame(height: 8)
                    .overlay(
                        Capsule().strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                            lineWidth: 0.5
                        )
                    )
                    .overlay(alignment: .leading) {
                        if lockedFrac > 0.005 {
                            let lockedW = max(4, thumbW / 2 + lockedFrac * travel)
                            Capsule()
                                .fill(Color.secondary.opacity(colorScheme == .dark ? 0.22 : 0.16))
                                .frame(width: lockedW, height: 8)
                        }
                    }

                // Blue tinted Liquid Glass active fill
                activeTrackFill
                    .frame(width: min(width, fillWidth), height: 8)

                // Always-transparent clear Liquid Glass capsule thumb
                thumbView(width: thumbW, height: thumbH)
                    .offset(x: thumbCenterX - thumbW / 2)
                    .overlay(alignment: .leading) {
                        if isDragging, let valueLabel {
                            Text(valueLabel(clamped))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .vmmGlassCapsule(interactive: false)
                                .fixedSize()
                                .offset(x: min(max(0, thumbCenterX - 28), max(0, width - 56)), y: -24)
                                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                                .allowsHitTesting(false)
                        }
                    }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled else { return }
                        if !isDragging {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                                isDragging = true
                            }
                            onEditingChanged(true)
                        }
                        let rawFrac = min(max((gesture.location.x - thumbW / 2) / travel, 0), 1)
                        let rawValue = trackRange.lowerBound + Double(rawFrac) * (trackRange.upperBound - trackRange.lowerBound)
                        value = clampValue(rawValue)
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                            isDragging = false
                        }
                        onEditingChanged(false)
                    }
            )
            .opacity(isEnabled ? 1.0 : 0.45)
        }
        .frame(height: 24)
    }

    @ViewBuilder
    private var activeTrackFill: some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color.accentColor.opacity(0.92),
                        Color.accentColor.opacity(0.74),
                        Color.accentColor.opacity(0.88)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.68), Color.white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: 2.5)
                    .padding(.horizontal, 3)
                    .padding(.top, 0.75)
            }
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5)
            )
            .shadow(color: Color.accentColor.opacity(colorScheme == .dark ? 0.42 : 0.28), radius: 5, y: 0)
    }

    @ViewBuilder
    private func thumbView(width: CGFloat, height: CGFloat) -> some View {
        let specularOverlay = Capsule()
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isDragging ? 0.90 : 0.78),
                        colorScheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.14),
                        colorScheme == .dark ? Color.white.opacity(isDragging ? 0.50 : 0.32) : Color.black.opacity(0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: isDragging ? 1.0 : 0.75
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(isDragging ? 0.82 : 0.64), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: isDragging ? 5 : 4)
                    .padding(.horizontal, 5)
                    .padding(.top, 1.5)
            }

        if #available(macOS 26.0, *), !reduceTransparency {
            Capsule()
                .fill(Color.white.opacity(isDragging ? 0.08 : 0.14))
                .frame(width: width, height: height)
                .glassEffect(.clear.interactive(), in: .capsule)
                .overlay(specularOverlay)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: isDragging ? 8 : 5, y: isDragging ? 3 : 2)
        } else {
            Capsule()
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .controlColor))
                        : AnyShapeStyle(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.34 : 0.62),
                                    Color.white.opacity(colorScheme == .dark ? 0.08 : 0.20),
                                    Color.white.opacity(colorScheme == .dark ? 0.20 : 0.36)
                                ],
                                center: .top,
                                startRadius: 1,
                                endRadius: height
                            )
                        )
                )
                .frame(width: width, height: height)
                .overlay(specularOverlay)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: isDragging ? 8 : 5, y: isDragging ? 3 : 2)
        }
    }
}

// MARK: - Shared Minimal Content Layer (one section style app-wide)

/// Quiet grouped container for content rows: concentric 16pt soft system fill with subtle top specular hairline, no glass-on-glass (docs/ui-spec.md §1).
struct VMMGroup<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .quaternarySystemFill), in: shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.15 : 0.65),
                        Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.5
            )
        )
        .clipShape(shape)
    }
}

/// Small secondary section title with optional trailing controls.
struct VMMSectionHeader<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            leading
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 22)
    }
}

/// Section = optional header + quiet group + optional footer caption.
struct VMMSection<Header: View, Content: View>: View {
    let header: Header
    var footer: String? = nil
    let content: Content

    init(footer: String? = nil, @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.header = header()
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            VMMGroup { content }
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension VMMSection where Header == EmptyView {
    init(footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(footer: footer, header: { EmptyView() }, content: content)
    }
}

extension VMMSection {
    /// Titled section with optional trailing header controls (for example a `+` button).
    init<Trailing: View>(
        _ title: String,
        footer: String? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) where Header == VMMSectionHeader<VMMSectionTitle, Trailing> {
        self.init(footer: footer, header: {
            VMMSectionHeader(leading: { VMMSectionTitle(title) }, trailing: trailing)
        }, content: content)
    }

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content)
    where Header == VMMSectionHeader<VMMSectionTitle, EmptyView> {
        self.init(title, footer: footer, trailing: { EmptyView() }, content: content)
    }
}

struct VMMSectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

/// Inset row separator inside a `VMMGroup`.
struct VMMRowDivider: View {
    var leadingInset: CGFloat = 12

    var body: some View {
        Divider()
            .padding(.leading, leadingInset)
            .padding(.trailing, 12)
    }
}

/// Standard content row: optional icon, title, optional secondary value, optional trailing accessory.
struct VMMRow<Trailing: View>: View {
    var systemImage: String? = nil
    let title: String
    var value: String? = nil
    var monospaced: Bool = false
    var help: String? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
            }
            Text(title)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(help ?? title)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            trailing
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

extension VMMRow where Trailing == EmptyView {
    init(systemImage: String? = nil, title: String, value: String? = nil, monospaced: Bool = false, help: String? = nil) {
        self.init(systemImage: systemImage, title: title, value: value, monospaced: monospaced, help: help, trailing: { EmptyView() })
    }
}

/// Always-visible inline row action (Restore, Delete, Remove) that blooms into a circular Liquid Glass pill on hover.
struct VMMRowIconButton: View {
    let systemImage: String
    let help: String
    var destructive: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovered && !disabled ? (destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary)) : AnyShapeStyle(.secondary))
                .frame(width: 24, height: 24)
                .background {
                    if hovered && !disabled {
                        if destructive {
                            Circle()
                                .fill(Color.red.opacity(0.16))
                                .overlay(Circle().strokeBorder(Color.red.opacity(0.35), lineWidth: 0.5))
                        } else {
                            Circle()
                                .fill(Color.clear)
                                .vmmGlassCircle(interactive: true)
                        }
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .onHover { isHovering in withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering } }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Glass `+` circle used in section headers.
struct VMMHeaderAddButton: View {
    let help: String
    var active: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: active ? "xmark" : "plus")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(disabled ? .tertiary : .secondary)
                .frame(width: 24, height: 24)
                .vmmGlassCircle(interactive: !disabled)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(active ? "Cancel" : help)
        .accessibilityLabel(active ? "Cancel" : help)
    }
}

/// Semantic status accent for `VMMHeroStatusCard`.
enum VMMHeroStatusTone: Equatable {
    case neutral
    case accent
    case success
    case warning

    var color: Color? {
        switch self {
        case .neutral: return nil
        case .accent: return .accentColor
        case .success: return .green
        case .warning: return .orange
        }
    }
}

/// Sculpted 16pt hero status card shared by Backups and Updates:
/// clean typographic header (optional subtle 7pt status dot), anchored trailing control, and an inline Liquid Glass progress bar.
struct VMMHeroStatusCard<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var tone: VMMHeroStatusTone = .neutral
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var indeterminate: Bool = false
    @ViewBuilder var trailing: Trailing

    private var isBusy: Bool { progress != nil || indeterminate }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        if let dotColor = tone.color, !isBusy {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                        }
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if isBusy {
                Divider()
                    .padding(.horizontal, 14)

                Group {
                    if let progress {
                        VMMGlassProgressBar(value: min(max(progress, 0), 1))
                    } else {
                        VMMGlassProgressBar(value: nil)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .quaternarySystemFill), in: shape)
        .overlay(
            shape.strokeBorder(
                isBusy
                    ? AnyShapeStyle(Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.26))
                    : AnyShapeStyle(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.15 : 0.65),
                                Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    ),
                lineWidth: isBusy ? 0.75 : 0.5
            )
        )
        .clipShape(shape)
    }
}

/// Compact semantic prefix pill (`R`, `+`, `-`, `!`) for Borgmatic pattern rows.
struct VMMPatternPrefixBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    let prefix: String

    private var color: Color {
        switch prefix {
        case "R": return .accentColor
        case "+": return .green
        case "-": return .red
        case "!": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        Text(prefix)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 20, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(color.opacity(colorScheme == .dark ? 0.18 : 0.13))
            )
    }
}

/// Status header used by Backups and Updates: title, secondary subtitle, trailing control, optional progress.
struct VMMStatusHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var indeterminate: Bool = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            if let progress {
                VMMGlassProgressBar(value: min(max(progress, 0), 1))
            } else if indeterminate {
                VMMGlassProgressBar(value: nil)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Terminal Sub-tabs

/// Small glass capsule of Terminal sessions above the terminal canvas (the only closable tabs in the app).
private struct SidePanelTerminalSubtabBar: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool
    var ip: String?
    var sshReady: Bool
    @ObservedObject var tabs: MachineSideTabs
    var onStartMachine: (() -> Void)?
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
            newSubtabButton
            Spacer(minLength: 6)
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
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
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
        .padding(3)
        .background { VMMGlassTabRailBackground() }
    }

    private var newSubtabButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                _ = tabs.addTerminalSubtab()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.84))
                .frame(width: 26, height: 26)
                .vmmGlassCircleSurface()
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("New Terminal Tab")
        .accessibilityLabel("New Terminal Tab")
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
            .font(.system(size: 12, weight: selected ? .medium : .regular))
            .lineLimit(1)
    }
}

/// Observes the enclosing `NSWindow` width without wrapping `NavigationSplitView` in a `GeometryReader`.
struct WindowWidthObserver: NSViewRepresentable {
    static var isSettlingInspector = false
    var inspectorPresented: Bool = false
    var onWidth: (CGFloat) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onWidth = onWidth
        view.syncInspector(presented: inspectorPresented)
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onWidth = onWidth
        nsView.syncInspector(presented: inspectorPresented)
        nsView.reportWidth()
    }

    final class ObserverView: NSView {
        var onWidth: ((CGFloat) -> Void)?
        private var resizeObserver: NSObjectProtocol?
        private var lastReported: CGFloat = 0
        private var lastPresented: Bool?

        func syncInspector(presented: Bool) {
            guard lastPresented != presented else { return }
            lastPresented = presented
            guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return }
            DispatchQueue.main.async { [weak self] in
                guard let root = self?.window?.contentView?.superview ?? self?.window?.contentView else { return }
                WindowWidthObserver.isSettlingInspector = true
                Self.settleInspectors(in: root, collapsed: !presented)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    WindowWidthObserver.isSettlingInspector = false
                }
            }
        }

        private static func settleInspectors(in view: NSView, collapsed: Bool) {
            if let sv = view as? NSSplitView, let svc = sv.delegate as? NSSplitViewController {
                for item in svc.splitViewItems where item.behavior == .inspector {
                    item.isCollapsed = !collapsed
                    item.isCollapsed = collapsed
                    sv.layoutSubtreeIfNeeded()
                }
            }
            for sub in view.subviews {
                settleInspectors(in: sub, collapsed: collapsed)
            }
        }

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
            if let toolbar = window.toolbar {
                AppWindow.prioritizePanelToggle(in: toolbar)
            }
            DispatchQueue.main.async { [weak window] in
                if let toolbar = window?.toolbar {
                    AppWindow.prioritizePanelToggle(in: toolbar)
                }
            }
            let width = window.contentLayoutRect.width
            guard width > 1, abs(width - lastReported) > 0.5 else { return }
            lastReported = width
            DispatchQueue.main.async { [weak self] in
                self?.onWidth?(width)
            }
        }
    }
}


// MARK: - Plugins & Memory (Rust-Backed via vmm_call)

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

struct VMMPluginError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum VMMPluginsBridge {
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

    static func isMemoryInstalledGlobally() -> Bool {
        list().contains { $0.id == "vmm-memory" && $0.globalEnabled }
    }

    static func isMemoryEnabled(for disk: String) -> Bool {
        guard !disk.isEmpty else { return false }
        return list(disk: disk).contains { $0.id == "vmm-memory" && $0.enabled }
    }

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

/// Clean monospaced Markdown editor box with placeholder and `Revert` / `Save` controls when modified.
private struct VMMMarkdownEditorBox: View {
    @Binding var draft: String
    let saved: String
    let placeholder: String
    var readOnly: Bool = false
    let onSave: () -> Void

    private var isDirty: Bool { !readOnly && draft != saved }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
                TextEditor(text: readOnly ? .constant(draft) : $draft)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 140, maxHeight: 240)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
            )

            if isDirty {
                HStack(spacing: 8) {
                    Button("Revert") {
                        draft = saved
                    }
                    .controlSize(.small)
                    .vmmGlassButtonStyle()

                    Button("Save") {
                        onSave()
                    }
                    .controlSize(.small)
                    .vmmGlassProminentButtonStyle()
                }
            }
        }
        .padding(10)
    }
}

/// Minimal App-wide Plugins window (`Virtual Machine Manager ▸ Settings…`, `⌘,`).
struct PluginsSettingsView: View {
    @State private var plugins: [VMMPluginItem] = []
    @State private var pendingUninstall: VMMPluginItem? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VMMSection(
                    "Plugins",
                    footer: "Toggle per virtual machine in Inspector ▸ Memory (⌥⌘5).",
                    trailing: {
                        VMMHeaderAddButton(help: "Install Plugin…") {
                            choosePluginFolder()
                        }
                    }
                ) {
                    if plugins.isEmpty {
                        VMMRow(title: "None")
                    } else {
                        ForEach(Array(plugins.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { VMMRowDivider() }
                            pluginRow(item)
                        }
                    }
                }
            }
            .padding(18)
        }
        .vmmSoftScrollEdge()
        .frame(minWidth: 420, idealWidth: 440, minHeight: 200, idealHeight: 240)
        .onAppear { plugins = VMMPluginsBridge.list() }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            plugins = VMMPluginsBridge.list()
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
                    plugins = try VMMPluginsBridge.uninstall(id: target.id)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } message: { _ in
            Text("The plugin will be removed from Virtual Machine Manager.")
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
    private func pluginRow(_ item: VMMPluginItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(item.version)
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if !item.description.isEmpty {
                    Text(item.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if !item.dir.isEmpty {
                VMMRowIconButton(systemImage: "folder", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.dir)])
                }
            }
            if item.source != "bundled" {
                VMMRowIconButton(systemImage: "trash", help: "Uninstall", destructive: true) {
                    pendingUninstall = item
                }
            }
            Toggle(
                "",
                isOn: Binding(
                    get: { item.globalEnabled },
                    set: { on in
                        do {
                            plugins = try VMMPluginsBridge.setEnabled(id: item.id, enabled: on)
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
        .padding(.vertical, 9)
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
            plugins = try VMMPluginsBridge.install(from: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private enum MemoryFileTab: String, CaseIterable, Identifiable {
    case memory = "MEMORY.md"
    case soul = "SOUL.md"
    case skills = "skills/"
    case daily = "daily/"

    var id: String { rawValue }
}

/// Per-VM maintenance Memory inspector tab (`⌥⌘5`): 2 quiet cards (`Memory` hero status + `MEMORY.md` / `SOUL.md` / `skills/` / `daily/`).
struct MachineMemoryView: View {
    let disk: String

    @State private var vmEnabled: Bool = true
    @State private var selectedTab: MemoryFileTab = .memory
    @State private var hoveredTab: MemoryFileTab? = nil
    @Namespace private var tabNamespace

    @State private var draftText: String = ""
    @State private var savedText: String = ""

    @State private var skillFiles: [String] = []
    @State private var selectedSkill: String = ""
    @State private var addingSkill: Bool = false
    @State private var newSkillName: String = ""
    @FocusState private var skillNameFocused: Bool

    @State private var dailyFiles: [String] = []
    @State private var selectedDaily: String = ""

    @State private var envDirPath: String = ""
    @State private var pendingDeleteSkill: String? = nil
    @State private var errorMessage: String? = nil

    private var resolvedMemoryDir: String {
        if !envDirPath.isEmpty { return envDirPath }
        guard !disk.isEmpty else { return "" }
        return URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .appendingPathComponent("memory")
            .path
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !vmEnabled {
                    VMMHeroStatusCard(
                        tone: .neutral,
                        title: "Memory Off",
                        subtitle: "Agents won’t read or save maintenance notes for this VM"
                    ) {
                        Button("Turn On") {
                            toggleVM(true)
                        }
                        .vmmGlassProminentButtonStyle()
                    }
                } else {
                    VMMHeroStatusCard(
                        tone: .success,
                        title: "Memory",
                        subtitle: "Helps AI agents maintain this virtual machine"
                    ) {
                        HStack(spacing: 8) {
                            Button("Show in Finder") {
                                revealMemoryDir()
                            }
                            .controlSize(.small)
                            .vmmGlassButtonStyle()
                            .disabled(resolvedMemoryDir.isEmpty)

                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { vmEnabled },
                                    set: { toggleVM($0) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .help("Use Memory for this virtual machine")
                        }
                    }

                    fileSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reloadAll() }
        .onChange(of: disk) { _, _ in reloadAll() }
        .onChange(of: selectedTab) { _, _ in
            addingSkill = false
            loadActiveContent()
        }
        .onChange(of: selectedSkill) { _, _ in
            if selectedTab == .skills { loadActiveContent() }
        }
        .onChange(of: selectedDaily) { _, _ in
            if selectedTab == .daily { loadActiveContent() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPluginsChanged)) { _ in
            let nowOn = VMMPluginsBridge.isMemoryEnabled(for: disk)
            if nowOn != vmEnabled {
                vmEnabled = nowOn
                if nowOn { reloadAll() }
            }
        }
        .alert(
            pendingDeleteSkill.map { "Delete “\($0)”?" } ?? "Delete Skill?",
            isPresented: Binding(
                get: { pendingDeleteSkill != nil },
                set: { if !$0 { pendingDeleteSkill = nil } }
            ),
            presenting: pendingDeleteSkill
        ) { file in
            Button("Cancel", role: .cancel) { pendingDeleteSkill = nil }
            Button("Delete", role: .destructive) {
                pendingDeleteSkill = nil
                deleteSkillFile(file)
            }
        } message: { _ in
            Text("The skill file will be deleted from this virtual machine’s memory.")
        }
        .alert(
            "Memory Error",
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
    private var fileSection: some View {
        VMMSection(footer: "Stored with this virtual machine and cloned automatically on fork.") {
            VMMSectionHeader {
                fileTabPicker
            } trailing: {
                if selectedTab == .skills {
                    VMMHeaderAddButton(help: "New Skill", active: addingSkill) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            addingSkill.toggle()
                            newSkillName = ""
                        }
                        if addingSkill {
                            DispatchQueue.main.async { skillNameFocused = true }
                        }
                    }
                }
            }
        } content: {
            switch selectedTab {
            case .memory:
                VMMMarkdownEditorBox(
                    draft: $draftText,
                    saved: savedText,
                    placeholder: "# VM Maintenance Notes\n\n- Installed packages, services, ports, and data paths..."
                ) {
                    saveCurrentFile()
                }
            case .soul:
                VMMMarkdownEditorBox(
                    draft: $draftText,
                    saved: savedText,
                    placeholder: "# Maintenance Rules\n\n- Create a backup before upgrading packages or databases..."
                ) {
                    saveCurrentFile()
                }
            case .skills:
                if addingSkill {
                    HStack(spacing: 8) {
                        TextField("Name", text: $newSkillName)
                            .vmmGlassInput(cornerRadius: 10, height: 28, focused: skillNameFocused)
                            .focused($skillNameFocused)
                            .onSubmit { createSkill() }
                        Button("Add") {
                            createSkill()
                        }
                        .controlSize(.small)
                        .vmmGlassProminentButtonStyle()
                        .disabled(newSkillName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(10)
                    VMMRowDivider()
                }
                if skillFiles.isEmpty {
                    VMMRow(title: "None")
                } else {
                    ForEach(Array(skillFiles.enumerated()), id: \.element) { idx, file in
                        if idx > 0 { VMMRowDivider() }
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 12))
                                .foregroundStyle(selectedSkill == file ? Color.accentColor : Color.secondary)
                                .frame(width: 18)
                            Text("skills/\(file)")
                                .font(.system(size: 12, weight: selectedSkill == file ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            VMMRowIconButton(systemImage: "trash", help: "Delete", destructive: true) {
                                pendingDeleteSkill = file
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(selectedSkill == file ? Color.accentColor.opacity(0.11) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { selectedSkill = file }
                    }
                    if !selectedSkill.isEmpty {
                        VMMRowDivider()
                        VMMMarkdownEditorBox(
                            draft: $draftText,
                            saved: savedText,
                            placeholder: "# Skill\n\n1. Step one..."
                        ) {
                            saveCurrentFile()
                        }
                    }
                }
            case .daily:
                if dailyFiles.isEmpty {
                    VMMRow(title: "None")
                } else {
                    ForEach(Array(dailyFiles.enumerated()), id: \.element) { idx, file in
                        if idx > 0 { VMMRowDivider() }
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 12))
                                .foregroundStyle(selectedDaily == file ? Color.accentColor : Color.secondary)
                                .frame(width: 18)
                            Text("daily/\(file)")
                                .font(.system(size: 12, weight: selectedDaily == file ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(selectedDaily == file ? Color.accentColor.opacity(0.11) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { selectedDaily = file }
                    }
                    if !selectedDaily.isEmpty {
                        VMMRowDivider()
                        VMMMarkdownEditorBox(
                            draft: $draftText,
                            saved: savedText,
                            placeholder: "",
                            readOnly: true
                        ) {}
                    }
                }
            }
        }
    }

    private var fileTabPicker: some View {
        VMMGlassContainer(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(MemoryFileTab.allCases) { tab in
                    let active = selectedTab == tab
                    let hovered = hoveredTab == tab
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            selectedTab = tab
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 11, weight: active ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(active ? .primary : .secondary)
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .contentShape(Capsule())
                            .vmmGlassTabSurface(
                                active: active,
                                hovered: hovered,
                                id: "vm-memory-file-tab",
                                namespace: tabNamespace
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredTab = inside ? tab : (hoveredTab == tab ? nil : hoveredTab)
                    }
                }
            }
            .padding(2)
            .background { VMMGlassTabRailBackground() }
        }
    }

    private func toggleVM(_ on: Bool) {
        do {
            _ = try VMMPluginsBridge.setEnabled(id: "vmm-memory", enabled: on, disk: disk)
            vmEnabled = on
            if on { reloadAll() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func reloadAll() {
        guard !disk.isEmpty else { return }
        vmEnabled = VMMPluginsBridge.isMemoryEnabled(for: disk)
        guard vmEnabled else { return }
        loadFileIndex()
        loadActiveContent()
    }

    private func loadFileIndex() {
        guard let info = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: disk,
            args: ["files", "--vm", disk]
        ) else {
            skillFiles = []
            dailyFiles = []
            return
        }
        if let dir = info["dir"] as? String {
            envDirPath = dir
        }
        skillFiles = (info["skills"] as? [String]) ?? []
        if !skillFiles.contains(selectedSkill) {
            selectedSkill = skillFiles.first ?? ""
        }
        dailyFiles = (info["daily"] as? [String]) ?? []
        if !dailyFiles.contains(selectedDaily) {
            selectedDaily = dailyFiles.first ?? ""
        }
    }

    private func activeRelPath() -> String? {
        switch selectedTab {
        case .memory: return "MEMORY.md"
        case .soul: return "SOUL.md"
        case .skills: return selectedSkill.isEmpty ? nil : "skills/\(selectedSkill)"
        case .daily: return selectedDaily.isEmpty ? nil : "daily/\(selectedDaily)"
        }
    }

    private func loadActiveContent() {
        guard vmEnabled, !disk.isEmpty, let rel = activeRelPath() else {
            draftText = ""
            savedText = ""
            return
        }
        if let res = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: disk,
            args: ["get", "--vm", disk, "--path", rel]
        ), let content = res["content"] as? String {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            savedText = trimmed
            draftText = trimmed
        } else {
            savedText = ""
            draftText = ""
        }
    }

    private func saveCurrentFile() {
        do {
            switch selectedTab {
            case .memory:
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "memory", "--mode", "replace"],
                    stdin: draftText
                )
            case .soul:
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "soul", "--mode", "replace"],
                    stdin: draftText
                )
            case .skills:
                let slug = selectedSkill.replacingOccurrences(of: ".md", with: "")
                guard !slug.isEmpty else { return }
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "skill", "--name", slug, "--mode", "replace"],
                    stdin: draftText
                )
            case .daily:
                return
            }
            savedText = draftText
            loadFileIndex()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createSkill() {
        let clean = newSkillName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ".md", with: "")
        guard !clean.isEmpty else { return }
        do {
            let res = try VMMPluginsBridge.invoke(
                id: "vmm-memory",
                disk: disk,
                args: ["write", "--vm", disk, "--target", "skill", "--name", clean, "--mode", "replace"],
                stdin: "# \(clean)\n"
            )
            newSkillName = ""
            addingSkill = false
            loadFileIndex()
            if let rel = res["path"] as? String {
                selectedSkill = URL(fileURLWithPath: rel).lastPathComponent
            }
            loadActiveContent()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSkillFile(_ file: String) {
        do {
            _ = try VMMPluginsBridge.invoke(
                id: "vmm-memory",
                disk: disk,
                args: ["forget", "--vm", disk, "--path", "skills/\(file)"]
            )
            loadFileIndex()
            loadActiveContent()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revealMemoryDir() {
        let dir = resolvedMemoryDir
        guard !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
