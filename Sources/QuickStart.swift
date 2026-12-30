import Foundation
import SwiftUI
import AppKit
import CoreGraphics
import Virtualization
import Darwin

struct WizardStep: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var state: String

    static func face(of id: String) -> String {
        RustBridge.unpackShort(vmm_step_face(RustBridge.packShort(id)))
    }

    static func status(_ id: String, state: String) -> String {
        RustBridge.unpackShort(vmm_step_status(RustBridge.packShort(id), RustBridge.packShort(state)))
    }

    static func visible(_ steps: [WizardStep], cancelled: Bool = false) -> [WizardStep] {
        guard let data = try? JSONEncoder().encode(steps),
              let json = String(data: data, encoding: .utf8) else { return [] }
        let raw = RustBridge.withBytes(json) { ptr, len in vmm_visible_steps_json(ptr, len, cancelled) }
        let out = RustBridge.unpack(raw)
        return (try? JSONDecoder().decode([WizardStep].self, from: Data(out.utf8))) ?? []
    }

    static func allSteps() -> [WizardStep] {
        let out = RustBridge.unpack(vmm_initial_steps_json())
        return (try? JSONDecoder().decode([WizardStep].self, from: Data(out.utf8))) ?? []
    }
}

struct SharedFolderItem: Codable, Equatable, Identifiable {
    var tag: String
    var hostPath: String
    var guestPath: String
    var readOnly: Bool
    var enabled: Bool

    var id: String { guestPath }

    enum CodingKeys: String, CodingKey {
        case tag
        case hostPath
        case guestPath
        case readOnly
        case enabled
    }

    init(
        tag: String = "",
        hostPath: String,
        guestPath: String,
        readOnly: Bool = true,
        enabled: Bool = true
    ) {
        self.tag = tag
        self.hostPath = hostPath
        self.guestPath = guestPath
        self.readOnly = readOnly
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tag = (try? c.decode(String.self, forKey: .tag)) ?? ""
        self.hostPath = try c.decode(String.self, forKey: .hostPath)
        self.guestPath = try c.decode(String.self, forKey: .guestPath)
        self.readOnly = (try? c.decode(Bool.self, forKey: .readOnly)) ?? true
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    }

    func toPayload() -> [String: Any] {
        [
            "tag": tag,
            "hostPath": hostPath,
            "guestPath": guestPath,
            "readOnly": readOnly,
            "enabled": enabled,
        ]
    }
}

struct PortForwardItem: Codable, Equatable, Identifiable {
    var hostPort: Int
    var guestPort: Int
    var label: String
    var enabled: Bool

    var id: Int { hostPort }

    init(hostPort: Int, guestPort: Int, label: String = "", enabled: Bool = true) {
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.label = label
        self.enabled = enabled
    }

    func toPayload() -> [String: Any] {
        [
            "hostPort": hostPort,
            "guestPort": guestPort,
            "label": label,
            "enabled": enabled,
        ]
    }
}

struct CheckpointItem: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var createdAt: UInt64
    var paused: Bool
}

struct WorkerMachine: Decodable, Equatable {
    var name: String
    var disk: String
    var key: String?
    var paused: Bool?
    var deleteProtected: Bool?
    var memoryBalloon: Bool?
    var preview: String?
}

struct WorkerEvent: Decodable {
    var event: String
    var step: String?
    var state: String?
    var detail: String?
    var received: Double?
    var total: Double?
    var path: String?
    var disk: String?
    var key: String?
    var mac: String?
    var ip: String?
    var sshReady: Bool?
    var sshCommand: String?
    var cpu: Int?
    var memoryGB: Int?
    var diskGB: Int?
    var minDiskGB: Int?
    var maxDiskGB: Int?
    var loggedIn: Bool?
    var installed: Bool?
    var paused: Bool?
    var deleteProtected: Bool?
    var memoryBalloon: Bool?
    var preview: String?
    var machineID: Bool?
    var snapshotReady: Bool?
    var goldenReady: Bool?
    var machines: [WorkerMachine]?
    var shares: [SharedFolderItem]?
    var ports: [PortForwardItem]?
    var tunnelArgv: [String]?
    var conflictOwner: PortForwardConflictOwner?
    var detectedPorts: [Int]?
    var changed: Bool?
    var checkpoints: [CheckpointItem]?
    var backupCount: Int?
    var backupConfigured: Bool?
    var backupApp: String?
}

enum WizardPhase: Equatable {
    case idle
    case downloading
    case installing
    case verifyingSSH
    case savingSnapshot
    case done
    case cancelled
    case failed
}

private final class WizardVMDelegate: NSObject, VZVirtualMachineDelegate {
    weak var wizard: Wizard?
    var token = 0

    func guestDidStop(_: VZVirtualMachine) {
        deliver(token, nil)
    }

    func virtualMachine(_: VZVirtualMachine, didStopWithError error: Error) {
        deliver(token, error.localizedDescription)
    }

    private func deliver(_ token: Int, _ message: String?) {
        let wizard = wizard
        DispatchQueue.main.async {
            wizard?.vmDidStop(token, message: message)
        }
    }
}

final class InstallerMirrorModel: ObservableObject {
    @Published var image: NSImage?
}

/// Self-contained golden-image builder: download -> preseed install VM -> SSH verify VM -> snapshot.
final class Wizard: ObservableObject {
    @Published var steps = WizardStep.allSteps()
    @Published var received = 0.0
    @Published var total = 0.0
    @Published var headline: String?
    @Published var error: String?
    @Published var readyPath: String?
    @Published var diskPath: String?
    @Published var cancelled = false
    @Published var downloading = false
    @Published var phase: WizardPhase = .idle {
        didSet { syncInstallerWindow() }
    }
    @Published private(set) var machine: VZVirtualMachine? {
        didSet { syncInstallerWindow() }
    }
    let thumbnailMirror = InstallerMirrorModel()
    @Published private(set) var installerRaiseToken = 0 {
        didSet { syncInstallerWindow() }
    }
    @Published var showInstallerWindow = false {
        didSet {
            if showInstallerWindow && !oldValue {
                if let shot = InstallerVMView.activeThumbnail() {
                    thumbnailMirror.image = shot
                }
                installerRaiseToken += 1
            } else if !showInstallerWindow {
                thumbnailMirror.image = nil
            }
            syncInstallerWindow()
        }
    }
    @Published var finishedToLibrary = false
    lazy var installerCoordinator = InstallerPreviewPanel.Coordinator(wizard: self)

    private var openMainWindow: (() -> Void)?
    private var dismissQuickStartWindow: (() -> Void)?
    private var didPresentLibrary = false

    func bindSceneActions(
        openMain: @escaping () -> Void,
        dismissQuickStart: @escaping () -> Void
    ) {
        openMainWindow = openMain
        dismissQuickStartWindow = dismissQuickStart
    }

    private func syncInstallerWindow() {
        installerCoordinator.scheduleSync(wizard: self, host: installerCoordinator.hostView)
    }

    func openInstallerWindow() {
        guard phase != .failed else {
            showInstallerWindow = false
            return
        }
        if !showInstallerWindow {
            showInstallerWindow = true
        } else {
            installerRaiseToken += 1
        }
    }

