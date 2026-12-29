import AppKit
import Combine
import Foundation

// MARK: - Typed Control Bridge Protocol (`src/control.rs` <-> Swift)

private struct ControlBridgeRequest: Decodable {
    let op: String
    let from: String?
    let disk: String?
    let start: Bool?
    let name: String?
    let statePath: String?
    let previewPath: String?
    let resume: Bool?
    let action: String?
    let key: String?
}

private struct LiveMachineSnapshot: Encodable {
    let state: String
    let sshReady: Bool
    let ip: String?
    let error: String?
}

private struct ControlErrorReply: Encodable {
    let ok = false
    let error: String
}

private struct ControlOkReply: Encodable {
    let ok = true
}

private struct ControlBoundsReply: Encodable {
    let ok = true
    let minCPU: Int
    let maxCPU: Int
    let minMemoryGB: Int
    let maxMemoryGB: Int

    init() {
        let b = GuestHardware.bounds
        self.minCPU = b.minCPU
        self.maxCPU = b.maxCPU
        self.minMemoryGB = b.minMemoryGB
        self.maxMemoryGB = b.maxMemoryGB
    }
}

private struct ControlListReply: Encodable {
    let ok = true
    let snapshotReady: Bool
    let live: [String: LiveMachineSnapshot]
    let minCPU: Int
    let maxCPU: Int
    let minMemoryGB: Int
    let maxMemoryGB: Int

    init(snapshotReady: Bool, live: [String: LiveMachineSnapshot]) {
        let b = GuestHardware.bounds
        self.snapshotReady = snapshotReady
        self.live = live
        self.minCPU = b.minCPU
        self.maxCPU = b.maxCPU
        self.minMemoryGB = b.minMemoryGB
        self.maxMemoryGB = b.maxMemoryGB
    }
}

private struct ControlMachineReply: Encodable {
    let ok = true
    let disk: String
    let live: LiveMachineSnapshot
    let minCPU: Int
    let maxCPU: Int
    let minMemoryGB: Int
    let maxMemoryGB: Int

    init(disk: String, live: LiveMachineSnapshot) {
        let b = GuestHardware.bounds
        self.disk = disk
        self.live = live
        self.minCPU = b.minCPU
        self.maxCPU = b.maxCPU
        self.minMemoryGB = b.minMemoryGB
        self.maxMemoryGB = b.maxMemoryGB
    }
}

private struct ControlCheckpointStatusReply: Encodable {
    let ok = true
    let state: String
    let ip: String
    let sshReady: Bool
    let minCPU: Int
    let maxCPU: Int
    let minMemoryGB: Int
    let maxMemoryGB: Int

    init(state: String, ip: String, sshReady: Bool) {
        let b = GuestHardware.bounds
        self.state = state
        self.ip = ip
        self.sshReady = sshReady
        self.minCPU = b.minCPU
        self.maxCPU = b.maxCPU
        self.minMemoryGB = b.minMemoryGB
        self.maxMemoryGB = b.maxMemoryGB
    }
}

private struct ControlFreezeReply: Encodable {
    let ok = true
    let savedState: Bool
}

private struct ControlDeleteReply: Encodable {
    let ok = true
    let deleted: String
    let key: String
}

/// Thin `@MainActor` bridge connecting the Rust loopback `ControlServer` (`src/control.rs`)
/// to the live `LibraryModel` and `VZVirtualMachine` sessions without splitting VM ownership.
@MainActor
final class ControlServer {
    private weak var library: LibraryModel?
    private nonisolated(unsafe) var serverHandle: OpaquePointer?
    private nonisolated(unsafe) var callbackID: UInt64 = 0
    private(set) var port: UInt16 = 0
    private nonisolated(unsafe) var stopped = false

    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    nonisolated static func infoURL(in dir: URL = SupportDir.url) -> URL {
        dir.appendingPathComponent("control.json")
    }

    init?(library: LibraryModel, supportURL: URL = SupportDir.url) {
        self.library = library
        let cb = RustBridge.registerCallback { [weak self] in
            Task { @MainActor in
                self?.drainRequests()
            }
        }
        var boundPort: UInt16 = 0
        let ptr = RustBridge.withBytes(supportURL.path) { dPtr, dLen in
            vmm_control_start(dPtr, dLen, RustBridge.cNotifyThunk, cb, &boundPort)
        }
        guard let ptr, boundPort > 0 else {
            RustBridge.unregisterCallback(cb)
            if let ptr { vmm_control_free(ptr) }
            return nil
        }
        self.serverHandle = ptr
        self.callbackID = cb
        self.port = boundPort
    }

