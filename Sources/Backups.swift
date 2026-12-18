import SwiftUI
import AppKit

// MARK: - Data Transfer Models

struct SqliteDatabaseDTO: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var label: String?
    var restorePath: String?
    var sqliteCommand: String?
    var sqliteRestoreCommand: String?

    var id: String { "\(name)::\(path)" }

    enum CodingKeys: String, CodingKey {
        case name, path, label
        case restorePath = "restore_path"
        case sqliteCommand = "sqlite_command"
        case sqliteRestoreCommand = "sqlite_restore_command"
    }

    init(
        name: String,
        path: String,
        label: String? = nil,
        restorePath: String? = nil,
        sqliteCommand: String? = nil,
        sqliteRestoreCommand: String? = nil
    ) {
        self.name = name
        self.path = path
        self.label = label
        self.restorePath = restorePath
        self.sqliteCommand = sqliteCommand
        self.sqliteRestoreCommand = sqliteRestoreCommand
    }
}

struct BackupConfigDTO: Codable, Equatable {
    var app: String?
    var paths: [String]
    var keep: Int
    var destination: String?
    var patterns: [String] = []
    var excludePatterns: [String] = []
    var excludeCaches: Bool = false
    var excludeIfPresent: [String] = []
    var keepExcludeTags: Bool = false
    var sqliteDatabases: [SqliteDatabaseDTO] = []
    var configExists: Bool = false
    var configSource: String = "uninitialized"

    enum CodingKeys: String, CodingKey {
        case app, paths, keep, destination, patterns
        case excludePatterns = "exclude_patterns"
        case excludeCaches = "exclude_caches"
        case excludeIfPresent = "exclude_if_present"
        case keepExcludeTags = "keep_exclude_tags"
        case sqliteDatabases = "sqlite_databases"
        case configExists
        case configSource
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        keep = try c.decodeIfPresent(Int.self, forKey: .keep) ?? 10
        destination = try c.decodeIfPresent(String.self, forKey: .destination)
        patterns = try c.decodeIfPresent([String].self, forKey: .patterns) ?? []
        excludePatterns = try c.decodeIfPresent([String].self, forKey: .excludePatterns) ?? []
        excludeCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeCaches) ?? false
        excludeIfPresent = try c.decodeIfPresent([String].self, forKey: .excludeIfPresent) ?? []
        keepExcludeTags = try c.decodeIfPresent(Bool.self, forKey: .keepExcludeTags) ?? false
        sqliteDatabases = try c.decodeIfPresent([SqliteDatabaseDTO].self, forKey: .sqliteDatabases) ?? []
        configExists = try c.decodeIfPresent(Bool.self, forKey: .configExists) ?? false
        configSource = try c.decodeIfPresent(String.self, forKey: .configSource) ?? "uninitialized"
    }
}

struct BackupSnapshotDTO: Codable, Equatable, Identifiable {
    let id: String
    let vm: String
    let app: String?
    let createdAtEpochSec: UInt64
    let paths: [String]
    let archive: String
    let bytes: UInt64
    let sha256: String
    let note: String?
    let fileCount: Int?
    let sqliteCount: Int?
    let durationMs: UInt64?
    let format: String?
    let logicalBytes: UInt64?
    let addedBytes: UInt64?
    let reusedFiles: Int?
    let changedFiles: Int?
}

struct BackupToolVersionsDTO: Codable, Equatable {
    let borg: String?
    let borgLatest: String?
    let borgmatic: String?
    let borgmaticLatest: String?
}

struct BackupStateDTO: Codable, Equatable {
    let vm: String?
    let configPath: String?
    let repoPath: String?
    let repoBytes: UInt64?
    let toolVersions: BackupToolVersionsDTO?
    var config: BackupConfigDTO
    let snapshots: [BackupSnapshotDTO]
    let pathKinds: [String: String]?
}

struct BrowseMountDTO: Codable, Equatable {
    let mountPath: String
    let initialPath: String
    let online: Bool
}

private struct BackupWorkerEventDTO: Decodable {
    let reqId: UInt64
    let op: String
    let ok: Bool
    let error: String?
    let state: BackupStateDTO?
    let manifest: BackupSnapshotDTO?
    let mount: BrowseMountDTO?
    let backupId: String?
    let tool: String?
    let toolVersions: BackupToolVersionsDTO?
}

// MARK: - Channel-Driven Rust Backup Store (Zero Mutexes)

final class BackupChannelStore: ObservableObject {
    @Published private(set) var state: BackupStateDTO?
    @Published private(set) var loading = false
    @Published private(set) var backingUp = false
    @Published private(set) var mountingBrowse = false
    @Published private(set) var updatingTool: String?
    @Published private(set) var busyOp: String?
    @Published var error: String?
    @Published var status: String?

    private var diskPath: String = ""
    private var handle: OpaquePointer?
    private var callbackID: UInt64 = 0
    private var nextReqID: UInt64 = 1
    private var pendingMountCompletion: ((Result<BrowseMountDTO, Error>) -> Void)?

    deinit {
        disconnect()
    }

    func attach(disk: String) {
        guard disk != diskPath || handle == nil else { return }
        disconnect()
        diskPath = disk
        state = nil
        error = nil
        status = nil
        guard !disk.isEmpty else { return }

        let cb = RustBridge.registerCallback { [weak self] in
            self?.drainEvents()
        }
        let ptr = RustBridge.withBytes(disk) { dPtr, dLen in
            vmm_backup_new(dPtr, dLen, RustBridge.cNotifyThunk, cb)
        }
        guard let ptr else {
            RustBridge.unregisterCallback(cb)
            error = "Could not start backup worker."
            return
        }
        handle = ptr
        callbackID = cb
        load()
    }

    func disconnect() {
        let oldHandle = handle
        let oldCB = callbackID
        handle = nil
        callbackID = 0
        RustBridge.unregisterCallback(oldCB)
        if let oldHandle {
            vmm_backup_free(oldHandle)
        }
        resetBusy(failing: "Cancelled.")
    }

    /// Clear in-flight flags and fail any pending mount, so the UI never stays busy without a worker reply.
    private func resetBusy(failing message: String) {
        busyOp = nil
        backingUp = false
        loading = false
        mountingBrowse = false
        updatingTool = nil
        let cb = pendingMountCompletion
        pendingMountCompletion = nil
        cb?(.failure(NSError(domain: "VirtualMachineManager", code: 1, userInfo: [NSLocalizedDescriptionKey: message])))
    }

