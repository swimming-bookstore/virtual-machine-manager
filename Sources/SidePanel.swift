import SwiftUI
import AppKit

/// Tools available as tabs in the collapsible right-side panel beside the virtual machine.
/// Add future tools (such as `.browser`) here and render them in `MachineSidePanel.toolBody`.
enum MachineSideTool: String, CaseIterable, Identifiable, Hashable {
    case shell
    case settings
    case newTab

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shell:
            return "Terminal"
        case .settings:
            return "Settings"
        case .newTab:
            return "New Tab"
        }
    }

    var systemImage: String {
        switch self {
        case .shell:
            return "terminal"
        case .settings:
            return "gearshape"
        case .newTab:
            return "plus.square"
        }
    }
}

/// One open tab inside a virtual machine's right-side panel.
struct MachineSideTab: Identifiable, Equatable {
    let id: UUID
    let tool: MachineSideTool
    let title: String
    let shellSlot: ShellSlot?

    static func == (lhs: MachineSideTab, rhs: MachineSideTab) -> Bool {
        lhs.id == rhs.id && lhs.tool == rhs.tool && lhs.title == rhs.title && lhs.shellSlot === rhs.shellSlot
    }
}

/// Per-machine collection of open right-panel tabs (each shell tab owns its own independent `ShellSession`).
final class MachineSideTabs: ObservableObject {
    @Published private(set) var tabs: [MachineSideTab] = []
    @Published var activeTabID: UUID? = nil

    private var disk: String

    init(disk: String = "", initialShell: ShellSession? = nil, openDefaultTab: Bool = true) {
        self.disk = disk
        if let initialShell {
            let tab = makeTab(for: .shell, session: initialShell)
            tabs.append(tab)
            activeTabID = tab.id
        } else if openDefaultTab {
            addTab(.newTab)
        }
    }

    var activeTab: MachineSideTab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    var shellSessions: [ShellSession] {
        tabs.compactMap { $0.shellSlot?.session }
    }

    var primaryShellSession: ShellSession? {
        if let active = activeTab?.shellSlot?.session {
            return active
        }
        return tabs.first(where: { $0.tool == .shell })?.shellSlot?.session
    }

    @discardableResult
    func addTab(_ tool: MachineSideTool) -> MachineSideTab {
        let tab = makeTab(for: tool)
        tabs.append(tab)
        activeTabID = tab.id
        return tab
    }

    @discardableResult
    func replaceTab(_ id: UUID, with tool: MachineSideTool) -> MachineSideTab {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return addTab(tool)
        }
        tabs[index].shellSlot?.session.disconnect()
        let tab = makeTab(for: tool)
        tabs[index] = tab
        activeTabID = tab.id
        return tab
    }

    private func makeTab(for tool: MachineSideTool, session: ShellSession? = nil) -> MachineSideTab {
        let slot = tool == .shell ? ShellSlot(session ?? ShellSession(disk: disk)) : nil
        return MachineSideTab(id: UUID(), tool: tool, title: tool.title, shellSlot: slot)
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: index)
        removed.shellSlot?.session.disconnect()
        if activeTabID == id {
            if tabs.isEmpty {
                activeTabID = nil
            } else {
                activeTabID = tabs[min(index, tabs.count - 1)].id
            }
        }
    }

    func retarget(_ newDisk: String) {
        disk = newDisk
        for session in shellSessions {
            session.retarget(newDisk)
        }
    }

    func stopAllForGuestHalt(paused: Bool = false) {
        for session in shellSessions {
            session.stopForGuestHalt(paused: paused)
        }
    }

    func disconnectAll() {
        for session in shellSessions {
            session.disconnect()
        }
    }
}

typealias SideTabsSlot = ObjectSlot<MachineSideTabs>

extension ObjectSlot where Session == MachineSideTabs {
    convenience init() { self.init(MachineSideTabs(openDefaultTab: false)) }
}

/// Visibility and width state for the right-side utility panel.
struct MachineSidePanelState: Equatable {
    static let defaultWidth: CGFloat = 480
    static let minWidth: CGFloat = 320
    static let maxWidth: CGFloat = 820
    static let minMainWidth: CGFloat = 320

    var isPresented: Bool = false
    var activeTool: MachineSideTool = .shell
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

    mutating func toggle(_ tool: MachineSideTool) {
        if isPresented && activeTool == tool {
            isPresented = false
        } else {
            activeTool = tool
            isPresented = true
        }
    }