    func presentLibraryAndCloseWizard() {
        guard !didPresentLibrary else { return }
        didPresentLibrary = true
        showInstallerWindow = false
        installerCoordinator.close()
        let allMains = NSApp.windows.filter { AppWindow.isMain($0) }
        let visibleMain = allMains.first { $0.isVisible }
        guard visibleMain != nil || openMainWindow != nil else { return }

        LibraryModel.noteWizardAsk()
        // Synchronously refreshes LibraryModel.snapshotReady = true BEFORE opening the main window,
        // so Welcome splash never renders again and the window opens directly at full library size.
        NotificationCenter.default.post(name: .libraryDidChange, object: "prepare")
        for win in allMains {
            AppWindow.prepareLibraryFrame(win, fillScreen: true)
        }

        if let window = visibleMain {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }

        DispatchQueue.main.async { [weak self] in
            for win in NSApp.windows where AppWindow.isMain(win) {
                AppWindow.prepareLibraryFrame(win, fillScreen: true)
            }
            NotificationCenter.default.post(name: .libraryDidChange, object: "name")
            self?.dismissQuickStartWindow?()
            AppWindow.closeQuickStart()
        }
    }

    /// Allows non-VM unit tests to feed worker JSON events without booting Virtualization.framework.
    var autoBootVM = true
    var sshPollIntervalSeconds: TimeInterval = 1.2
    var warmRebootVerifyTimeoutSeconds: TimeInterval = 10.0
    var sshBootVerifyTimeoutSeconds: TimeInterval = 90.0

    private var rebuild = false
    private var rebuildingThisRun = false
    private(set) var passedRebuild = false
    private var downloadHandle: OpaquePointer?
    private var downloadCallbackID: UInt64 = 0
    private var buffer = Data()
    private let vmDelegate = WizardVMDelegate()
    private var vmGeneration = 0
    private var sshTimer: Timer?
    private var verifyWatchdogTimer: Timer?
    private var installerPortOpenSince: Date?
    private var probingSSH = false
    private var probeToken = 0
    private var sshBoots = 0
    private var runningActivity: NSObjectProtocol?

    var currentVMGeneration: Int { vmGeneration }
    var isProbingSSH: Bool { probingSSH }
    var hasRunningActivity: Bool { runningActivity != nil }

    init() {
        vmDelegate.wizard = self
    }

    deinit {
        endRunningActivity()
        let cb = downloadCallbackID
        let dl = downloadHandle
        RustBridge.unregisterCallback(cb)
        if let dl {
            vmm_download_free(dl, false)
        }
        sshTimer?.invalidate()
        verifyWatchdogTimer?.invalidate()
    }

    var isActive: Bool {
        switch phase {
        case .downloading, .installing, .verifyingSSH, .savingSnapshot:
            return true
        default:
            return false
        }
    }

    var visibleSteps: [WizardStep] {
        WizardStep.visible(steps, cancelled: cancelled)
    }

    var fraction: Double { total > 0 ? min(received / total, 1) : 0 }
    var percent: Int { Int((fraction * 100).rounded()) }

    var bytesLabel: String {
        if total > 0 { return "\(byteCount(received)) of \(byteCount(total))" }
        if downloading { return received > 0 ? byteCount(received) : "Connecting..." }
        return ""
    }

    func start() {
        guard phase == .idle else { return }
        phase = .downloading
        cancelled = false
        error = nil
        readyPath = nil
        diskPath = nil
        finishedToLibrary = false
        didPresentLibrary = false
        rebuildingThisRun = rebuild
        passedRebuild = rebuild
        rebuild = false

        let cb = RustBridge.registerCallback { [weak self] in
            self?.drainDownload()
        }
        downloadCallbackID = cb
        downloadHandle = RustBridge.withBytes(SupportDir.url.path) { ptr, len in
            vmm_download_start(ptr, len, rebuildingThisRun, RustBridge.cNotifyThunk, cb)
        }
        drainDownload()
    }

    private func drainDownload() {
        guard let activeHandle = downloadHandle else { return }
        var done = false
        var status: Int32 = 0
        let (_, text) = RustBridge.unpackOptional(vmm_download_poll(activeHandle, &done, &status))
        if let text, !text.isEmpty {
            consume(Data(text.utf8))
        }
        if done, downloadHandle == activeHandle {
            let cb = downloadCallbackID
            downloadCallbackID = 0
            downloadHandle = nil
            RustBridge.unregisterCallback(cb)
            vmm_download_free(activeHandle, false)
            handleWorkerExitCode(status)
        }
    }