    func load() {
        loading = true
        send(["op": "load"])
    }

    func addPaths(_ paths: [String]) {
        let cleaned = paths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        error = nil
        status = nil
        busyOp = "add-paths"
        applyOptimistic { cfg in
            for path in cleaned where !cfg.paths.contains(path) {
                cfg.paths.append(path)
            }
        }
        send(["op": "add-paths", "paths": cleaned])
    }

    func removePath(_ path: String) {
        error = nil
        status = nil
        busyOp = "remove-path"
        applyOptimistic { cfg in cfg.paths.removeAll { $0 == path } }
        send(["op": "remove-path", "path": path])
    }

    /// Shows a config edit immediately. The guest round-trip (SSH write + state refresh) replaces it,
    /// and a failed edit reloads the real state.
    private func applyOptimistic(_ edit: (inout BackupConfigDTO) -> Void) {
        guard var next = state else { return }
        edit(&next.config)
        if next != state {
            state = next
        }
    }

    func runBackup() {
        error = nil
        status = nil
        backingUp = true
        busyOp = "backup"
        send(["op": "backup"])
    }

    func restore(backupId: String) {
        error = nil
        status = nil
        busyOp = "restore"
        send(["op": "restore", "backupId": backupId, "preBackup": true])
    }

    func delete(backupId: String) {
        error = nil
        status = nil
        busyOp = "delete"
        send(["op": "delete", "backupId": backupId])
    }

    func saveConfig(
        paths: [String]? = nil,
        patterns: [String]? = nil,
        excludePatterns: [String]? = nil,
        sqliteDatabases: [SqliteDatabaseDTO]? = nil
    ) {
        error = nil
        status = nil
        busyOp = "save-config"
        applyOptimistic { cfg in
            if let paths { cfg.paths = paths }
            if let patterns { cfg.patterns = patterns }
            if let excludePatterns { cfg.excludePatterns = excludePatterns }
            if let sqliteDatabases { cfg.sqliteDatabases = sqliteDatabases }
        }
        var req: [String: Any] = ["op": "save-config"]
        if let paths { req["paths"] = paths }
        if let patterns { req["patterns"] = patterns }
        if let excludePatterns { req["exclude_patterns"] = excludePatterns }
        if let sqliteDatabases {
            req["sqlite_databases"] = sqliteDatabases.map { db -> [String: Any] in
                var entry: [String: Any] = ["name": db.name, "path": db.path]
                if let label = db.label, !label.isEmpty { entry["label"] = label }
                if let rp = db.restorePath, !rp.isEmpty { entry["restore_path"] = rp }
                if let cmd = db.sqliteCommand, !cmd.isEmpty { entry["sqlite_command"] = cmd }
                if let rcmd = db.sqliteRestoreCommand, !rcmd.isEmpty { entry["sqlite_restore_command"] = rcmd }
                return entry
            }
        }
        send(req)
    }

    func updateTools() {
        error = nil
        status = nil
        updatingTool = "all"
        busyOp = "update-tool"
        send(["op": "update-tool", "tool": "all"])
    }

    func mountBrowse(completion: @escaping (Result<BrowseMountDTO, Error>) -> Void) {
        guard !mountingBrowse else {
            completion(.failure(NSError(domain: "VirtualMachineManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Already mounting."])))
            return
        }
        error = nil
        mountingBrowse = true
        pendingMountCompletion = completion
        send(["op": "mount-browse"])
    }

    func unmountBrowse() {
        send(["op": "unmount-browse"])
    }

    @discardableResult
    private func send(_ payload: [String: Any]) -> UInt64 {
        guard let handle else {
            resetBusy(failing: "Backup worker is not running.")
            error = "Backup worker is not running."
            return 0
        }
        let reqID = nextReqID
        nextReqID &+= 1
        var body = payload
        body["reqId"] = reqID
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let json = String(data: data, encoding: .utf8) else {
            resetBusy(failing: "Could not encode backup request.")
            error = "Could not encode backup request."
            return reqID
        }
        RustBridge.withBytes(json) { ptr, len in
            vmm_backup_send(handle, ptr, len)
        }
        return reqID
    }

    private func drainEvents() {
        guard let handle else { return }
        let (_, text) = RustBridge.unpackOptional(vmm_backup_poll(handle))
        guard let text, !text.isEmpty else { return }
        let decoder = JSONDecoder()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = String(line).data(using: .utf8),
                  let ev = try? decoder.decode(BackupWorkerEventDTO.self, from: data) else {
                continue
            }
            handleEvent(ev)
        }
    }

    private func handleEvent(_ ev: BackupWorkerEventDTO) {
        switch ev.op {
        case "load":
            loading = false
            if ev.ok, let s = ev.state {
                state = s
            } else if let err = ev.error {
                error = err
            }

        case "add-paths", "remove-path", "save-rules", "save-config":
            busyOp = nil
            if ev.ok, let s = ev.state {
                state = s
                error = nil
            } else {
                error = ev.error ?? "Could not update backup settings."
                load()
            }

        case "update-tool":
            let tool = ev.tool ?? updatingTool ?? "all"
            let hadBorg = !(state?.toolVersions?.borg?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let hadBorgmatic = !(state?.toolVersions?.borgmatic?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let verb = (hadBorg && hadBorgmatic) ? "Updated" : "Installed"
            updatingTool = nil
            busyOp = nil
            if ev.ok {
                if let s = ev.state {
                    state = s
                }
                if tool == "all" || tool == "both" {
                    let borgVer = ev.toolVersions?.borg?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let bmVer = ev.toolVersions?.borgmatic?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let borgVer, !borgVer.isEmpty, let bmVer, !bmVer.isEmpty {
                        status = "\(verb) Borg \(borgVer) and Borgmatic \(bmVer)."
                    } else {
                        status = "\(verb) Borg and Borgmatic."
                    }
                } else {
                    let ver = tool == "borg" ? ev.toolVersions?.borg : ev.toolVersions?.borgmatic
                    let label = tool == "borg" ? "Borg" : "Borgmatic"
                    if let ver, !ver.isEmpty {
                        status = "\(verb) \(label) to \(ver)."
                    } else {
                        status = "\(verb) \(label)."
                    }
                }
                error = nil
            } else {
                let targetLabel = (tool == "all" || tool == "both") ? "Borg and Borgmatic" : tool
                error = ev.error ?? "Could not \(verb.lowercased()) \(targetLabel)."
            }

        case "backup":
            backingUp = false
            busyOp = nil
            if ev.ok {
                if let s = ev.state {
                    state = s
                }
                if let m = ev.manifest {
                    status = Self.backupSummary(m)
                } else {
                    status = "Backup complete."
                }
                error = nil
            } else {
                error = ev.error ?? "Backup failed."
            }

        case "restore":
            busyOp = nil
            if ev.ok {
                if let s = ev.state {
                    state = s
                }
                status = "Backup restored."
                error = nil
            } else {
                error = ev.error ?? "Could not restore backup."
            }

        case "delete":
            busyOp = nil
            if ev.ok {
                if let s = ev.state {
                    state = s
                }
                status = "Backup deleted."
                error = nil
            } else {
                error = ev.error ?? "Could not delete backup."
            }

        case "mount-browse":
            mountingBrowse = false
            let cb = pendingMountCompletion
            pendingMountCompletion = nil
            if ev.ok, let mount = ev.mount {
                cb?(.success(mount))
            } else {
                let msg = ev.error ?? "Could not open VM files for browsing."
                error = msg
                cb?(.failure(NSError(
                    domain: "VirtualMachineManager",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: msg]
                )))
            }

        case "unmount-browse":
            break

        default:
            busyOp = nil
            backingUp = false
            loading = false
            mountingBrowse = false
            if !ev.ok, let err = ev.error {
                error = err
            }
        }
    }

    private static func backupSummary(_ m: BackupSnapshotDTO) -> String {
        let added = formatBytes(m.addedBytes ?? m.bytes)
        let files = m.fileCount ?? 0
        if let reused = m.reusedFiles, reused > 0 {
            let changed = m.changedFiles ?? max(0, files - reused)
            return "Backed up \(files) files (+\(added) new · \(changed) changed, \(reused) reused)"
        }
        return "Backed up \(files) files (\(added) stored)"
    }
}