    deinit {
        stop()
    }

    nonisolated func stop() {
        guard !stopped else { return }
        stopped = true
        let handle = serverHandle
        let cb = callbackID
        serverHandle = nil
        callbackID = 0
        RustBridge.unregisterCallback(cb)
        if let handle {
            vmm_control_free(handle)
        }
    }

    private func drainRequests() {
        while !stopped, let handle = serverHandle {
            var reqID: UInt64 = 0
            let (_, text) = RustBridge.unpackOptional(vmm_control_next_request(handle, &reqID))
            guard let text else { break }
            guard let req = try? decoder.decode(ControlBridgeRequest.self, from: Data(text.utf8)) else {
                reply(reqID, ControlErrorReply(error: "Invalid bridge request."))
                continue
            }
            guard let library else {
                reply(reqID, ControlErrorReply(error: "Library is unavailable."))
                continue
            }
            dispatchHostRequest(library: library, req: req) { [weak self] encoded in
                self?.sendEncodedReply(reqID, encoded)
            }
        }
    }

    private func encodeReply<T: Encodable>(_ payload: T) -> String {
        (try? encoder.encode(payload)).flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"Could not encode reply."}"#
    }

    private func reply<T: Encodable>(_ reqID: UInt64, _ payload: T) {
        sendEncodedReply(reqID, encodeReply(payload))
    }

    private func sendEncodedReply(_ reqID: UInt64, _ json: String) {
        guard !stopped, let handle = serverHandle else { return }
        RustBridge.withBytes(json) { ptr, len in
            vmm_control_reply(handle, reqID, ptr, len)
        }
    }

    private func dispatchHostRequest(
        library: LibraryModel,
        req: ControlBridgeRequest,
        done: @escaping (String) -> Void
    ) {
        let finish: (any Encodable) -> Void = { [weak self] payload in
            guard let self else { return }
            done(self.encodeReply(payload))
        }
        let finishError: (String) -> Void = { message in
            finish(ControlErrorReply(error: message))
        }

        switch req.op {
        case "list":
            library.refresh()
            var live: [String: LiveMachineSnapshot] = [:]
            for m in library.machines {
                live[m.key] = liveSnapshot(library: library, disk: m.disk)
            }
            finish(ControlListReply(snapshotReady: library.snapshotReady, live: live))

        case "pre-create":
            library.refresh()
            if let from = req.from?.trimmingCharacters(in: .whitespacesAndNewlines),
               !from.isEmpty {
                guard let src = library.resolveMachine(from) else {
                    finishError("Source virtual machine '\(from)' not found.")
                    return
                }
                let srcState = library.machineState(for: src.disk)
                if srcState != "stopped" && srcState != "paused" {
                    finishError("Pause or stop '\(src.name)' before cloning from it (currently \(srcState)).")
                    return
                }
            } else if !library.snapshotReady {
                finishError("No Debian snapshot yet. Open Virtual Machine Manager and finish Quick Start first.")
                return
            }
            finish(ControlBoundsReply())

        case "post-create":
            let disk = req.disk ?? ""
            let shouldStart = req.start ?? true
            library.refresh()
            if library.selected == nil && !disk.isEmpty {
                library.selected = disk
            }
            guard shouldStart else {
                finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))
                return
            }
            startAndAwait(library: library, disk: disk, done: done)

        case "pre-configure":
            library.refresh()
            let disk = req.disk ?? ""
            let name = req.name ?? "machine"
            let state = library.machineState(for: disk)
            guard state == "stopped" else {
                finishError("Stop '\(name)' before changing CPU, memory, disk size, or shared folders (currently \(state)).")
                return
            }
            finish(ControlBoundsReply())

        case "refresh":
            let disk = req.disk ?? ""
            library.refresh()
            if !disk.isEmpty {
                NotificationCenter.default.post(name: .vmmDeleteProtectionChanged, object: disk)
            }
            finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))

        case "reload-balloon":
            let disk = req.disk ?? ""
            library.refresh()
            if !disk.isEmpty {
                let session = library.session(for: disk)
                session.reloadMemoryBalloonSetting()
                NotificationCenter.default.post(name: .vmmMemoryBalloonChanged, object: disk)
            }
            finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))

        case "reload-shares":
            let disk = req.disk ?? ""
            library.refresh()
            if !disk.isEmpty {
                let session = library.session(for: disk)
                _ = session.reloadLiveShares()
            }
            finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))

        case "reload-ports":
            let disk = req.disk ?? ""
            library.refresh()
            if !disk.isEmpty {
                let session = library.session(for: disk)
                let conflictErr = session.reconcilePortForwards()
                NotificationCenter.default.post(name: .vmmPortsChanged, object: disk)
                if let conflictErr {
                    finishError(conflictErr)
                    return
                }
            }
            finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))

        case "checkpoint-status":
            library.refresh()
            let disk = req.disk ?? ""
            let name = req.name ?? "machine"
            let state = library.machineState(for: disk)
            guard state == "stopped" || state == "paused" || state == "running" else {
                finishError("Wait for '\(name)' to finish \(state) before taking or restoring a checkpoint.")
                return
            }
            let session = library.session(for: disk)
            finish(ControlCheckpointStatusReply(
                state: state,
                ip: state == "running" ? (session.ip ?? "") : "",
                sshReady: state == "running" ? session.sshReady : false
            ))

        case "live-checkpoint-freeze":
            let disk = req.disk ?? ""
            let statePath = req.statePath ?? ""
            let previewPath = req.previewPath ?? ""
            guard !disk.isEmpty, !statePath.isEmpty, !previewPath.isEmpty else {
                finishError("Missing live checkpoint staging paths.")
                return
            }
            let session = library.session(for: disk)
            session.freezeForLiveCheckpoint(
                stateURL: URL(fileURLWithPath: statePath),
                previewURL: URL(fileURLWithPath: previewPath)
            ) { result in
                switch result {
                case .success(let savedState):
                    finish(ControlFreezeReply(savedState: savedState))
                case .failure(let err):
                    finishError(err.localizedDescription)
                }
            }

        case "live-checkpoint-thaw":
            let disk = req.disk ?? ""
            guard !disk.isEmpty else {
                finish(ControlOkReply())
                return
            }
            let session = library.session(for: disk)
            session.thawAfterLiveCheckpoint { errMsg in
                NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: disk)
                if let errMsg {
                    finishError(errMsg)
                } else {
                    finish(ControlOkReply())
                }
            }

        case "checkpoint-changed":
            let disk = req.disk ?? ""
            if !disk.isEmpty {
                NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: disk)
            }
            finish(ControlOkReply())

        case "memory-changed":
            let disk = req.disk ?? ""
            if !disk.isEmpty {
                NotificationCenter.default.post(name: .vmmMemoryChanged, object: disk)
            }
            finish(ControlOkReply())

        case "pre-checkpoint-restore":
            let disk = req.disk ?? ""
            guard !disk.isEmpty else {
                finish(ControlOkReply())
                return
            }
            library.session(for: disk).prepareForCheckpointRestore {
                finish(ControlOkReply())
            }

        case "post-checkpoint-restore":
            let disk = req.disk ?? ""
            let shouldResume = req.resume ?? false
            if !disk.isEmpty {
                library.session(for: disk).reloadAfterCheckpointRestore()
                NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: disk)
            }
            library.refresh()
            if shouldResume && !disk.isEmpty {
                startAndAwait(library: library, disk: disk, done: done)
                return
            }
            finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))

        case "vm-action":
            handleVMAction(library: library, req: req, done: done)

        default:
            finishError("Unknown host bridge operation '\(req.op)'.")
        }
    }

    private func handleVMAction(
        library: LibraryModel,
        req: ControlBridgeRequest,
        done: @escaping (String) -> Void
    ) {
        library.refresh()
        let action = req.action ?? ""
        let disk = req.disk ?? ""
        let key = req.key ?? ""
        let name = req.name ?? ""

        let finish: (any Encodable) -> Void = { [weak self] payload in
            guard let self else { return }
            done(self.encodeReply(payload))
        }
        let finishError: (String) -> Void = { message in
            finish(ControlErrorReply(error: message))
        }

        switch action {
        case "start", "resume":
            startAndAwait(library: library, disk: disk, done: done)

        case "pause":
            let state = library.machineState(for: disk)
            if state == "paused" {
                finish(ControlMachineReply(disk: disk, live: liveSnapshot(library: library, disk: disk)))
                return
            }
            guard state == "running" || state == "pausing" else {
                finishError("Cannot pause '\(name)' while \(state).")
                return
            }
            let session = library.session(for: disk)
            session.pauseGuest { [weak self] in
                Task { @MainActor in
                    guard let self, !self.stopped else {
                        done(#"{"ok":false,"error":"Control server stopped."}"#)
                        return
                    }
                    library.refresh()
                    if let err = session.error, !session.paused {
                        done(self.encodeReply(ControlErrorReply(error: err)))
                    } else {
                        done(self.encodeReply(ControlMachineReply(
                            disk: disk,
                            live: self.liveSnapshot(library: library, disk: disk)
                        )))
                    }
                }
            }

        case "stop":
            let session = library.session(for: disk)
            session.halt()
            awaitState(of: session, timeout: 20.0, condition: { !session.stopping }) { [weak self] in
                guard let self, !self.stopped else {
                    done(#"{"ok":false,"error":"Control server stopped."}"#)
                    return
                }
                library.refresh()
                done(self.encodeReply(ControlMachineReply(
                    disk: disk,
                    live: self.liveSnapshot(library: library, disk: disk)
                )))
            }

        case "delete":
            library.removeHeadless(disk) { err in
                if let err {
                    finishError(err)
                } else {
                    finish(ControlDeleteReply(deleted: name, key: key))
                }
            }

        case "rename":
            switch library.renameHeadless(disk, to: name) {
            case .failure(let err):
                finishError(err)
            case .success(let newDisk):
                finish(ControlMachineReply(disk: newDisk, live: liveSnapshot(library: library, disk: newDisk)))
            }

        default:
            finishError("Unsupported control action '\(action)'.")
        }
    }

    private func presentAppForHumanStart(library: LibraryModel) {
        guard let app = NSApp, app.activationPolicy() == .regular else { return }
        if app.isHidden {
            app.unhide(nil)
        }
        if library.openBrowserWindows.isEmpty {
            library.openMainWindow?()
        }
        app.activate(ignoringOtherApps: true)
        if let window = app.windows.first(where: { $0.canBecomeMain && !$0.isMiniaturized })
            ?? app.windows.first(where: { $0.canBecomeMain }) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func startAndAwait(
        library: LibraryModel,
        disk: String,
        done: @escaping (String) -> Void
    ) {
        if !disk.isEmpty {
            library.selected = disk
        }
        presentAppForHumanStart(library: library)
        let session = library.session(for: disk)
        let currentState = library.machineState(for: disk)
        if currentState == "stopped" || currentState == "paused" {
            session.bootDisk(disk, pointer: true)
        }
        awaitState(of: session, timeout: 30.0, condition: { !session.starting && !session.pausing && !session.stopping }) { [weak self] in
            guard let self, !self.stopped else {
                done(#"{"ok":false,"error":"Control server stopped."}"#)
                return
            }
            library.refresh()
            if session.stopped, let err = session.error {
                done(self.encodeReply(ControlErrorReply(error: err)))
                return
            }
            done(self.encodeReply(ControlMachineReply(
                disk: disk,
                live: self.liveSnapshot(library: library, disk: disk)
            )))
        }
    }

    private func liveSnapshot(library: LibraryModel, disk: String) -> LiveMachineSnapshot {
        let session = library.session(for: disk)
        let state = library.machineState(for: disk)
        let ip = (state == "running" && !(session.ip ?? "").isEmpty) ? session.ip : nil
        let err = !(session.error ?? "").isEmpty ? session.error : nil
        return LiveMachineSnapshot(
            state: state,
            sshReady: state == "running" ? session.sshReady : false,
            ip: ip,
            error: err
        )
    }

    private func awaitState(
        of session: GuestSession,
        timeout: TimeInterval,
        condition: @escaping () -> Bool,
        completion: @escaping () -> Void
    ) {
        if condition() {
            completion()
            return
        }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sub = session.objectWillChange.sink { _ in
            continuation.yield(())
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            continuation.finish()
        }
        Task { @MainActor [weak self] in
            defer {
                sub.cancel()
                timer.cancel()
            }
            for await _ in stream {
                if self?.stopped != false || condition() { break }
            }
            completion()
        }
    }
}
