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

    var body: some Scene {
        WindowGroup("Virtual Machine Manager", id: "main") {
            Welcome(library: library, wizard: quickStart.wizard)
                .onAppear { appDelegate.library = library }
        }
        .windowResizability(.automatic)
        .defaultSize(
            width: (library.snapshotReady || !library.machines.isEmpty) ? WindowMetrics.library.width : WindowMetrics.splashWidth,
            height: (library.snapshotReady || !library.machines.isEmpty) ? WindowMetrics.library.height : 260
        )
        .commands {
            CommandGroup(after: .newItem) {
                Button("Rebuild Golden Image") {
                    quickStart.wizard.resetWizard()
                    openWindow(id: "quick-start")
                }
            }
        }
        Window("Quick start", id: "quick-start") {
            QuickStart(wizard: quickStart.wizard)
        }
        .windowResizability(.automatic)
        .defaultSize(width: WindowMetrics.quickStart.width, height: WindowMetrics.quickStart.height)
        WindowGroup(id: "machine", for: String.self) { key in
            if let key = key.wrappedValue, !key.isEmpty {
                MachineWindow(library: library, machineKey: key)
                    .onAppear { appDelegate.library = library }
            } else {
                EmptyMachineWindow(library: library)
                    .onAppear { appDelegate.library = library }
            }
        }
        .windowResizability(.automatic)
        .defaultSize(width: Guest.scanoutSize.width, height: Guest.scanoutSize.height)
    }
}
