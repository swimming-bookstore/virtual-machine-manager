import SwiftUI
import Combine
import AppKit

// MARK: - State-Adaptive Left Sidebar (216pt: Search + Running/Paused 16:10 Previews + Stopped Rows + Footer)

struct WorkspaceLeftSidebar: View {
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

            // Pinned Footer: [ + New ]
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
            guard NSApp.isActive else { return }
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
            object: machine.disk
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

/// Shared `⋯` Machine Actions pop-up button used in Left Sidebar items.
struct WorkspaceMachineMoreMenu: View {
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
func machineContextMenuItems(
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

struct BrowserInspector: View {
    let disk: String?
    @ObservedObject var guestSlot: GuestSlot
    @ObservedObject var tabsSlot: SideTabsSlot
    @Binding var panel: MachineSidePanelState
    var onDeleteMachine: (() -> Void)? = nil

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
                onStartMachine: { guest.ensureRunning(disk, pointer: true) },
                onDeleteMachine: onDeleteMachine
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
        let trimmedKey = initialMachineKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let initialMachine = trimmedKey.isEmpty
            ? library.machines.first
            : library.machines.first(where: { $0.key == trimmedKey })
        let guestSlot = initialMachine.map { GuestSlot(library.session(for: $0.disk)) } ?? GuestSlot()
        let sideTabsSlot = initialMachine.map { SideTabsSlot(library.sideTabs(for: $0.disk)) } ?? SideTabsSlot()
        _windowTabs = StateObject(wrappedValue: BrowserWindowTabs(
            isPrimary: false,
            initialMachineKey: initialMachine?.key ?? (trimmedKey.isEmpty ? nil : trimmedKey),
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