    func retry() {
        if phase == .failed,
           let disk = diskPath,
           GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
            error = nil
            saveSnapshot(disk: disk)
            return
        }
        restartWizard(rebuild: false)
    }

    func resetWizard() {
        restartWizard(rebuild: true)
    }

    private func restartWizard(rebuild: Bool) {
        let oldDownload = detachDownload()
        let oldMachine = stopAll(stopVMAsync: false)
        resetState()
        self.rebuild = rebuild
        let token = vmGeneration

        let finishRestart = { [weak self] in
            guard let self, self.vmGeneration == token, self.phase == .idle else { return }
            self.start()
        }

        let waitForDownloadAndStart = {
            guard let oldDownload else {
                finishRestart()
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                vmm_download_free(oldDownload, true)
                DispatchQueue.main.async(execute: finishRestart)
            }
        }

        if let oldMachine {
            oldMachine.stop { _ in
                DispatchQueue.main.async(execute: waitForDownloadAndStart)
            }
        } else {
            waitForDownloadAndStart()
        }
    }

    func cancel() {
        cancelled = true
        phase = .cancelled
        stopAll()
        error = nil
        headline = "Cancelled. The download was not saved."
        downloading = false
        if let index = steps.firstIndex(where: { $0.state == "now" }) {
            steps[index].state = "wait"
        }
    }

    func stopAll() {
        _ = stopAll(stopVMAsync: true)
    }

    private func detachDownload() -> OpaquePointer? {
        let cb = downloadCallbackID
        let handle = downloadHandle
        downloadCallbackID = 0
        downloadHandle = nil
        RustBridge.unregisterCallback(cb)
        return handle
    }

    private func stopAll(stopVMAsync: Bool) -> VZVirtualMachine? {
        stopSSHPolling()
        cancelVerifyWatchdog()
        if let activeDownload = detachDownload() {
            vmm_download_free(activeDownload, false)
        }
        showInstallerWindow = false
        let running = machine
        dropMachine()
        if stopVMAsync {
            running?.stop { _ in }
            return nil
        }
        return running
    }

    func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer.prefix(upTo: newline)
            buffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let event = try? JSONDecoder().decode(WorkerEvent.self, from: Data(line)) else { continue }
            apply(event)
        }
    }

    func apply(_ event: WorkerEvent) {
        if cancelled { return }
        if event.event == "progress", event.step == "download" {
            downloading = true
            if let received = event.received { self.received = received }
            if let total = event.total, total > 0 { self.total = total }
        }
        switch event.event {
        case "step", "ready":
            if let step = event.step, let state = event.state {
                applyState(step, state: state)
            }
            if event.event == "ready" {
                readyPath = event.path
                diskPath = event.disk
                if downloading {
                    total = max(total, 1)
                    received = total
                }
                if autoBootVM, let iso = event.path, let disk = event.disk {
                    beginInstall(iso: iso, disk: disk)
                }
            }
        case "error":
            error = event.detail ?? "Download failed."
            headline = "Download failed"
            phase = .failed
            if let step = event.step, steps.contains(where: { $0.id == step }) {
                applyState(step, state: "fail")
            } else {
                failCurrent()
            }
        default:
            break
        }
    }

    func handleWorkerExitCode(_ status: Int32) {
        guard !cancelled, readyPath == nil, error == nil, status != 0 else { return }
        error = "The download stopped before the image was ready."
        headline = "Download failed"
        phase = .failed
        failCurrent()
    }

    private func beginInstall(iso: String, disk: String) {
        let support = URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if !rebuildingThisRun && Worker.status(dir: support).snapshotReady {
            markInstallComplete()
            return
        }
        bootInstaller(iso: iso, disk: disk)
    }

    private func markInstallComplete() {
        cancelVerifyWatchdog()
        applyState("partition", state: "done")
        applyState("ssh", state: "done")
        applyState("snapshot", state: "done")
        phase = .done
        error = nil
        headline = "Debian is installed and shut down. A snapshot is saved for new machines."
        finishedToLibrary = true
        presentLibraryAndCloseWizard()
    }

    private func bootInstaller(iso: String, disk: String) {
        cancelVerifyWatchdog()
        installerPortOpenSince = nil
        phase = .installing
        sshBoots = 0
        error = nil
        applyState("partition", state: "now")
        headline = "Installing Debian. This takes a few minutes."
        let support = URL(fileURLWithPath: iso).deletingLastPathComponent().deletingLastPathComponent()
        let installer = support.appendingPathComponent("installer", isDirectory: true)
        let target = URL(fileURLWithPath: disk)
        bootVM(step: "partition") {
            try Guest.boot(
                iso: installer.appendingPathComponent("boot.iso"),
                preseed: installer.appendingPathComponent("preseed.img"),
                disk: target
            )
        } onStarted: { [weak self] in
            self?.startSSHPolling()
        }
    }

    func bootForSSH(disk: String) {
        cancelVerifyWatchdog()
        installerPortOpenSince = nil
        phase = .verifyingSSH
        sshBoots += 1
        error = nil
        applyState("partition", state: "done")
        applyState("ssh", state: "now")
        headline = "Starting Debian and verifying SSH login."
        guard autoBootVM else {
            vmGeneration += 1
            vmDelegate.token = vmGeneration
            startSSHPolling()
            scheduleVerifyWatchdog(disk: disk, token: vmGeneration)
            return
        }
        let target = URL(fileURLWithPath: disk)
        bootVM(step: "ssh") {
            try Guest.boot(disk: target, pointer: false)
        } onStarted: { [weak self] in
            guard let self else { return }
            self.startSSHPolling()
            self.scheduleVerifyWatchdog(disk: disk, token: self.vmGeneration)
        }
    }

    private func bootVM(
        step: String,
        make: () throws -> VZVirtualMachine,
        onStarted: (() -> Void)? = nil
    ) {
        do {
            let vm = try make()
            beginRunningActivity()
            vmGeneration += 1
            let token = vmGeneration
            vmDelegate.token = token
            vm.delegate = vmDelegate
            machine = vm
            vm.start { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, token == self.vmGeneration else { return }
                    if case .failure(let err) = result {
                        self.dropMachine()
                        self.failStep(step, err.localizedDescription, headline: "Could not start the virtual machine")
                        return
                    }
                    onStarted?()
                }
            }
        } catch {
            dropMachine()
            failStep(step, error.localizedDescription, headline: "Could not start the virtual machine")
        }
    }

    func vmDidStop(_ token: Int, message: String?) {
        guard token == vmGeneration else { return }
        switch phase {
        case .installing:
            stopSSHPolling()
            cancelVerifyWatchdog()
            dropMachine()
            if let message {
                failStep("partition", message, headline: "Installer failed")
                return
            }
            guard let disk = diskPath else { return }
            if !Worker.status(disk: URL(fileURLWithPath: disk)).installed {
                failStep(
                    "partition",
                    "The installer stopped before partitioning the guest disk.",
                    headline: "Installer failed"
                )
                return
            }
            if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
                saveSnapshot(disk: disk)
                return
            }
            bootForSSH(disk: disk)
        case .verifyingSSH:
            stopSSHPolling()
            cancelVerifyWatchdog()
            dropMachine()
            guard let disk = diskPath else { return }
            if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
                saveSnapshot(disk: disk)
                return
            }
            if sshBoots < 3 {
                bootForSSH(disk: disk)
            } else {
                failStep(
                    "ssh",
                    message ?? "Debian stopped before SSH login succeeded.",
                    headline: "SSH verification failed"
                )
            }
        case .savingSnapshot:
            cancelVerifyWatchdog()
            dropMachine()
            if let disk = diskPath {
                runSnapshotWorker(disk: disk)
            }
        default:
            break
        }
    }

    func startSSHPolling() {
        stopSSHPolling()
        pollSSH()
    }

    func stopSSHPolling() {
        probeToken += 1
        sshTimer?.invalidate()
        sshTimer = nil
        probingSSH = false
        GuestSSH.stop()
    }

    private func scheduleNextSSHPoll(portOpen: Bool = false) {
        sshTimer?.invalidate()
        sshTimer = nil
        guard phase == .installing || phase == .verifyingSSH else { return }
        // Once port 22 is open, back off in production so rapid failed auths before cloud-init
        // finishes writing authorized_keys and 99-vmm.conf don't trigger sshd PerSourcePenalties.
        let interval = (portOpen && sshPollIntervalSeconds >= 0.5)
            ? max(sshPollIntervalSeconds, 5.0)
            : max(0.05, sshPollIntervalSeconds)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.pollSSH()
        }
        RunLoop.main.add(timer, forMode: .common)
        sshTimer = timer
    }

    private func cancelVerifyWatchdog() {
        verifyWatchdogTimer?.invalidate()
        verifyWatchdogTimer = nil
    }

    private func scheduleVerifyWatchdog(disk: String, token: Int) {
        cancelVerifyWatchdog()
        let timeout = max(0.2, sshBootVerifyTimeoutSeconds)
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            self?.verifyBootTimedOut(disk: disk, token: token)
        }
        RunLoop.main.add(timer, forMode: .common)
        verifyWatchdogTimer = timer
    }

    private func verifyBootTimedOut(disk: String, token: Int) {
        guard phase == .verifyingSSH, token == vmGeneration else { return }
        stopSSHPolling()
        cancelVerifyWatchdog()
        if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
            saveSnapshot(disk: disk)
            return
        }
        let running = machine
        dropMachine()
        let nextStep: () -> Void = { [weak self] in
            guard let self, self.phase == .verifyingSSH else { return }
            if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
                self.saveSnapshot(disk: disk)
            } else if self.sshBoots < 3 {
                self.bootForSSH(disk: disk)
            } else {
                self.failStep(
                    "ssh",
                    "Timed out waiting for SSH login to Debian.",
                    headline: "SSH verification failed"
                )
            }
        }
        if let running {
            running.stop { _ in
                DispatchQueue.main.async(execute: nextStep)
            }
        } else {
            nextStep()
        }
    }

    private func transitionWarmInstallerToColdSSHVerify(disk: String) {
        guard phase == .installing else { return }
        stopSSHPolling()
        cancelVerifyWatchdog()
        guard let running = machine else {
            dropMachine()
            bootForSSH(disk: disk)
            return
        }
        if running.canRequestStop, (try? running.requestStop()) != nil {
            let token = vmGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) { [weak self, weak running] in
                guard let self, self.phase == .installing, token == self.vmGeneration else { return }
                self.dropMachine()
                if let running {
                    running.stop { [weak self] _ in
                        DispatchQueue.main.async {
                            guard let self, self.phase == .installing else { return }
                            if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
                                self.saveSnapshot(disk: disk)
                            } else {
                                self.bootForSSH(disk: disk)
                            }
                        }
                    }
                } else {
                    self.bootForSSH(disk: disk)
                }
            }
            return
        }
        dropMachine()
        running.stop { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.phase == .installing else { return }
                if GuestSSH.loggedIn(beside: URL(fileURLWithPath: disk)) {
                    self.saveSnapshot(disk: disk)
                } else {
                    self.bootForSSH(disk: disk)
                }
            }
        }
    }

    private func pollSSH() {
        guard phase == .installing || phase == .verifyingSSH, !probingSSH, let disk = diskPath else { return }
        sshTimer?.invalidate()
        sshTimer = nil
        probingSSH = true
        let token = vmGeneration
        let probe = probeToken
        GuestSSH.probeStatus(beside: URL(fileURLWithPath: disk)) { [weak self] status in
            guard let self, probe == self.probeToken else { return }
            self.probingSSH = false
            guard self.phase == .installing || self.phase == .verifyingSSH,
                  token == self.vmGeneration else { return }
            if status.verified {
                self.saveSnapshot(disk: disk)
                return
            }
            if self.phase == .installing, status.portOpen {
                self.applyState("partition", state: "done")
                self.applyState("ssh", state: "now")
                self.headline = "Starting Debian and verifying SSH login."
                if self.installerPortOpenSince == nil {
                    self.installerPortOpenSince = Date()
                }
                if let since = self.installerPortOpenSince,
                   Date().timeIntervalSince(since) >= self.warmRebootVerifyTimeoutSeconds {
                    self.transitionWarmInstallerToColdSSHVerify(disk: disk)
                    return
                }
            }
            self.scheduleNextSSHPoll(portOpen: status.portOpen)
        }
    }

    private func saveSnapshot(disk: String) {
        stopSSHPolling()
        cancelVerifyWatchdog()
        installerPortOpenSince = nil
        phase = .savingSnapshot
        showInstallerWindow = false
        installerCoordinator.close()
        error = nil
        applyState("partition", state: "done")
        applyState("ssh", state: "done")
        applyState("snapshot", state: "now")
        headline = "SSH login succeeded. Saving snapshot."

        guard let running = machine else {
            runSnapshotWorker(disk: disk)
            return
        }
        if running.canRequestStop, (try? running.requestStop()) != nil {
            let token = vmGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self, self.phase == .savingSnapshot, token == self.vmGeneration else { return }
                self.forceStopForSnapshot(disk: disk)
            }
        } else {
            forceStopForSnapshot(disk: disk)
        }
    }

    private func forceStopForSnapshot(disk: String) {
        let running = machine
        dropMachine()
        if let running {
            running.stop { [weak self] _ in
                DispatchQueue.main.async {
                    self?.runSnapshotWorker(disk: disk)
                }
            }
        } else {
            runSnapshotWorker(disk: disk)
        }
    }

    private func runSnapshotWorker(disk: String) {
        let support = URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let err = Worker.snapshot(dir: support)
            DispatchQueue.main.async {
                guard let self, self.phase == .savingSnapshot else { return }
                if let err {
                    self.failStep(
                        "snapshot",
                        err,
                        headline: "Debian shut down, but the snapshot was not saved."
                    )
                } else {
                    self.markInstallComplete()
                }
            }
        }
    }

    /// Holds a macOS `.userInitiated` activity assertion while the installer or first-boot
    /// verification VM is active so App Nap / RunningBoard never suspends, throttles, or
    /// prioritizes swapping/halting the installer under background or high host memory pressure.
    func beginRunningActivity() {
        guard runningActivity == nil else { return }
        runningActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated,
            reason: "Installing Debian virtual machine"
        )
        HostMemoryPressureMonitor.shared.retainActiveVM()
    }

    func endRunningActivity() {
        guard let token = runningActivity else { return }
        runningActivity = nil
        ProcessInfo.processInfo.endActivity(token)
        HostMemoryPressureMonitor.shared.releaseActiveVM()
    }

    private func dropMachine() {
        endRunningActivity()
        vmGeneration += 1
        vmDelegate.token = vmGeneration
        let running = machine
        machine = nil
        running?.delegate = nil
    }

    private func resetState() {
        cancelVerifyWatchdog()
        installerPortOpenSince = nil
        buffer.removeAll()
        steps = WizardStep.allSteps()
        received = 0
        total = 0
        downloading = false
        error = nil
        readyPath = nil
        diskPath = nil
        cancelled = false
        headline = nil
        phase = .idle
        showInstallerWindow = false
        finishedToLibrary = false
        didPresentLibrary = false
        rebuildingThisRun = false
        sshBoots = 0
    }

    private func applyState(_ id: String, state: String) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].state = state
        if state == "done" || state == "now" {
            for earlier in steps.indices where earlier < index && steps[earlier].state != "done" && steps[earlier].state != "fail" {
                steps[earlier].state = "done"
            }
        }
    }

    private func failStep(_ id: String, _ message: String, headline: String) {
        showInstallerWindow = false
        installerCoordinator.close()
        error = message
        self.headline = headline
        phase = .failed
        applyState(id, state: "fail")
    }

    private func failCurrent() {
        if let index = steps.firstIndex(where: { $0.state == "now" }) ?? steps.firstIndex(where: { $0.state == "wait" }) {
            steps[index].state = "fail"
        }
    }

    private func byteCount(_ n: Double) -> String {
        RustBridge.formatBytes(n)
    }
}