// MARK: - Native macOS Liquid Glass Backups View

struct MachineBackupsView: View {
    private enum SourceMode: String, CaseIterable, Identifiable {
        case directories
        case patterns

        var id: String { rawValue }
        var title: String {
            switch self {
            case .directories: return "Source Directories"
            case .patterns: return "Patterns"
            }
        }
    }

    private enum PatternPrefix: String, CaseIterable, Identifiable {
        case root = "R"
        case include = "+"
        case exclude = "-"
        case noRecurse = "!"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .root: return "Root (R)"
            case .include: return "Include (+)"
            case .exclude: return "Exclude (-)"
            case .noRecurse: return "No-Recurse (!)"
            }
        }
    }

    private enum PendingBackupAction: Equatable {
        case updateTools
        case runBackup
        case restore(String)
        case delete(String)
        case addPaths([String])
        case removePath(String)
        case saveConfig(
            paths: [String]?,
            patterns: [String]?,
            excludePatterns: [String]?,
            sqliteDatabases: [SqliteDatabaseDTO]?
        )
    }

    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool
    var sshReady: Bool = false
    var onStartMachine: (() -> Void)? = nil

    @ObservedObject private var store: BackupChannelStore

    init(
        disk: String,
        running: Bool,
        paused: Bool,
        transitioning: Bool,
        sshReady: Bool = false,
        store: BackupChannelStore = BackupChannelStore(),
        onStartMachine: (() -> Void)? = nil
    ) {
        self.disk = disk
        self.running = running
        self.paused = paused
        self.transitioning = transitioning
        self.sshReady = sshReady
        self.store = store
        self.onStartMachine = onStartMachine
    }

    @State private var sourceMode: SourceMode = .directories
    @State private var userSelectedMode = false

    private enum BackupsSegment: String, CaseIterable, Identifiable {
        case history = "History"
        case configure = "Configure"
        var id: String { rawValue }
    }

    @State private var selectedSegment: BackupsSegment = .history
    @State private var hoveredSegment: BackupsSegment? = nil
    @Namespace private var segmentNamespace

    private enum ComposerField: Hashable {
        case dirPath
        case patternBody
        case excludePattern
        case sqliteName
        case sqlitePath
    }

    @FocusState private var focusedField: ComposerField?

    @State private var showingSourceComposer = false
    @State private var newDirPath = ""
    @State private var newPatternPrefix: PatternPrefix = .root
    @State private var newPatternBody = ""

    @State private var showingExcludeComposer = false
    @State private var newExcludePattern = ""

    @State private var showingSqliteComposer = false
    @State private var newSqliteName = ""
    @State private var newSqlitePath = ""

    @State private var pendingRestore: BackupSnapshotDTO?
    @State private var pendingDelete: BackupSnapshotDTO?
    @State private var pendingAction: PendingBackupAction?
    @State private var showingAllHistory = false
    @State private var sawStarting = false
    @State private var hasLoadedOnce = false

    private var config: BackupConfigDTO? { store.state?.config }
    private var paths: [String] { config?.paths ?? [] }
    private var patterns: [String] { config?.patterns ?? [] }
    private var excludePatterns: [String] { config?.excludePatterns ?? [] }
    private var sqliteDatabases: [SqliteDatabaseDTO] { config?.sqliteDatabases ?? [] }
    private var pathKinds: [String: String] { store.state?.pathKinds ?? [:] }
    private var snapshots: [BackupSnapshotDTO] { store.state?.snapshots ?? [] }

    private var hasAnyBackupSource: Bool {
        !paths.isEmpty
            || patterns.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("R ") }
            || !sqliteDatabases.isEmpty
    }

    private var isBusy: Bool { store.backingUp || store.busyOp != nil || pendingAction != nil }
    private var guestOnline: Bool { running && !paused && !transitioning }

    private var isWaitingToBackupOrRestore: Bool {
        switch pendingAction {
        case .runBackup, .restore:
            return true
        default:
            return false
        }
    }

    private func runOrStart(_ action: PendingBackupAction) {
        if guestOnline && sshReady {
            pendingAction = nil
            sawStarting = false
            execute(action)
        } else {
            store.error = nil
            store.status = nil
            pendingAction = action
            sawStarting = false
            if !guestOnline {
                onStartMachine?()
            }
        }
    }

    private func execute(_ action: PendingBackupAction) {
        switch action {
        case .updateTools:
            store.updateTools()
        case .runBackup:
            store.runBackup()
        case .restore(let backupId):
            store.restore(backupId: backupId)
        case .delete(let backupId):
            store.delete(backupId: backupId)
        case .addPaths(let paths):
            store.addPaths(paths)
        case .removePath(let path):
            store.removePath(path)
        case .saveConfig(let paths, let patterns, let excludePatterns, let sqliteDatabases):
            store.saveConfig(
                paths: paths,
                patterns: patterns,
                excludePatterns: excludePatterns,
                sqliteDatabases: sqliteDatabases
            )
        }
    }

    private func executePendingIfReady() {
        guard guestOnline && sshReady, let action = pendingAction else { return }
        pendingAction = nil
        sawStarting = false
        execute(action)
    }

    private func syncSourceModeFromState(_ state: BackupStateDTO?) {
        guard !userSelectedMode, let cfg = state?.config else { return }
        if !cfg.patterns.isEmpty && cfg.paths.isEmpty {
            sourceMode = .patterns
        } else if !cfg.paths.isEmpty {
            sourceMode = .directories
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.state != nil && !needsToolInstall {
                    backupsSegmentPicker

                    if selectedSegment == .history {
                        statusHeader
                        historySection
                    } else {
                        sourcesSection
                        sqliteDatabasesSection
                        excludePatternsSection
                        toolsSection
                    }
                } else {
                    statusHeader
                    if store.state != nil {
                        toolsSection
                    }
                }
            }
            .animation(hasLoadedOnce ? .spring(response: 0.34, dampingFraction: 0.86) : nil, value: needsToolInstall)
            .animation(hasLoadedOnce ? .spring(response: 0.32, dampingFraction: 0.86) : nil, value: isUpdatingTools)
            .animation(hasLoadedOnce ? .spring(response: 0.32, dampingFraction: 0.86) : nil, value: store.backingUp)
            .animation(hasLoadedOnce ? .spring(response: 0.30, dampingFraction: 0.86) : nil, value: snapshots.isEmpty)
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            "Backup Error",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.error = nil } }
            ),
            presenting: store.error
        ) { _ in
            Button("OK", role: .cancel) { store.error = nil }
        } message: { message in
            Text(message)
        }
        .alert(
            "Restore Backup?",
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            presenting: pendingRestore
        ) { snap in
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                pendingRestore = nil
                runOrStart(.restore(snap.id))
            }
        } message: { snap in
            Text("Restore files from \(formatDate(snap.createdAtEpochSec)) into this VM? A safety backup is saved first.")
        }
        .alert(
            "Delete Backup?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { snap in
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                pendingDelete = nil
                runOrStart(.delete(snap.id))
            }
        } message: { snap in
            Text("Delete the backup from \(formatDate(snap.createdAtEpochSec))?")
        }
        .onAppear {
            store.attach(disk: disk)
        }
        .onChange(of: disk) { _, newDisk in
            selectedSegment = .history
            userSelectedMode = false
            showingSourceComposer = false
            showingExcludeComposer = false
            showingSqliteComposer = false
            showingAllHistory = false
            newDirPath = ""
            newPatternBody = ""
            newExcludePattern = ""
            newSqliteName = ""
            newSqlitePath = ""
            pendingAction = nil
            sawStarting = false
            hasLoadedOnce = false
            store.attach(disk: newDisk)
        }
        .onChange(of: store.state) { _, newState in
            syncSourceModeFromState(newState)
            if newState != nil && !hasLoadedOnce {
                DispatchQueue.main.async {
                    hasLoadedOnce = true
                }
            }
        }
        .onChange(of: guestOnline) { _, isOnline in
            if isOnline {
                store.load()
            }
            executePendingIfReady()
        }
        .onChange(of: sshReady) { _, ready in
            if ready && guestOnline {
                store.load()
            }
            executePendingIfReady()
        }
        .onChange(of: transitioning) { wasTransitioning, isTransitioning in
            guard pendingAction != nil else { return }
            if !wasTransitioning && isTransitioning {
                sawStarting = true
            } else if wasTransitioning && !isTransitioning && sawStarting && !running {
                pendingAction = nil
                sawStarting = false
            }
        }
    }

    // MARK: - Tool Versions

    private var borgVersion: String? {
        let v = store.state?.toolVersions?.borg?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }

    private var borgLatestVersion: String? {
        let v = store.state?.toolVersions?.borgLatest?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }

    private var borgmaticVersion: String? {
        let v = store.state?.toolVersions?.borgmatic?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }

    private var borgmaticLatestVersion: String? {
        let v = store.state?.toolVersions?.borgmaticLatest?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }

    private var borgHasUpdate: Bool {
        if let cur = borgVersion, let latest = borgLatestVersion {
            return isNewerVersion(latest, than: cur)
        }
        return false
    }

    private var borgmaticHasUpdate: Bool {
        if let cur = borgmaticVersion, let latest = borgmaticLatestVersion {
            return isNewerVersion(latest, than: cur)
        }
        return false
    }

    /// Only report missing tools once the state has loaded, so the page does not flash the install state.
    private var needsToolInstall: Bool {
        store.state != nil && (borgVersion == nil || borgmaticVersion == nil)
    }

    private var hasToolUpdate: Bool {
        !needsToolInstall && (borgHasUpdate || borgmaticHasUpdate)
    }

    private var isUpdatingTools: Bool {
        store.updatingTool != nil || pendingAction == .updateTools
    }

    private var toolUpdateFooter: String? {
        guard hasToolUpdate, !isUpdatingTools else { return nil }
        var parts: [String] = []
        if borgHasUpdate, let latest = borgLatestVersion { parts.append("Borg \(latest)") }
        if borgmaticHasUpdate, let latest = borgmaticLatestVersion { parts.append("Borgmatic \(latest)") }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " and ") + (parts.count == 1 ? " is available." : " are available.")
    }

    // MARK: - 1. Status

    private var waitingVMSubtitle: String {
        if guestOnline { return "Connecting" }
        return paused ? "Resuming virtual machine" : "Starting virtual machine"
    }

    private var isRestoring: Bool {
        if store.busyOp == "restore" { return true }
        if case .restore = pendingAction { return true }
        return false
    }

    private var isWaitingToRestore: Bool {
        if case .restore = pendingAction { return true }
        return false
    }

    private var isWaitingToBackup: Bool {
        if case .runBackup = pendingAction { return true }
        return false
    }

    private var lastSnapshot: BackupSnapshotDTO? { sortedSnapshots.first }

    private var heroTone: VMMHeroStatusTone {
        if store.state == nil && store.error == nil { return .neutral }
        if needsToolInstall { return .neutral }
        if store.backingUp || isRestoring || isWaitingToBackupOrRestore { return .neutral }
        return lastSnapshot == nil ? .neutral : .success
    }

    private var heroTitle: String {
        if store.state == nil && store.error == nil { return "Checking backups…" }
        if needsToolInstall {
            return isUpdatingTools ? "Installing…" : "Set Up Backups"
        }
        if isRestoring { return "Restoring…" }
        if store.backingUp || isWaitingToBackup { return "Backing Up…" }
        return lastSnapshot == nil ? "No Backups" : "Last Backup"
    }

    private var heroSubtitle: String? {
        if store.state == nil && store.error == nil { return nil }
        if needsToolInstall {
            if isUpdatingTools {
                return pendingAction == .updateTools ? waitingVMSubtitle : "Borg and Borgmatic"
            }
            return "Requires Borg and Borgmatic"
        }
        if isRestoring {
            return isWaitingToRestore ? waitingVMSubtitle : "Saving safety backup"
        }
        if store.backingUp || isWaitingToBackup {
            if isWaitingToBackup { return waitingVMSubtitle }
            if let status = store.status, !status.isEmpty { return status }
            return "Creating snapshot"
        }
        if let snap = lastSnapshot {
            return "\(formatDate(snap.createdAtEpochSec)), \(snapshotSizeText(snap))"
        }
        return hasAnyBackupSource ? "Ready to back up" : "Add a source in Configure"
    }

    private var backupsSegmentPicker: some View {
        VMMGlassContainer(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(BackupsSegment.allCases) { seg in
                    let active = selectedSegment == seg
                    let hovered = hoveredSegment == seg
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            selectedSegment = seg
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(seg.rawValue)
                                .font(.system(size: 11, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .primary : .secondary)
                            if seg == .configure && hasToolUpdate {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 6.5, height: 6.5)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 23)
                        .contentShape(Capsule())
                        .vmmGlassTabSurface(
                            active: active,
                            hovered: hovered,
                            id: "backups-segment-tab",
                            namespace: segmentNamespace
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredSegment = inside ? seg : (hoveredSegment == seg ? nil : hoveredSegment)
                    }
                }
            }
            .padding(2.5)
            .background { VMMGlassTabRailBackground() }
        }
    }

    private var heroIndeterminate: Bool {
        (store.state == nil && store.error == nil)
            || (needsToolInstall && isUpdatingTools)
            || store.backingUp
            || isRestoring
            || isWaitingToBackupOrRestore
    }

    private var statusHeader: some View {
        VMMHeroStatusCard(
            tone: heroTone,
            title: heroTitle,
            subtitle: heroSubtitle,
            indeterminate: heroIndeterminate
        ) {
            if store.state == nil && store.error == nil {
                EmptyView()
            } else if needsToolInstall {
                if !isUpdatingTools {
                    Button("Install") { runOrStart(.updateTools) }
                        .vmmGlassProminentButtonStyle()
                        .disabled(isBusy)
                }
            } else if store.backingUp || isRestoring || isWaitingToBackupOrRestore {
                EmptyView()
            } else {
                Button("Back Up Now") {
                    runOrStart(.runBackup)
                }
                .vmmGlassProminentButtonStyle()
                .disabled(!hasAnyBackupSource || isBusy)
                .help(!hasAnyBackupSource ? "Add a source directory, pattern, or SQLite database first" : "Back Up Now")
            }
        }
    }

    // MARK: - 2. History

    private var sortedSnapshots: [BackupSnapshotDTO] {
        snapshots.sorted { $0.createdAtEpochSec > $1.createdAtEpochSec }
    }

    private var historySection: some View {
        let all = sortedSnapshots
        let visible = showingAllHistory ? all : Array(all.prefix(3))
        return VMMSection("History") {
            if visible.isEmpty {
                emptyRow
            } else {
                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, snap in
                    if idx > 0 {
                        VMMRowDivider()
                    }
                    snapshotRow(snap)
                }
                if all.count > 3 {
                    VMMRowDivider()
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showingAllHistory.toggle()
                        }
                    } label: {
                        Text(showingAllHistory ? "Show Less" : "Show All (\(all.count))")
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func snapshotRow(_ snap: BackupSnapshotDTO) -> some View {
        VMMRow(title: formatDate(snap.createdAtEpochSec), value: snapshotSizeText(snap)) {
            HStack(spacing: 2) {
                VMMRowIconButton(systemImage: "arrow.counterclockwise", help: "Restore…", disabled: isBusy) {
                    pendingRestore = snap
                }
                VMMRowIconButton(systemImage: "trash", help: "Delete…", destructive: true, disabled: isBusy) {
                    pendingDelete = snap
                }
            }
        }
        .contextMenu {
            Button("Restore…") {
                pendingRestore = snap
            }
            .disabled(isBusy)

            Divider()

            Button("Delete…", role: .destructive) {
                pendingDelete = snap
            }
            .disabled(isBusy)
        }
    }

    private func snapshotSizeText(_ snap: BackupSnapshotDTO) -> String {
        let sizeBytes = (snap.logicalBytes ?? 0) > 0 ? (snap.logicalBytes ?? snap.bytes) : snap.bytes
        return formatBytes(sizeBytes)
    }

    // MARK: - 3. Source Directories / Patterns (mutually exclusive pop-up)

    private var sourcesSection: some View {
        VMMSection {
            VMMSectionHeader {
                glassMenuPicker(
                    title: sourceMode.title,
                    help: "Source",
                    selection: Binding(
                        get: { sourceMode },
                        set: { handleSourceModeSwitch(to: $0) }
                    ),
                    options: SourceMode.allCases,
                    label: { $0.title }
                )
                .controlSize(.small)
                .disabled(isBusy)
                .padding(.leading, -6)
            } trailing: {
                VMMHeaderAddButton(
                    help: sourceMode == .directories ? "Add Directory" : "Add Pattern",
                    active: showingSourceComposer,
                    disabled: isBusy
                ) {
                    showingSourceComposer.toggle()
                }
            }
        } content: {
            if sourceMode == .directories {
                if showingSourceComposer {
                    VStack(spacing: 8) {
                        TextField("Path", text: $newDirPath)
                            .vmmGlassInput(cornerRadius: 9, height: 26, focused: focusedField == .dirPath)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($focusedField, equals: .dirPath)
                            .disabled(isBusy)
                            .onSubmit { commitAddDirectory() }
                        HStack(spacing: 6) {
                            Spacer()
                            chooseButton { newDirPath = $0 }
                                .controlSize(.small)
                            Button("Add") { commitAddDirectory() }
                                .controlSize(.small)
                                .vmmGlassProminentButtonStyle()
                                .disabled(newDirPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.05))
                    if !paths.isEmpty { VMMRowDivider() }
                }
                if paths.isEmpty && !showingSourceComposer {
                    emptyRow
                } else {
                    ForEach(Array(paths.enumerated()), id: \.element) { idx, path in
                        if idx > 0 {
                            VMMRowDivider(leadingInset: 40)
                        }
                        VMMRow(systemImage: iconForPath(path, kinds: pathKinds), title: displayPath(path), help: path) {
                            removeButton(help: "Remove \(path)") {
                                runOrStart(.removePath(path))
                            }
                        }
                        .contextMenu { removeMenuItem { runOrStart(.removePath(path)) } }
                    }
                }
            } else {
                if showingSourceComposer {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            glassMenuPicker(
                                title: newPatternPrefix.title,
                                help: "R root, + include, - exclude, ! no-recurse",
                                selection: $newPatternPrefix,
                                options: PatternPrefix.allCases,
                                label: { $0.title }
                            )
                            .controlSize(.small)

                            TextField("Pattern", text: $newPatternBody)
                                .vmmGlassInput(cornerRadius: 9, height: 26, focused: focusedField == .patternBody)
                                .font(.system(size: 12, design: .monospaced))
                                .focused($focusedField, equals: .patternBody)
                                .disabled(isBusy)
                                .onSubmit { commitAddPattern() }
                        }
                        HStack(spacing: 6) {
                            Spacer()
                            chooseButton { newPatternBody = $0 }
                                .controlSize(.small)
                            Button("Add") { commitAddPattern() }
                                .controlSize(.small)
                                .vmmGlassProminentButtonStyle()
                                .disabled(newPatternBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.05))
                    if !patterns.isEmpty { VMMRowDivider() }
                }
                if patterns.isEmpty && !showingSourceComposer {
                    emptyRow
                } else {
                    ForEach(Array(patterns.enumerated()), id: \.offset) { idx, raw in
                        if idx > 0 {
                            VMMRowDivider()
                        }
                        patternRow(raw, index: idx)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func patternRow(_ raw: String, index idx: Int) -> some View {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let knownPrefixes = ["R ", "+ ", "- ", "! "]
        if let match = knownPrefixes.first(where: { trimmed.hasPrefix($0) }) {
            let prefix = String(match.trimmingCharacters(in: .whitespaces))
            let body = String(trimmed.dropFirst(match.count))
            HStack(spacing: 10) {
                VMMPatternPrefixBadge(prefix: prefix)
                Text(body)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(raw)
                Spacer(minLength: 8)
                removeButton(help: "Remove \(raw)") { removePattern(at: idx) }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
            .contextMenu { removeMenuItem { removePattern(at: idx) } }
        } else {
            VMMRow(title: raw, monospaced: true) {
                removeButton(help: "Remove \(raw)") { removePattern(at: idx) }
            }
            .contextMenu { removeMenuItem { removePattern(at: idx) } }
        }
    }

    private func removePattern(at idx: Int) {
        guard patterns.indices.contains(idx) else { return }
        var copy = patterns
        copy.remove(at: idx)
        runOrStart(.saveConfig(paths: nil, patterns: copy, excludePatterns: nil, sqliteDatabases: nil))
    }

    private func handleSourceModeSwitch(to next: SourceMode) {
        guard next != sourceMode else { return }
        userSelectedMode = true
        sourceMode = next
        showingSourceComposer = false

        if next == .patterns && !paths.isEmpty {
            let converted = paths.map { "R \($0)" }
            runOrStart(.saveConfig(paths: nil, patterns: converted, excludePatterns: nil, sqliteDatabases: nil))
        } else if next == .directories && !patterns.isEmpty {
            let roots = patterns.compactMap { raw -> String? in
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.hasPrefix("R ") else { return nil }
                let body = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                return body.isEmpty ? nil : body
            }
            if !roots.isEmpty {
                runOrStart(.saveConfig(paths: roots, patterns: nil, excludePatterns: nil, sqliteDatabases: nil))
            } else {
                runOrStart(.saveConfig(paths: nil, patterns: [], excludePatterns: nil, sqliteDatabases: nil))
            }
        }
    }

    private func commitAddDirectory() {
        let trimmed = newDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        newDirPath = ""
        showingSourceComposer = false
        runOrStart(.addPaths([trimmed]))
    }

    private func commitAddPattern() {
        let body = newPatternBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let full = "\(newPatternPrefix.rawValue) \(body)"
        newPatternBody = ""
        showingSourceComposer = false
        runOrStart(.saveConfig(paths: nil, patterns: patterns + [full], excludePatterns: nil, sqliteDatabases: nil))
    }

    // MARK: - 4. Exclude Patterns

    private var excludePatternsSection: some View {
        VMMSection("Exclude Patterns") {
            VMMHeaderAddButton(help: "Add Exclude Pattern", active: showingExcludeComposer, disabled: isBusy) {
                showingExcludeComposer.toggle()
            }
        } content: {
            if showingExcludeComposer {
                composerRow {
                    TextField("Pattern", text: $newExcludePattern)
                        .vmmGlassInput(cornerRadius: 9, height: 26, focused: focusedField == .excludePattern)
                        .font(.system(size: 12, design: .monospaced))
                        .focused($focusedField, equals: .excludePattern)
                        .disabled(isBusy)
                        .onSubmit { commitAddExcludePattern() }
                } add: {
                    Button("Add") { commitAddExcludePattern() }
                        .controlSize(.small)
                        .vmmGlassProminentButtonStyle()
                        .disabled(newExcludePattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                }
                if !excludePatterns.isEmpty { VMMRowDivider() }
            }
            if excludePatterns.isEmpty && !showingExcludeComposer {
                emptyRow
            } else {
                ForEach(Array(excludePatterns.enumerated()), id: \.offset) { idx, raw in
                    if idx > 0 {
                        VMMRowDivider()
                    }
                    VMMRow(title: raw, monospaced: true) {
                        removeButton(help: "Remove \(raw)") { removeExcludePattern(at: idx) }
                    }
                    .contextMenu { removeMenuItem { removeExcludePattern(at: idx) } }
                }
            }
        }
    }

    private func removeExcludePattern(at idx: Int) {
        guard excludePatterns.indices.contains(idx) else { return }
        var copy = excludePatterns
        copy.remove(at: idx)
        runOrStart(.saveConfig(paths: nil, patterns: nil, excludePatterns: copy, sqliteDatabases: nil))
    }

    private func commitAddExcludePattern() {
        let value = newExcludePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        newExcludePattern = ""
        showingExcludeComposer = false
        runOrStart(.saveConfig(paths: nil, patterns: nil, excludePatterns: excludePatterns + [value], sqliteDatabases: nil))
    }

    // MARK: - 5. SQLite Databases

    private var sqliteDatabasesSection: some View {
        VMMSection("SQLite Databases") {
            VMMHeaderAddButton(help: "Add Database", active: showingSqliteComposer, disabled: isBusy) {
                showingSqliteComposer.toggle()
            }
        } content: {
            if showingSqliteComposer {
                VStack(spacing: 8) {
                    TextField("Name", text: $newSqliteName)
                        .vmmGlassInput(cornerRadius: 9, height: 26, focused: focusedField == .sqliteName)
                        .focused($focusedField, equals: .sqliteName)
                        .disabled(isBusy)
                    HStack(spacing: 6) {
                        TextField("Path", text: $newSqlitePath)
                            .vmmGlassInput(cornerRadius: 9, height: 26, focused: focusedField == .sqlitePath)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($focusedField, equals: .sqlitePath)
                            .disabled(isBusy)
                            .onSubmit { commitAddSqliteDatabase() }
                        chooseButton { first in
                            newSqlitePath = first
                            if newSqliteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let stem = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
                                if !stem.isEmpty {
                                    newSqliteName = stem
                                }
                            }
                        }
                        .controlSize(.small)
                        Button("Add") { commitAddSqliteDatabase() }
                            .controlSize(.small)
                            .vmmGlassProminentButtonStyle()
                            .disabled(
                                newSqliteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || newSqlitePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || isBusy
                            )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.05))
                if !sqliteDatabases.isEmpty { VMMRowDivider() }
            }
            if sqliteDatabases.isEmpty && !showingSqliteComposer {
                emptyRow
            } else {
                ForEach(Array(sqliteDatabases.enumerated()), id: \.element.id) { idx, db in
                    if idx > 0 {
                        VMMRowDivider()
                    }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(db.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .lineLimit(1)
                            Text(displayPath(db.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(db.path)
                        }
                        Spacer(minLength: 8)
                        removeButton(help: "Remove \(db.name)") { removeSqliteDatabase(at: idx) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .contextMenu { removeMenuItem { removeSqliteDatabase(at: idx) } }
                }
            }
        }
    }

    private func removeSqliteDatabase(at idx: Int) {
        guard sqliteDatabases.indices.contains(idx) else { return }
        var copy = sqliteDatabases
        copy.remove(at: idx)
        runOrStart(.saveConfig(paths: nil, patterns: nil, excludePatterns: nil, sqliteDatabases: copy))
    }

    private func commitAddSqliteDatabase() {
        let name = newSqliteName.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = newSqlitePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !path.isEmpty else { return }
        newSqliteName = ""
        newSqlitePath = ""
        showingSqliteComposer = false
        let entry = SqliteDatabaseDTO(name: name, path: path)
        runOrStart(.saveConfig(paths: nil, patterns: nil, excludePatterns: nil, sqliteDatabases: sqliteDatabases + [entry]))
    }

    // MARK: - 6. Tools

    private var toolsSection: some View {
        VMMSection("Tools", footer: toolUpdateFooter) {
            if isUpdatingTools && !needsToolInstall {
                ProgressView()
                    .controlSize(.mini)
            } else if hasToolUpdate {
                Button("Update") { runOrStart(.updateTools) }
                    .vmmGlassButtonStyle()
                    .disabled(isBusy)
            }
        } content: {
            VMMRow(title: "Borg", value: borgVersion ?? (isUpdatingTools ? "Installing…" : "Not installed"))
            VMMRowDivider()
            VMMRow(title: "Borgmatic", value: borgmaticVersion ?? (isUpdatingTools ? "Installing…" : "Not installed"))
        }
    }

    // MARK: - Shared Controls

    private var emptyRow: some View {
        Text("None")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .padding(.horizontal, 12)
    }

    private func removeButton(help: String, action: @escaping () -> Void) -> some View {
        VMMRowIconButton(systemImage: "minus", help: help, destructive: true, disabled: isBusy, action: action)
    }

    private func removeMenuItem(_ action: @escaping () -> Void) -> some View {
        Button("Remove", role: .destructive, action: action)
            .disabled(isBusy)
    }

    private func chooseButton(onPicked: @escaping (String) -> Void) -> some View {
        Button("Choose…") {
            openNativeGuestFilePicker { picked in
                if let first = picked.first {
                    onPicked(first)
                }
            }
        }
        .vmmGlassButtonStyle()
        .disabled(transitioning || isBusy || store.mountingBrowse)
    }

    /// Liquid Glass pop-up menu for a mutually exclusive choice (docs/ui-spec.md §1: pop-up menus are control layer).
    private func glassMenuPicker<Option: Hashable & Identifiable>(
        title: String,
        help: String,
        selection: Binding<Option>,
        options: [Option],
        label: @escaping (Option) -> String
    ) -> some View {
        Menu {
            Picker(help, selection: selection) {
                ForEach(options) { option in
                    Text(label(option)).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(title)
        }
        .menuStyle(.button)
        .vmmGlassButtonStyle()
        .fixedSize()
        .help(help)
    }

    /// Inline composer: concentric Liquid Glass fields on a subtle tinted tray with trailing Add button.
    private func composerRow<Fields: View, Add: View>(
        @ViewBuilder fields: () -> Fields,
        @ViewBuilder add: () -> Add
    ) -> some View {
        HStack(spacing: 6) {
            fields()
            add()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.045))
    }

    // MARK: - Native File Picker

    private func openNativeGuestFilePicker(onPicked: @escaping ([String]) -> Void) {
        let vmName = store.state?.vm ?? "Debian VM"
        store.mountBrowse { result in
            switch result {
            case .failure:
                break
            case .success(let mount):
                GuestOpenPanelPresenter.present(
                    mount: mount,
                    vmName: vmName,
                    onPicked: onPicked,
                    onClosed: {
                        store.unmountBrowse()
                    }
                )
            }
        }
    }
}

// MARK: - Real macOS NSOpenPanel Backed by Ephemeral Localhost WebDAV Mount

private final class GuestMountPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private let rawMountRoot: String
    private let resolvedMountRoot: String
    private let vmName: String

    init(mountPath: String, vmName: String) {
        let raw = URL(fileURLWithPath: mountPath).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: mountPath).resolvingSymlinksInPath().standardizedFileURL.path
        self.rawMountRoot = raw.hasSuffix("/") && raw.count > 1 ? String(raw.dropLast()) : raw
        self.resolvedMountRoot = resolved.hasSuffix("/") && resolved.count > 1 ? String(resolved.dropLast()) : resolved
        self.vmName = vmName
    }

    func guestPath(for url: URL) -> String? {
        let candidate = url.standardizedFileURL.path
        for root in [rawMountRoot, resolvedMountRoot] {
            if candidate == root {
                return "/"
            }
            let prefix = root + "/"
            if candidate.hasPrefix(prefix) {
                return "/" + candidate.dropFirst(prefix.count)
            }
        }
        return nil
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        guestPath(for: url) != nil
    }

    func panel(_ sender: Any, validate url: URL) throws {
        if guestPath(for: url) == nil {
            throw NSError(
                domain: "VirtualMachineManager",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Select files or folders inside \(vmName).",
                ]
            )
        }
    }
}

private enum GuestOpenPanelPresenter {
    static func present(
        mount: BrowseMountDTO,
        vmName: String,
        onPicked: @escaping ([String]) -> Void,
        onClosed: @escaping () -> Void
    ) {
        let panel = NSOpenPanel()
        let delegate = GuestMountPanelDelegate(mountPath: mount.mountPath, vmName: vmName)
        panel.delegate = delegate
        panel.title = "Choose from \(vmName)"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = URL(fileURLWithPath: mount.initialPath, isDirectory: true)

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            _ = delegate
            if response == .OK {
                let picked = panel.urls.compactMap { delegate.guestPath(for: $0) }
                if !picked.isEmpty {
                    onPicked(Array(Set(picked)).sorted())
                }
            }
            onClosed()
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }
}

// MARK: - Version Comparison

func isNewerVersion(_ candidate: String, than installed: String) -> Bool {
    let a = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = installed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !a.isEmpty, !b.isEmpty, a != b else { return false }

    func numericParts(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), let n = Int(part), n >= 0 else {
                return nil
            }
            nums.append(n)
        }
        return nums
    }

    if let lhs = numericParts(a), let rhs = numericParts(b) {
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let lv = i < lhs.count ? lhs[i] : 0
            let rv = i < rhs.count ? rhs[i] : 0
            if lv != rv {
                return lv > rv
            }
        }
        return false
    }
    return a != b
}

// MARK: - Formatting Helpers

private func displayPath(_ path: String) -> String {
    if path == "/home/debian" { return "~" }
    if path.hasPrefix("/home/debian/") {
        return "~/" + path.dropFirst("/home/debian/".count)
    }
    return path
}

private func normalizedGuestLookupPath(_ path: String) -> String {
    var s = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if s == "~" {
        s = "/home/debian"
    } else if s.hasPrefix("~/") {
        s = "/home/debian/" + s.dropFirst(2)
    }
    while s.count > 1 && s.hasSuffix("/") {
        s.removeLast()
    }
    return s
}

/// Resolve the accurate SF Symbol icon for a guest path.
/// Always trusts real filesystem probing (`kinds` from SSH or OfflineFs) first so files are
/// never misclassified as folders and directories are never misclassified as files.
func iconForPath(_ path: String, kinds: [String: String] = [:]) -> String {
    let lookupKey = normalizedGuestLookupPath(path)
    if let kind = kinds[lookupKey] ?? kinds[path] {
        switch kind {
        case "sqlite":
            return "cylinder.split.1x2"
        case "dir":
            return "folder"
        case "file":
            return "doc"
        default:
            break
        }
    }
    let lower = path.lowercased()
    if lower.hasSuffix(".db")
        || lower.hasSuffix(".sqlite")
        || lower.hasSuffix(".sqlite3")
        || lower.hasSuffix(".anki2")
    {
        return "cylinder.split.1x2"
    }
    if lower.contains("*") || lower.contains("?") {
        return "asterisk"
    }
    if path.hasSuffix("/") {
        return "folder"
    }
    let last = URL(fileURLWithPath: path).lastPathComponent
    if last.contains(".") && !last.hasPrefix(".") {
        return "doc"
    }
    return "folder"
}

private func formatBytes(_ bytes: UInt64) -> String {
    let raw = vmm_format_bytes(Double(bytes))
    return RustBridge.unpackOptionalShort(raw) ?? "\(bytes) B"
}

/// "Today, 18:02", "Yesterday, 18:00", "Dec 9, 18:01", or "Dec 9, 2025" for older years.
private func formatDate(_ epochSec: UInt64) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(epochSec))
    let cal = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(date) {
        return "Today, \(time)"
    }
    if cal.isDateInYesterday(date) {
        return "Yesterday, \(time)"
    }
    if cal.isDate(date, equalTo: Date(), toGranularity: .year) {
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
    }
    return date.formatted(.dateTime.month(.abbreviated).day().year())
}