    mutating func open(_ tool: MachineSideTool) {
        activeTool = tool
        isPresented = true
    }

    mutating func hide() {
        isPresented = false
    }
}

/// Collapsible, resizable right-side utility area hosting browser-style tool tabs (each Shell is its own tab).
struct MachineSidePanel: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool = false
    var ip: String? = nil
    var sshReady: Bool = false
    @ObservedObject var tabsSlot: SideTabsSlot
    @Binding var panel: MachineSidePanelState
    @State private var panelWidth: CGFloat = MachineSidePanelState.defaultWidth
    @State private var lastTabsID: ObjectIdentifier?

    private var tabs: MachineSideTabs { tabsSlot.session }

    private func ensureTabIfNeeded() {
        if panel.isPresented && tabs.tabs.isEmpty && !disk.isEmpty {
            _ = tabs.addTab(.newTab)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if panel.isPresented {
                Divider()
                toolBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear {
            lastTabsID = ObjectIdentifier(tabs)
            ensureTabIfNeeded()
        }
        .onChange(of: panel.isPresented) { _, presented in
            if presented {
                ensureTabIfNeeded()
            }
        }
        .onChange(of: ObjectIdentifier(tabsSlot.session)) { _, newID in
            lastTabsID = newID
            ensureTabIfNeeded()
        }
        .onChange(of: tabs.tabs.isEmpty) { wasEmpty, isEmpty in
            let currentID = ObjectIdentifier(tabs)
            if lastTabsID == currentID, !wasEmpty, isEmpty, panel.isPresented {
                withAnimation(.easeInOut(duration: 0.2)) {
                    panel.hide()
                }
            }
            lastTabsID = currentID
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        if geo.size.width > 1 { panelWidth = geo.size.width }
                    }
                    .onChange(of: geo.size.width) { _, width in
                        if width > 1 { panelWidth = width }
                    }
            }
        }
        .toolbar {
            if panel.isPresented {
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .automatic) {
                        tabBar
                    }
                    .sharedBackgroundVisibility(.hidden)
                    ToolbarSpacer(.flexible)
                    ToolbarItemGroup(placement: .automatic) {
                        activeToolActions
                    }
                    ToolbarItem(placement: .automatic) {
                        hidePanelButton
                    }
                } else {
                    ToolbarItemGroup(placement: .automatic) {
                        tabBar
                        Spacer()
                        activeToolActions
                    }
                    ToolbarItem(placement: .automatic) {
                        hidePanelButton
                    }
                }
            }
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
        .help("Hide Right Panel")
    }

    private var tabBar: some View {
        SidePanelTabBar(
            tabs: tabs,
            maxWidth: max(88, panelWidth - 180)
        )
        .help(tabs.activeTab?.title ?? "Tabs")
    }

    @ViewBuilder
    private var activeToolActions: some View {
        if let activeTab = tabs.activeTab {
            switch activeTab.tool {
            case .shell:
                if let shellSlot = activeTab.shellSlot {
                    SidePanelShellActions(
                        disk: disk,
                        running: running,
                        paused: paused,
                        ip: ip,
                        slot: shellSlot
                    )
                }
            case .settings, .newTab:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var toolBody: some View {
        if let activeTab = tabs.activeTab {
            switch activeTab.tool {
            case .shell:
                if let shellSlot = activeTab.shellSlot {
                    MachineShellPane(
                        disk: disk,
                        running: running,
                        paused: paused,
                        ip: ip,
                        sshReady: sshReady,
                        active: panel.isPresented && tabs.activeTabID == activeTab.id,
                        slot: shellSlot
                    )
                    .id(activeTab.id)
                }
            case .settings:
                ScrollView {
                    MachineSettings(
                        disk: disk,
                        running: running,
                        paused: paused,
                        transitioning: transitioning
                    )
                }
                .id(activeTab.id)
            case .newTab:
                SidePanelNewTabView(
                    disk: disk,
                    running: running,
                    paused: paused,
                    ip: ip,
                    tabs: tabs,
                    tabID: activeTab.id
                )
                .id(activeTab.id)
            }
        }
    }
}

/// Trailing toolbar actions for an active Shell tab, observing that tab's `ShellSlot`.
private struct SidePanelShellActions: View {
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
            .help("Reconnect SSH shell")
        }
    }
}