enum SupportDir {
    static var url: URL {
        if let dir = ProcessInfo.processInfo.environment["VMM_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/virtual-machine-manager", isDirectory: true)
    }

    static var snapshotReady: Bool {
        Worker.status(dir: url).snapshotReady
    }

    static var goldenReady: Bool {
        Worker.status(dir: url).goldenReady
    }
}

enum ClonedDisk: Equatable {
    case success(String)
    case failure(String)
}

struct DirStatus {
    var snapshotReady = false
    var goldenReady = false
    var machines: [WorkerMachine] = []
}

struct DiskStatus {
    var key: String?
    var mac: String?
    var ip: String?
    var sshCommand: String?
    var cpu: Int?
    var memoryGB: Int?
    var diskGB: Int?
    var minDiskGB: Int?
    var maxDiskGB: Int?
    var loggedIn = false
    var installed = false
    var paused = false
    var deleteProtected = false
    var memoryBalloon = true
    var preview: String?
    var machineID = false
    var shares: [SharedFolderItem] = []
    var backupCount = 0
    var backupConfigured = false
    var backupApp: String?

    var diskBounds: (current: Int, min: Int, max: Int)? {
        guard let gb = diskGB else { return nil }
        return (gb, minDiskGB ?? gb, maxDiskGB ?? gb)
    }
}

struct GuestIP: Equatable {
    var ip: String?
    var sshReady = false
}

enum Worker {
    static func status(dir: URL) -> DirStatus {
        let (code, text) = RustBridge.call(["cmd": "status-dir", "dir": dir.path])
        guard code == 0, let event = firstEvent(text) else { return DirStatus() }
        return DirStatus(
            snapshotReady: event.snapshotReady ?? false,
            goldenReady: event.goldenReady ?? false,
            machines: event.machines ?? []
        )
    }

    static func status(disk: URL, prepare: Bool = false) -> DiskStatus {
        let (code, text) = RustBridge.call(["cmd": "status-disk", "disk": disk.path, "prepare": prepare])
        guard code == 0, let event = firstEvent(text) else { return DiskStatus() }
        return DiskStatus(
            key: event.key,
            mac: event.mac,
            ip: event.ip,
            sshCommand: event.sshCommand,
            cpu: event.cpu,
            memoryGB: event.memoryGB,
            diskGB: event.diskGB,
            minDiskGB: event.minDiskGB,
            maxDiskGB: event.maxDiskGB,
            loggedIn: event.loggedIn ?? false,
            installed: event.installed ?? false,
            paused: event.paused ?? false,
            deleteProtected: event.deleteProtected ?? false,
            memoryBalloon: event.memoryBalloon ?? true,
            preview: event.preview,
            machineID: event.machineID ?? false,
            shares: event.shares ?? [],
            backupCount: event.backupCount ?? 0,
            backupConfigured: event.backupConfigured ?? false,
            backupApp: event.backupApp
        )
    }

