import Combine
import Foundation

/// Thin `@MainActor` bridge connecting the Rust loopback `ControlServer` (`src/control.rs`)
/// to the live `LibraryModel` and `VZVirtualMachine` sessions without splitting VM ownership.
final class ControlServer {
    private weak var library: LibraryModel?
    private var serverHandle: OpaquePointer?
    private var callbackID: UInt64 = 0
    private(set) var port: UInt16 = 0
    private var stopped = false

    static func infoURL(in dir: URL = SupportDir.url) -> URL {
        dir.appendingPathComponent("control.json")
    }

    init?(library: LibraryModel, supportURL: URL = SupportDir.url) {
        self.library = library
        let cb = RustBridge.registerCallback { [weak self] in
            self?.drainRequests()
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

    func stop() {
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
            guard let req = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                reply(reqID, ["ok": false, "error": "Invalid bridge request."])
                continue
            }
            guard let library else {
                reply(reqID, ["ok": false, "error": "Library is unavailable."])
                continue
            }
            dispatchHostRequest(library: library, req: req) { [weak self] payload in
                self?.reply(reqID, payload)
            }
        }
    }

    private func reply(_ reqID: UInt64, _ payload: [String: Any]) {
        guard !stopped, let handle = serverHandle else { return }
        let json = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"Could not encode reply."}"#
        RustBridge.withBytes(json) { ptr, len in
            vmm_control_reply(handle, reqID, ptr, len)
        }
    }

    private func dispatchHostRequest(
        library: LibraryModel,
        req: [String: Any],
        done: @escaping ([String: Any]) -> Void
    ) {
        let op = (req["op"] as? String) ?? ""
        switch op {
        case "list":
            library.refresh()
            var live: [String: [String: Any]] = [:]
            for m in library.machines {
                live[m.key] = liveSnapshot(library: library, disk: m.disk)
            }
            done(withBounds([
                "ok": true,
                "snapshotReady": library.snapshotReady,
                "live": live,
            ]))

        case "pre-create":
            library.refresh()
            if let from = (req["from"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !from.isEmpty {
                guard let src = library.resolveMachine(from) else {
                    done(["ok": false, "error": "Source virtual machine '\(from)' not found."])
                    return
                }
                let srcState = library.machineState(for: src.disk)
                if srcState != "stopped" && srcState != "paused" {
                    done([
                        "ok": false,
                        "error": "Pause or stop '\(src.name)' before cloning from it (currently \(srcState)).",
                    ])
                    return
                }
            } else if !library.snapshotReady {
                done(["ok": false, "error": "No Debian snapshot yet. Open Virtual Machine Manager and finish Quick Start first."])
                return
            }
            done(withBounds(["ok": true]))

        case "post-create":
            let disk = (req["disk"] as? String) ?? ""
            let shouldStart = (req["start"] as? Bool) ?? true
            library.refresh()
            if library.selected == nil && !disk.isEmpty {
                library.selected = disk
            }
            guard shouldStart else {
                done(withBounds([
                    "ok": true,
                    "disk": disk,
                    "live": liveSnapshot(library: library, disk: disk),
                ]))
                return
            }
            startAndAwait(library: library, disk: disk, done: done)

        case "pre-configure":
            library.refresh()
            let disk = (req["disk"] as? String) ?? ""
            let name = (req["name"] as? String) ?? "machine"
            let state = library.machineState(for: disk)
            guard state == "stopped" else {
                done([
                    "ok": false,
                    "error": "Stop '\(name)' before changing CPU, memory, disk size, or shared folders (currently \(state)).",
                ])
                return
            }
            done(withBounds(["ok": true]))

        case "refresh":
            let disk = (req["disk"] as? String) ?? ""
            library.refresh()
            done(withBounds([
                "ok": true,
                "disk": disk,
                "live": liveSnapshot(library: library, disk: disk),
            ]))

        case "vm-action":
            handleVMAction(library: library, req: req, done: done)

        default:
            done(["ok": false, "error": "Unknown host bridge operation '\(op)'."])
        }
    }

    private func handleVMAction(
        library: LibraryModel,
        req: [String: Any],
        done: @escaping ([String: Any]) -> Void
    ) {
        library.refresh()
        let action = (req["action"] as? String) ?? ""
        let disk = (req["disk"] as? String) ?? ""
        let key = (req["key"] as? String) ?? ""
        let name = (req["name"] as? String) ?? ""

        switch action {
        case "start", "resume":
            startAndAwait(library: library, disk: disk, done: done)

        case "pause":
            let state = library.machineState(for: disk)
            if state == "paused" {
                done(withBounds([
                    "ok": true,
                    "disk": disk,
                    "live": liveSnapshot(library: library, disk: disk),
                ]))
                return
            }
            guard state == "running" || state == "pausing" else {
                done(["ok": false, "error": "Cannot pause '\(name)' while \(state)."])
                return
            }
            let session = library.session(for: disk)
            session.pauseGuest { [weak self] in
                DispatchQueue.main.async {
                    guard let self, !self.stopped else {
                        done(["ok": false, "error": "Control server stopped."])
                        return
                    }
                    library.refresh()
                    if let err = session.error, !session.paused {
                        done(["ok": false, "error": err])
                    } else {
                        done(self.withBounds([
                            "ok": true,
                            "disk": disk,
                            "live": self.liveSnapshot(library: library, disk: disk),
                        ]))
                    }
                }
            }

        case "stop":
            let session = library.session(for: disk)
            session.halt()
            awaitState(of: session, timeout: 20.0, condition: { !session.stopping }) { [weak self] in
                guard let self, !self.stopped else {
                    done(["ok": false, "error": "Control server stopped."])
                    return
                }
                library.refresh()
                done(self.withBounds([
                    "ok": true,
                    "disk": disk,
                    "live": self.liveSnapshot(library: library, disk: disk),
                ]))
            }

        case "delete":
            if let err = library.removeHeadless(disk) {
                done(["ok": false, "error": err])
            } else {
                done(["ok": true, "deleted": name, "key": key])
            }

        case "rename":
            switch library.renameHeadless(disk, to: name) {
            case .failure(let err):
                done(["ok": false, "error": err])
            case .success(let newDisk):
                done(withBounds([
                    "ok": true,
                    "disk": newDisk,
                    "live": liveSnapshot(library: library, disk: newDisk),
                ]))
            }

        default:
            done(["ok": false, "error": "Unsupported control action '\(action)'."])
        }
    }

    private func startAndAwait(
        library: LibraryModel,
        disk: String,
        done: @escaping ([String: Any]) -> Void
    ) {
        let session = library.session(for: disk)
        let currentState = library.machineState(for: disk)
        if currentState == "stopped" || currentState == "paused" {
            session.bootDisk(disk, pointer: true)
        }
        awaitState(of: session, timeout: 30.0, condition: { !session.starting && !session.pausing && !session.stopping }) { [weak self] in
            guard let self, !self.stopped else {
                done(["ok": false, "error": "Control server stopped."])
                return
            }
            library.refresh()
            if session.stopped, let err = session.error {
                done(["ok": false, "error": err])
                return
            }
            done(self.withBounds([
                "ok": true,
                "disk": disk,
                "live": self.liveSnapshot(library: library, disk: disk),
            ]))
        }
    }

    private func liveSnapshot(library: LibraryModel, disk: String) -> [String: Any] {
        let session = library.session(for: disk)
        let state = library.machineState(for: disk)
        var info: [String: Any] = [
            "state": state,
            "sshReady": state == "running" ? session.sshReady : false,
        ]
        if state == "running", let ip = session.ip, !ip.isEmpty {
            info["ip"] = ip
        }
        if let err = session.error, !err.isEmpty {
            info["error"] = err
        }
        return info
    }

    private func withBounds(_ base: [String: Any]) -> [String: Any] {
        let b = GuestHardware.bounds
        var out = base
        out["minCPU"] = b.minCPU
        out["maxCPU"] = b.maxCPU
        out["minMemoryGB"] = b.minMemoryGB
        out["maxMemoryGB"] = b.maxMemoryGB
        return out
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