/// Launcher view shown when opening a `+` tab, listing integrated tools and external actions.
private struct SidePanelNewTabView: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var ip: String?
    @ObservedObject var tabs: MachineSideTabs
    let tabID: UUID

    private var activeIP: String? {
        GuestSSH.activeIP(running: running, paused: paused, primary: ip, fallback: tabs.primaryShellSession?.ip)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                SidePanelLauncherRow(
                    title: "Terminal",
                    systemImage: "terminal"
                ) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        _ = tabs.replaceTab(tabID, with: .shell)
                    }
                }

                SidePanelLauncherRow(
                    title: "Settings",
                    systemImage: "gearshape"
                ) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        _ = tabs.replaceTab(tabID, with: .settings)
                    }
                }

                SidePanelLauncherRow(
                    title: "Open in Terminal.app",
                    systemImage: "apple.terminal",
                    disabled: activeIP == nil,
                    helpText: activeIP == nil
                        ? "Start the virtual machine to open an SSH session in Terminal.app"
                        : "Open SSH session in Terminal.app"
                ) {
                    guard let ip = activeIP else { return }
                    GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: ip)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SidePanelLauncherRow: View {
    let title: String
    let systemImage: String
    var disabled: Bool = false
    var helpText: String? = nil
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(disabled ? .tertiary : .primary)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    )

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(disabled ? .secondary : .primary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(hovered && !disabled ? (colorScheme == .dark ? 0.09 : 0.06) : (colorScheme == .dark ? 0.04 : 0.025)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(helpText ?? title)
        .accessibilityLabel(title)
    }
}

/// Browser-style tab bar for the right-side panel's top bar, with closable tabs and a `+` menu to open new tabs.
struct SidePanelTabBar: View {
    @ObservedObject var tabs: MachineSideTabs
    var maxWidth: CGFloat? = nil

    @State private var hoveredNewTab = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            if !tabs.tabs.isEmpty {
                if let maxWidth {
                    let maxStripWidth = max(60, maxWidth - 28)
                    ViewThatFits(in: .horizontal) {
                        tabStrip
                        ScrollView(.horizontal, showsIndicators: false) {
                            tabStrip
                        }
                        .frame(maxWidth: maxStripWidth)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    tabStrip
                }
            }

            newTabButton
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }

    private var tabStrip: some View {
        HStack(spacing: 3) {
            ForEach(tabs.tabs) { tab in
                SidePanelTabItem(
                    tab: tab,
                    selected: tabs.activeTabID == tab.id,
                    onSelect: {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            tabs.selectTab(tab.id)
                        }
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            tabs.closeTab(tab.id)
                        }
                    }
                )
            }
        }
    }

    private var newTabButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                _ = tabs.addTab(.newTab)
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hoveredNewTab ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoveredNewTab ? Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08) : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hoveredNewTab = $0 }
        .help("New tab")
    }
}

/// One browser-style tab item with title, optional live shell subtitle, and an inline close button.
private struct SidePanelTabItem: View {
    let tab: MachineSideTab
    let selected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovered = false
    @State private var closeHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onSelect) {
                SidePanelTabLabel(tab: tab, selected: selected)
                    .foregroundStyle(selected ? .primary : .secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tab.title)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(closeHovered ? .primary : .secondary)
                    .frame(width: 15, height: 15)
                    .background(
                        Circle()
                            .fill(closeHovered ? Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12) : .clear)
                    )
            }
            .buttonStyle(.plain)
            .opacity(selected || hovered || closeHovered ? 1 : 0.45)
            .onHover { closeHovered = $0 }
            .help("Close \(tab.title)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.10), radius: 1.5, x: 0, y: 0.5)
            } else {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? (colorScheme == .dark ? 0.10 : 0.07) : (colorScheme == .dark ? 0.05 : 0.03)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), lineWidth: 0.5)
                    )
            }
        }
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// Tab label showing the active shell name (e.g. `bash`) when connected, or the tool title otherwise.
private struct SidePanelTabLabel: View {
    let tab: MachineSideTab
    let selected: Bool

    var body: some View {
        if tab.tool == .shell, let shellSlot = tab.shellSlot {
            SidePanelShellTabLabel(baseTitle: tab.title, slot: shellSlot, selected: selected)
        } else {
            Text(tab.title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .lineLimit(1)
        }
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
            .font(.system(size: 12, weight: selected ? .semibold : .regular))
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