    static func ip(disk: URL) -> GuestIP {
        let (code, text) = RustBridge.call(["cmd": "ip", "disk": disk.path])
        guard code == 0, let event = firstEvent(text) else { return GuestIP() }
        return GuestIP(ip: event.ip, sshReady: event.sshReady ?? false)
    }

    static func sshCommand(disk: URL, ip: String?) -> String? {
        var req: [String: Any] = ["cmd": "ssh-command", "disk": disk.path]
        if let ip, !ip.isEmpty { req["ip"] = ip }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else { return nil }
        return event.sshCommand
    }

    static func sshLauncher(disk: URL, ip: String?) -> URL? {
        var req: [String: Any] = ["cmd": "ssh-command", "disk": disk.path, "launcher": true]
        if let ip, !ip.isEmpty { req["ip"] = ip }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let path = firstEvent(text)?.path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func snapshot(dir: URL) -> String? {
        let (code, text) = RustBridge.call(["cmd": "snapshot", "dir": dir.path])
        return code == 0 ? nil : (message(text) ?? "Could not save the snapshot.")
    }

    static func markPaused(disk: URL) -> String? {
        let (code, text) = RustBridge.call(["cmd": "pause", "disk": disk.path])
        return code == 0 ? nil : (message(text) ?? "Could not pause.")
    }

    static func clearPaused(disk: URL) -> String? {
        let (code, text) = RustBridge.call(["cmd": "unpause", "disk": disk.path])
        return code == 0 ? nil : (message(text) ?? "Could not clear the pause.")
    }

    static func isDeleteProtected(disk: URL) -> Bool {
        let (code, text) = RustBridge.call(["cmd": "delete-protection", "disk": disk.path])
        guard code == 0, let event = firstEvent(text) else { return false }
        return event.deleteProtected ?? false
    }

    @discardableResult
    static func setDeleteProtected(disk: URL, protected: Bool) -> String? {
        let req: [String: Any] = [
            "cmd": "delete-protection",
            "disk": disk.path,
            "protected": protected,
        ]
        let (code, text) = RustBridge.call(req)
        return code == 0 ? nil : (message(text) ?? "Could not update delete protection.")
    }

    static func isMemoryBalloonEnabled(disk: URL) -> Bool {
        let (code, text) = RustBridge.call(["cmd": "memory-balloon", "disk": disk.path])
        guard code == 0, let event = firstEvent(text) else { return true }
        return event.memoryBalloon ?? true
    }

    @discardableResult
    static func setMemoryBalloonEnabled(disk: URL, enabled: Bool) -> String? {
        let req: [String: Any] = [
            "cmd": "memory-balloon",
            "disk": disk.path,
            "enabled": enabled,
        ]
        let (code, text) = RustBridge.call(req)
        return code == 0 ? nil : (message(text) ?? "Could not update memory balloon.")
    }

    static func hardware(disk: URL, cpu: Int? = nil, memoryGB: Int? = nil) -> (Int, Int)? {
        var req: [String: Any] = ["cmd": "hardware", "disk": disk.path]
        if let cpu, let memoryGB {
            req["cpu"] = cpu
            req["memoryGB"] = memoryGB
        }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text),
              let cpu = event.cpu, let memory = event.memoryGB else { return nil }
        return (cpu, memory)
    }

    static func diskSize(disk: URL) -> (current: Int, min: Int, max: Int)? {
        let (code, text) = RustBridge.call(["cmd": "disk", "disk": disk.path])
        guard code == 0, let event = firstEvent(text), let gb = event.diskGB else { return nil }
        return (gb, event.minDiskGB ?? gb, event.maxDiskGB ?? gb)
    }

    static func resizeDisk(disk: URL, gb: Int) -> ((current: Int, min: Int, max: Int)?, String?) {
        let (code, text) = RustBridge.call(["cmd": "disk", "disk": disk.path, "gb": gb])
        guard code == 0 else {
            return (nil, message(text) ?? "Could not resize the disk.")
        }
        guard let event = firstEvent(text), let size = event.diskGB else {
            return (nil, "Could not resize the disk.")
        }
        return ((size, event.minDiskGB ?? size, event.maxDiskGB ?? size), nil)
    }

    static func shares(disk: URL, items: [SharedFolderItem]? = nil) -> [SharedFolderItem] {
        var req: [String: Any] = ["cmd": "shares", "disk": disk.path]
        if let items {
            req["shares"] = items.map { $0.toPayload() }
        }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else { return [] }
        return event.shares ?? []
    }

    static func saveShares(
        disk: URL,
        items: [SharedFolderItem],
        applyLive: Bool = false,
        ip: String? = nil
    ) -> ([SharedFolderItem], String?) {
        var req: [String: Any] = [
            "cmd": "shares",
            "disk": disk.path,
            "shares": items.map { $0.toPayload() },
            "applyLive": applyLive,
        ]
        if let ip, !ip.isEmpty {
            req["ip"] = ip
        }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else {
            return ([], message(text) ?? "Could not update shared folders.")
        }
        return (event.shares ?? [], nil)
    }

    static func syncLiveShares(disk: URL, ip: String? = nil) -> String? {
        var req: [String: Any] = [
            "cmd": "shares",
            "disk": disk.path,
            "applyLive": true,
        ]
        if let ip, !ip.isEmpty {
            req["ip"] = ip
        }
        let (code, text) = RustBridge.call(req)
        guard code == 0 else {
            return message(text) ?? "Could not synchronize shared folders in the running VM."
        }
        return nil
    }

