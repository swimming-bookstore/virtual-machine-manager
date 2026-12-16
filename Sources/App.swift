import SwiftUI
import AppKit
import Darwin

/// Scene-owned Quick start model so closing the window mid-install keeps the build running.
final class QuickStartModel: ObservableObject {
    let wizard = Wizard()

    init() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [wizard] _ in
            wizard.stopAll()
        }
    }
}

@main
struct VirtualMachinesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var quickStart = QuickStartModel()
    @StateObject private var library = LibraryModel()

    /// The machine active in the browser window, for Machine menu commands.
    private var selectedGuest: (disk: String, session: GuestSession)? {
        guard let disk = library.selected else { return nil }
        return (disk, library.session(for: disk))
    }

    var body: some Scene {
        let _ = appDelegate.bind(library)
        WindowGroup("Virtual Machine Manager", id: "main") {
            Welcome(library: library, wizard: quickStart.wizard)
                .onAppear { appDelegate.bind(library) }
        }
        .windowResizability(.automatic)
        .defaultSize(
            width: (library.snapshotReady || !library.machines.isEmpty) ? WindowMetrics.library.width : WindowMetrics.splashWidth,
            height: (library.snapshotReady || !library.machines.isEmpty) ? WindowMetrics.library.height : 260
        )
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    openWindow(id: "browser", value: "")
                }
                .keyboardShortcut("n")
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Button("New Tab") {
                    NotificationCenter.default.post(name: .vmmNewTab, object: nil)
                }
                .keyboardShortcut("t")
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Button("New Virtual Machine") { library.cloneNew() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!library.snapshotReady || library.cloning || library.naming || library.renaming || library.deleting)

                Divider()

                Button("Close Tab") {
                    NotificationCenter.default.post(name: .vmmCloseTab, object: nil)
                }
                .keyboardShortcut("w")
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Divider()

                Button("Rebuild Golden Image…") {
                    quickStart.wizard.resetWizard()
                    openWindow(id: "quick-start")
                }
            }
            CommandMenu("Machine") {
                Button("Start") {
                    if let guest = selectedGuest { guest.session.bootDisk(guest.disk, pointer: true) }
                }
                    .keyboardShortcut("r")
                    .disabled(library.selected == nil)
                Button("Pause") { selectedGuest?.session.pauseGuest() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .disabled(library.selected == nil)
                Button("Stop…") {
                    if let disk = library.selected {
                        NotificationCenter.default.post(name: .vmmRequestStop, object: disk)
                    }
                }
                .keyboardShortcut(".", modifiers: [.command, .option])
                .disabled(library.selected == nil)
                Divider()
                Button("Rename…") { if let disk = library.selected { library.askRename(disk) } }
                    .disabled(library.selected == nil)
                Button("Delete…") { if let disk = library.selected { library.askDelete(disk) } }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(library.selected == nil)
                Divider()
                Button("Open in Terminal.app") {
                    if let guest = selectedGuest {
                        GuestSSH.openTerminal(beside: URL(fileURLWithPath: guest.disk), ip: guest.session.ip)
                    }
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(library.selected == nil)
            }
            CommandGroup(after: .sidebar) {
                Button(library.inspectorShown ? "Hide Inspector" : "Show Inspector") {
                    NotificationCenter.default.post(name: .vmmToggleInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(library.selected == nil)
                Divider()
                ForEach(MachineSideTool.allCases) { tool in
                    Button(tool.title) {
                        NotificationCenter.default.post(name: .vmmSelectInspectorTool, object: tool.rawValue)
                    }
                    .keyboardShortcut(KeyEquivalent(tool.shortcutDigit), modifiers: [.command, .option])
                    .disabled(
                        library.selected == nil
                            || (tool == .memory && !VMMPluginsBridge.isMemoryInstalledGlobally())
                    )
                }
                Divider()
            }
            CommandGroup(before: .windowList) {
                Button("Show Next Tab") {
                    NotificationCenter.default.post(name: .vmmSelectNextTab, object: nil)
                }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Button("Show Previous Tab") {
                    NotificationCenter.default.post(name: .vmmSelectPreviousTab, object: nil)
                }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Divider()

                ForEach(1...8, id: \.self) { number in
                    Button("Tab \(number)") {
                        NotificationCenter.default.post(name: .vmmSelectTabIndex, object: number - 1)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
                    .disabled(!library.snapshotReady && library.machines.isEmpty)
                }
                Button("Last Tab") {
                    NotificationCenter.default.post(name: .vmmSelectTabIndex, object: -1)
                }
                .keyboardShortcut("9", modifiers: .command)
                .disabled(!library.snapshotReady && library.machines.isEmpty)

                Divider()
            }
        }
        Window("Quick Start", id: "quick-start") {
            QuickStart(wizard: quickStart.wizard)
        }
        .windowResizability(.automatic)
        .defaultSize(width: WindowMetrics.quickStart.width, height: WindowMetrics.quickStart.height)
        WindowGroup("Virtual Machine Manager", id: "browser", for: String.self) { key in
            BrowserWindow(library: library, initialMachineKey: key.wrappedValue)
                .onAppear { appDelegate.bind(library) }
        }
        .windowResizability(.automatic)
        .defaultSize(width: WindowMetrics.library.width, height: WindowMetrics.library.height)
        WindowGroup(id: "machine", for: String.self) { key in
            if let key = key.wrappedValue, !key.isEmpty {
                MachineWindow(library: library, machineKey: key)
                    .onAppear { appDelegate.bind(library) }
            } else {
                EmptyMachineWindow(library: library)
                    .onAppear { appDelegate.bind(library) }
            }
        }
        .windowResizability(.automatic)
        .defaultSize(width: Guest.scanoutSize.width, height: Guest.scanoutSize.height)
        Settings {
            PluginsSettingsView()
        }
    }
}