    static func ports(disk: URL, activeOnly: Bool = false) -> [PortForwardItem] {
        let req: [String: Any] = [
            "cmd": "ports",
            "disk": disk.path,
            "activeOnly": activeOnly,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else { return [] }
        return event.ports ?? []
    }

    static func savePorts(
        disk: URL,
        items: [PortForwardItem],
        checkHost: Bool = true
    ) -> ([PortForwardItem], String?) {
        let req: [String: Any] = [
            "cmd": "ports",
            "disk": disk.path,
            "checkHost": checkHost,
            "ports": items.map { $0.toPayload() },
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else {
            return ([], message(text) ?? "Could not update port forwards.")
        }
        return (event.ports ?? [], nil)
    }

    static func checkHostPortAvailable(_ hostPort: Int) -> String? {
        guard (1...65535).contains(hostPort) else {
            return "Mac port must be between 1 and 65535"
        }
        let req: [String: Any] = [
            "cmd": "ports",
            "disk": "",
            "checkHostPort": hostPort,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0 else {
            return message(text) ?? "Mac port \(hostPort) is already in use."
        }
        return nil
    }

    static func sshTunnelArgv(disk: URL, ip: String, hostPort: Int, guestPort: Int) -> [String]? {
        let req: [String: Any] = [
            "cmd": "ports",
            "disk": disk.path,
            "tunnelIP": ip,
            "hostPort": hostPort,
            "guestPort": guestPort,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0, let argv = firstEvent(text)?.tunnelArgv, !argv.isEmpty else { return nil }
        return argv
    }

    static func portConflictOwner(
        hostPort: Int,
        excludingDisk: String,
        dir: URL = SupportDir.url
    ) -> PortForwardConflictOwner? {
        guard (1...65535).contains(hostPort) else { return nil }
        let req: [String: Any] = [
            "cmd": "ports",
            "dir": dir.path,
            "disk": excludingDisk,
            "conflictHostPort": hostPort,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0 else { return nil }
        return firstEvent(text)?.conflictOwner
    }

    @discardableResult
    static func pauseConflictingPorts(
        disk: URL,
        dir: URL = SupportDir.url
    ) -> Bool {
        let req: [String: Any] = [
            "cmd": "ports",
            "dir": dir.path,
            "disk": disk.path,
            "pauseConflicts": true,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0 else { return false }
        return firstEvent(text)?.changed ?? false
    }

    static func probeListeningGuestPorts(disk: URL, ip: String) -> [Int] {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !disk.path.isEmpty, !trimmed.isEmpty else { return [] }
        let req: [String: Any] = [
            "cmd": "ports",
            "disk": disk.path,
            "probeGuestIP": trimmed,
        ]
        let (code, text) = RustBridge.call(req)
        guard code == 0 else { return [] }
        return firstEvent(text)?.detectedPorts ?? []
    }

    static func checkpoints(
        disk: URL,
        op: String = "list",
        id: String? = nil,
        name: String? = nil,
        viaControl: Bool = false
    ) -> ([CheckpointItem], String?) {
        var req: [String: Any] = [
            "cmd": "checkpoints",
            "disk": disk.path,
            "op": op,
            "viaControl": viaControl,
        ]
        if let id, !id.isEmpty { req["id"] = id }
        if let name, !name.isEmpty { req["name"] = name }
        let (code, text) = RustBridge.call(req)
        guard code == 0, let event = firstEvent(text) else {
            return ([], message(text) ?? "Checkpoint operation failed.")
        }
        return (event.checkpoints ?? [], nil)
    }

    static func suggestName() -> String {
        let (code, text) = RustBridge.call(["cmd": "name"])
        guard code == 0, let name = message(text), !name.isEmpty else { return "My Debian" }
        return name
    }

    static func cloneMachine(dir: URL, name: String? = nil, from: String? = nil) -> ClonedDisk {
        var req: [String: Any] = ["cmd": "clone", "dir": dir.path]
        if let name, !name.isEmpty { req["name"] = name }
        if let from, !from.isEmpty { req["from"] = from }
        let (code, text) = RustBridge.call(req)
        if code != 0 {
            return .failure(message(text) ?? "Could not create a virtual machine.")
        }
        guard let disk = diskPath(text) else {
            return .failure("The clone did not name a disk.")
        }
        return .success(disk)
    }

    static func renameMachine(dir: URL, disk: String, name: String) -> ClonedDisk {
        let (code, text) = RustBridge.call(["cmd": "rename", "dir": dir.path, "disk": disk, "name": name])
        if code != 0 {
            return .failure(message(text) ?? "Could not rename the virtual machine.")
        }
        guard let disk = diskPath(text) else {
            return .failure("The rename did not name a disk.")
        }
        return .success(disk)
    }

    static func deleteMachine(dir: URL, disk: String) -> ClonedDisk {
        let (code, text) = RustBridge.call(["cmd": "delete", "dir": dir.path, "disk": disk])
        if code != 0 {
            return .failure(message(text) ?? "Could not delete the virtual machine.")
        }
        guard let disk = diskPath(text) else {
            return .failure("The delete did not name a disk.")
        }
        return .success(disk)
    }

    private static var probeEpoch = 0

    static func probe(disk: URL, done: @escaping (SSHProbeStatus) -> Void) {
        let path = disk.path
        let runForEpoch: (Int) -> Void = { token in
            DispatchQueue.global(qos: .userInitiated).async {
                let (code, text) = RustBridge.call(["cmd": "probe-ssh", "disk": path])
                let status = parseProbeEvent(Data(text.utf8), exitStatus: code)
                DispatchQueue.main.async {
                    done(token == probeEpoch ? status : SSHProbeStatus())
                }
            }
        }
        if Thread.isMainThread {
            runForEpoch(probeEpoch)
        } else {
            DispatchQueue.main.async { runForEpoch(probeEpoch) }
        }
    }

    static func stopProbe() {
        if Thread.isMainThread {
            probeEpoch &+= 1
        } else {
            DispatchQueue.main.async { probeEpoch &+= 1 }
        }
    }

    static func parseProbeEvent(_ data: Data, exitStatus: Int32) -> SSHProbeStatus {
        let text = String(data: data, encoding: .utf8) ?? ""
        let ev = firstEvent(text)
        let verified = exitStatus == 0 && (ev?.state == "done" || ev?.sshReady == true)
        let portOpen = verified || ev?.detail == "port-open"
        return SSHProbeStatus(verified: verified, portOpen: portOpen, ip: ev?.ip)
    }

    private static func firstEvent(_ text: String) -> WorkerEvent? {
        for line in text.split(separator: "\n") {
            if let data = line.data(using: .utf8),
               let event = try? JSONDecoder().decode(WorkerEvent.self, from: data) {
                return event
            }
        }
        return nil
    }

    static func message(_ text: String) -> String? {
        for line in text.split(separator: "\n") {
            if let data = line.data(using: .utf8),
               let event = try? JSONDecoder().decode(WorkerEvent.self, from: data),
               let detail = event.detail, !detail.isEmpty {
                return detail
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func diskPath(_ text: String) -> String? {
        firstEvent(text)?.disk.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Non-capturing `VZVirtualMachineView` for Quick start's inline thumbnail and pop-out preview window.
final class InstallerVMView: VZVirtualMachineView {
    private static weak var activeOwner: InstallerVMView?

    static func activeThumbnail() -> NSImage? {
        guard let owner = activeOwner else { return nil }
        return scanoutThumbnailImage(from: owner, targetSize: Guest.thumbnail)
    }

    weak var targetMachine: VZVirtualMachine? {
        didSet { attachIfReady() }
    }

    override var virtualMachine: VZVirtualMachine? {
        didSet {
            guard virtualMachine != nil else { return }
            disarm()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        capturesSystemKeys = false
        disarm()
    }

    required init?(coder: NSCoder) { nil }

    func detach() {
        targetMachine = nil
        if Self.activeOwner === self {
            Self.activeOwner = nil
        }
        if virtualMachine != nil {
            virtualMachine = nil
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        stripTracking(subview)
        if window != nil {
            disarm()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            if Self.activeOwner === self {
                Self.activeOwner = nil
            }
            if virtualMachine != nil {
                virtualMachine = nil
            }
            return
        }
        attachIfReady()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.attachIfReady()
        }
    }

    override func layout() {
        super.layout()
        if window != nil {
            disarm()
        }
    }

    private func attachIfReady() {
        capturesSystemKeys = false
        guard window != nil, let targetMachine else {
            if Self.activeOwner === self {
                Self.activeOwner = nil
            }
            if virtualMachine != nil {
                virtualMachine = nil
            }
            clearResidualFrame(self)
            return
        }
        if let other = Self.activeOwner, other !== self {
            other.Self_clearMachine()
        }
        Self.activeOwner = self
        if virtualMachine !== targetMachine {
            virtualMachine = targetMachine
        }
        disarm()
    }

    private func Self_clearMachine() {
        if virtualMachine != nil {
            virtualMachine = nil
        }
        clearResidualFrame(self)
    }

    private func disarm() {
        capturesSystemKeys = false
        stripTracking(self)
        guard let window else { return }
        if window.firstResponder === self {
            window.makeFirstResponder(nil)
        }
        NSCursor.unhide()
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        window.invalidateCursorRects(for: self)
    }

    private func stripTracking(_ view: NSView) {
        for area in view.trackingAreas {
            view.removeTrackingArea(area)
        }
        if view !== self {
            view.discardCursorRects()
        }
        for child in view.subviews {
            stripTracking(child)
        }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {}
    override func updateTrackingAreas() {
        if window != nil {
            disarm()
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
        super.addCursorRect(rect, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override func becomeFirstResponder() -> Bool { false }

    override func mouseEntered(with event: NSEvent) {}
    override func mouseExited(with event: NSEvent) {}
    override func mouseMoved(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {}
    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

struct LiveVMPreview: NSViewRepresentable {
    let machine: VZVirtualMachine?

    func makeNSView(context: Context) -> InstallerVMView {
        let view = InstallerVMView(frame: NSRect(origin: .zero, size: Guest.thumbnail))
        view.targetMachine = machine
        return view
    }

    func updateNSView(_ nsView: InstallerVMView, context: Context) {
        nsView.targetMachine = machine
    }

    static func dismantleNSView(_ nsView: InstallerVMView, coordinator: ()) {
        nsView.detach()
    }
}

/// Resizable preview window opened when clicking the inline installer thumbnail.
struct InstallerPreviewPanel: NSViewRepresentable {
    @ObservedObject var wizard: Wizard

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        context.coordinator.scheduleSync(wizard: wizard, host: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.scheduleSync(wizard: wizard, host: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if coordinator.hostView === nsView {
            coordinator.hostView = nil
        }
    }

    func makeCoordinator() -> Coordinator { wizard.installerCoordinator }

    final class Coordinator: NSObject, NSWindowDelegate {
        weak var wizard: Wizard?
        weak var hostView: NSView?
        var window: NSWindow?
        var previewView: InstallerVMView?
        private var appliedRaiseToken = 0
        private var mirrorTimer: Timer?

        init(wizard: Wizard) {
            self.wizard = wizard
        }

        deinit {
            mirrorTimer?.invalidate()
        }

        func scheduleSync(wizard: Wizard, host: NSView?) {
            DispatchQueue.main.async { [weak self, weak wizard, weak host] in
                guard let self, let wizard else { return }
                self.sync(wizard: wizard, host: host ?? self.hostView)
            }
        }

        func sync(wizard: Wizard, host: NSView?) {
            guard wizard.showInstallerWindow else {
                close()
                return
            }
            if let vm = wizard.machine {
                let created = window == nil
                let preview = ensureWindow(host: host)
                preview.targetMachine = vm
                startMirroring()
                if !created && appliedRaiseToken != wizard.installerRaiseToken {
                    raiseAboveQuickStart(host: host)
                }
                appliedRaiseToken = wizard.installerRaiseToken
            } else if wizard.phase == .savingSnapshot {
                mirrorTimer?.invalidate()
                mirrorTimer = nil
                previewView?.detach()
            } else {
                close()
            }
        }

        @discardableResult
        func ensureWindow(host: NSView?) -> InstallerVMView {
            if let window, let previewView {
                _ = window
                return previewView
            }
            let anchor = anchorWindow(host: host)
            let visible = WindowMetrics.visibleFrame(for: anchor)
            let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
            let contentRect = NSWindow.contentRect(forFrameRect: visible, styleMask: styleMask)
            let contentSize = NSSize(
                width: max(Guest.installerMin.width, contentRect.width),
                height: max(Guest.installerMin.height, contentRect.height)
            )
            let preview = InstallerVMView(frame: NSRect(origin: .zero, size: contentSize))
            preview.autoresizingMask = [.width, .height]
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: contentSize),
                styleMask: styleMask,
                backing: .buffered,
                defer: false
            )
            window.title = "Installer"
            window.backgroundColor = .black
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.hidesOnDeactivate = false
            window.level = .normal
            window.contentMinSize = NSSize(
                width: min(Guest.installerMin.width, visible.width),
                height: min(Guest.installerMin.height, visible.height)
            )
            window.contentView = preview
            window.delegate = self
            window.setFrame(visible, display: false)
            self.previewView = preview
            self.window = window
            raiseAboveQuickStart(host: host)
            return preview
        }

        func raiseAboveQuickStart(host: NSView?) {
            guard let window else { return }
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeFirstResponder(nil)
            let anchor = anchorWindow(host: host)
            let visibleAppWindows = (NSWindow.windowNumbers(options: []) ?? [])
                .compactMap { NSApp.window(withWindowNumber: $0.intValue) }
                .filter { $0 !== window && $0.isVisible && !$0.isMiniaturized }
            let frontAppWindow = visibleAppWindows.first
            if NSApp.isActive, (anchor == nil || frontAppWindow == nil || frontAppWindow === anchor) {
                window.makeKeyAndOrderFront(nil)
            } else if let anchor, anchor.windowNumber > 0 {
                window.order(.above, relativeTo: anchor.windowNumber)
            } else if let frontAppWindow, frontAppWindow.windowNumber > 0 {
                window.order(.below, relativeTo: frontAppWindow.windowNumber)
            } else {
                window.orderBack(nil)
            }
        }

        private func anchorWindow(host: NSView?) -> NSWindow? {
            let hostWindow = host?.window.flatMap { $0.isVisible && !$0.isMiniaturized ? $0 : nil }
            return hostWindow ?? NSApp.windows.first {
                (AppWindow.isQuickStart($0) || AppWindow.isMain($0)) && $0.isVisible && !$0.isMiniaturized
            }
        }

        private func startMirroring() {
            sampleMirror()
            guard mirrorTimer == nil else { return }
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.sampleMirror()
            }
            RunLoop.main.add(timer, forMode: .common)
            mirrorTimer = timer
        }

        func sampleMirror() {
            guard let previewView,
                  let shot = scanoutThumbnailImage(from: previewView, targetSize: Guest.thumbnail) else {
                return
            }
            wizard?.thumbnailMirror.image = shot
        }

        func close() {
            mirrorTimer?.invalidate()
            mirrorTimer = nil
            previewView?.detach()
            previewView = nil
            guard let window else { return }
            self.window = nil
            window.delegate = nil
            window.contentView = nil
            window.close()
        }

        func windowWillClose(_ notification: Notification) {
            mirrorTimer?.invalidate()
            mirrorTimer = nil
            previewView?.detach()
            previewView = nil
            window = nil
            DispatchQueue.main.async { [weak wizard] in
                wizard?.showInstallerWindow = false
            }
        }

        func windowDidBecomeKey(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            window.makeFirstResponder(nil)
        }
    }
}

/// Shared NSView base that observes window close/re-key transitions and optional icon-only toolbar locking.
class WindowLifecycleView: NSView {
    var locksIconOnlyToolbar = false
    private var closeObserver: NSObjectProtocol?
    private var keyObserver: NSObjectProtocol?
    private var toolbarObserver: NSKeyValueObservation?
    private var displayModeObserver: NSKeyValueObservation?
    private(set) var closed = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        closeObserver = nil
        keyObserver = nil
        toolbarObserver?.invalidate()
        toolbarObserver = nil
        displayModeObserver?.invalidate()
        displayModeObserver = nil
        closed = false
        if let window {
            if locksIconOnlyToolbar {
                toolbarObserver = window.observe(\.toolbar, options: [.initial, .new]) { [weak self, weak window] _, _ in
                    guard let self, let window else { return }
                    self.enforceToolbar(window)
                }
            }
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.closed = true
                self?.windowWillClose()
            }
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                let reopened = self.closed
                self.closed = false
                self.windowDidBecomeKey(reopened: reopened)
            }
        }
        didAttachWindow()
    }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        toolbarObserver?.invalidate()
        displayModeObserver?.invalidate()
    }

    func enforceToolbar(_ window: NSWindow) {
        guard locksIconOnlyToolbar else { return }
        AppWindow.lockIconOnlyToolbar(window)
        displayModeObserver?.invalidate()
        displayModeObserver = window.toolbar?.observe(\.displayMode, options: [.new]) { [weak window] _, _ in
            guard let window else { return }
            AppWindow.lockIconOnlyToolbar(window)
        }
    }

    func didAttachWindow() {}
    func windowWillClose() {}
    func windowDidBecomeKey(reopened: Bool) {}
}

private struct FitWindowHeight: NSViewRepresentable {
    func makeNSView(context: Context) -> FitView { FitView() }
    func updateNSView(_ nsView: FitView, context: Context) { nsView.fitIfNeeded() }

    final class FitView: WindowLifecycleView {
        private weak var configuredWindow: NSWindow?
        private var initialShowPending = false

        override func didAttachWindow() {
            applyInitialIfNeeded()
        }

        override func windowWillClose() {
            configuredWindow = nil
            initialShowPending = true
        }

        override func windowDidBecomeKey(reopened: Bool) {
            if reopened {
                applyInitialIfNeeded()
            } else if initialShowPending, let window {
                initialShowPending = false
                AppWindow.prepareQuickStartFrame(window, fillScreen: true)
            }
        }

        func fitIfNeeded() {
            guard let window else { return }
            if configuredWindow !== window {
                applyInitialIfNeeded()
                return
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                AppWindow.prepareQuickStartFrame(window, fillScreen: false)
            }
        }

        private func applyInitialIfNeeded() {
            guard let window else { return }
            let needsInitialFill = (configuredWindow !== window)
            configuredWindow = window
            if needsInitialFill {
                initialShowPending = !window.isVisible
            }
            AppWindow.prepareQuickStartFrame(window, fillScreen: needsInitialFill)
            if needsInitialFill {
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window, self.window === window else { return }
                    AppWindow.prepareQuickStartFrame(window, fillScreen: true)
                    if window.isVisible {
                        self.initialShowPending = false
                    }
                }
            }
        }
    }
}

struct QuickStart: View {
    @ObservedObject var wizard: Wizard
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        QuickStartChecklistView(wizard: wizard, compactWindow: false)
            .background { FitWindowHeight() }
            .onAppear {
                wizard.bindSceneActions(
                    openMain: { openWindow(id: "main") },
                    dismissQuickStart: {
                        dismissWindow(id: "quick-start")
                        AppWindow.closeQuickStart()
                    }
                )
                wizard.start()
            }
            .onChange(of: wizard.finishedToLibrary) { _, finished in
                if finished { wizard.presentLibraryAndCloseWizard() }
            }
    }
}

struct QuickStartChecklistView: View {
    @ObservedObject var wizard: Wizard
    var compactWindow: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Set Up Debian 13").font(.title2.weight(.semibold))
                Text("About 10 minutes")
                    .foregroundStyle(.secondary)
            }
            Group {
                if compactWindow {
                    stepList
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            stepList
                        }
                        .onChange(of: currentStepID) { _, id in
                            scrollToCurrent(proxy, id)
                        }
                        .onAppear { scrollToCurrent(proxy, currentStepID) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 12)
                Button("Reset", action: wizard.resetWizard)
                    .vmmGlassButtonStyle()
                    .controlSize(.large)
                if wizard.error != nil || wizard.cancelled {
                    Button("Try Again", action: wizard.retry)
                        .vmmGlassProminentButtonStyle()
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                } else if wizard.phase == .downloading && wizard.readyPath == nil {
                    Button("Cancel", role: .cancel, action: wizard.cancel)
                        .vmmGlassButtonStyle()
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(WindowMetrics.pagePad)
        .frame(
            minWidth: compactWindow ? WindowMetrics.splashWidth : WindowMetrics.quickStartWidth,
            idealWidth: compactWindow ? WindowMetrics.splashWidth : WindowMetrics.quickStart.width,
            maxWidth: compactWindow ? WindowMetrics.splashWidth : .infinity,
            minHeight: compactWindow ? nil : WindowMetrics.quickStartMinHeight,
            idealHeight: compactWindow ? nil : WindowMetrics.quickStart.height,
            maxHeight: compactWindow ? nil : .infinity,
            alignment: .topLeading
        )
        .background { InstallerPreviewPanel(wizard: wizard) }
    }

    private var currentStepID: String? {
        let id = wizard.steps.first { $0.state == "now" }?.id
            ?? wizard.steps.first { $0.state == "fail" }?.id
        return id.map { WizardStep.face(of: $0) }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy, _ id: String?) {
        guard let id else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(id, anchor: .top) }
        }
    }

    private var stepList: some View {
        VMMGroup {
            let shown = wizard.visibleSteps
            ForEach(shown) { step in
                row(step).id(step.id)
                if step.id != shown.last?.id { VMMRowDivider(leadingInset: 40) }
            }
        }
    }

    @ViewBuilder private var progress: some View {
        if wizard.downloading {
            VStack(alignment: .leading, spacing: 4) {
                byteBar
                HStack {
                    Text(wizard.bytesLabel)
                    Spacer()
                    if wizard.total > 0 {
                        Text("\(wizard.percent)%")
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
    }

    private var byteBar: some View {
        VMMGlassProgressBar(value: wizard.total > 0 ? min(max(wizard.fraction, 0), 1) : 0)
            .animation(nil, value: wizard.fraction)
            .accessibilityLabel("Download progress")
            .accessibilityValue(wizard.total > 0 ? "\(wizard.percent) percent" : "Connecting")
    }

    /// Step row: status icon pinned to the centre of the title's first line; only the active step shows detail.
    private func row(_ step: WizardStep) -> some View {
        let isActive = step.state == "now" || step.state == "fail"
        let cancelledHere = wizard.cancelled && isActive
        return HStack(alignment: .top, spacing: 10) {
            statusIcon(step.state, cancelled: cancelledHere)
                .frame(width: 18, height: 17)
            VStack(alignment: .leading, spacing: 6) {
                Text(step.title)
                    .font(.body.weight(isActive ? .semibold : .regular))
                    .foregroundStyle(step.state == "done" || isActive ? .primary : .secondary)
                    .frame(minHeight: 17, alignment: .leading)
                if cancelledHere {
                    Text("Cancelled")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if step.state == "fail" {
                    Text(failCaption)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .help(wizard.error ?? failCaption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if step.id == "download", step.state == "now", !wizard.cancelled {
                    progress
                }
                if step.id == "partition", showsInstaller, let vm = wizard.machine {
                    installerThumbnail(vm)
                }
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var failCaption: String {
        let headline = wizard.headline?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !headline.isEmpty else { return "Failed." }
        return headline.hasSuffix(".") ? headline : headline + "."
    }

    private var showsInstaller: Bool {
        wizard.error == nil
            && wizard.machine != nil
            && (wizard.phase == .installing || wizard.phase == .verifyingSSH)
    }

    private func installerThumbnail(_ vm: VZVirtualMachine) -> some View {
        InstallerThumbnailContent(
            machine: wizard.showInstallerWindow ? nil : vm,
            showMirror: wizard.showInstallerWindow,
            mirror: wizard.thumbnailMirror
        )
        .frame(width: Guest.thumbnail.width, height: Guest.thumbnail.height)
        .background(.black, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            Button(action: wizard.openInstallerWindow) {
                Rectangle().fill(Color.white.opacity(0.001)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Installer")
            .accessibilityHint("Opens a resizable preview at the original size")
        }
        .overlay(alignment: .bottomTrailing) {
            Button("Open Preview", action: wizard.openInstallerWindow)
                .vmmGlassButtonStyle()
                .environment(\.colorScheme, .dark)
                .padding(8)
        }
    }

    @ViewBuilder
    private func statusIcon(_ state: String, cancelled: Bool) -> some View {
        if cancelled {
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
        } else {
            switch state {
            case "done":
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case "now":
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.8)
            case "fail":
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
            default:
                Image(systemName: "circle")
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct InstallerThumbnailContent: View {
    let machine: VZVirtualMachine?
    let showMirror: Bool
    @ObservedObject var mirror: InstallerMirrorModel

    var body: some View {
        ZStack {
            LiveVMPreview(machine: machine)
                .allowsHitTesting(false)
            if showMirror, let image = mirror.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .allowsHitTesting(false)
            }
        }
    }
}
