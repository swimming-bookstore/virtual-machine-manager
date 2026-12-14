import SwiftUI
import AppKit

// MARK: - Data Transfer Models

struct AptPackageDTO: Codable, Equatable, Identifiable {
    let name: String
    let newVersion: String
    let arch: String
    let currentVersion: String

    var id: String { "\(name)/\(arch)" }
}

private struct AptEventDTO: Decodable {
    let type: String
    let phase: String?
    let detail: String?
    let line: String?
    let packages: [AptPackageDTO]?
    let ok: Bool?
    let cancelled: Bool?
    let exitCode: Int32?
    let durationMs: UInt64?
    let error: String?
}

// MARK: - Streaming Rust APT Runner Store

final class AptRunnerStore: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var phaseDetail: String?
    @Published private(set) var logLines: [String] = []
    @Published private(set) var updatedPackages: [AptPackageDTO]?
    @Published private(set) var lastUpdatedAt: Date?
    @Published private(set) var lastDurationText: String?
    @Published var showingUpdateLog = false
    @Published var waitingForVM = false
    @Published var sawStarting = false
    @Published var status: String?
    @Published var error: String?

    private static let maxLogLines = 4000

    private var diskPath: String
    private var handle: OpaquePointer?
    private var callbackID: UInt64 = 0

    init(disk: String = "") {
        self.diskPath = disk
    }

    deinit {
        stopAndRelease()
    }

    func retarget(_ newDisk: String) {
        guard newDisk != diskPath else { return }
        stopAndRelease()
        diskPath = newDisk
        logLines = []
        updatedPackages = nil
        lastUpdatedAt = nil
        lastDurationText = nil
        showingUpdateLog = false
        waitingForVM = false
        sawStarting = false
        status = nil
        error = nil
        phaseDetail = nil
        running = false
    }

    func runUpdateAndUpgrade(disk: String? = nil, ip: String? = nil) {
        let targetDisk = disk ?? diskPath
        guard !targetDisk.isEmpty else { return }
        if targetDisk != diskPath {
            diskPath = targetDisk
        }
        guard !running else { return }

        stopAndRelease()
        running = true
        phaseDetail = "Connecting to VM…"
        logLines = []
        updatedPackages = nil
        status = nil
        error = nil

        let cb = RustBridge.registerCallback { [weak self] in
            self?.drainEvents()
        }
        let ipStr = ip ?? ""
        let ptr = RustBridge.withBytes(targetDisk) { dPtr, dLen in
            RustBridge.withBytes(ipStr) { iPtr, iLen in
                vmm_apt_start(dPtr, dLen, iPtr, iLen, RustBridge.cNotifyThunk, cb)
            }
        }
        guard let ptr else {
            RustBridge.unregisterCallback(cb)
            running = false
            phaseDetail = nil
            error = "Could not start system update."
            return
        }
        handle = ptr
        callbackID = cb
        drainEvents()
    }

    func cancel() {
        guard running, let handle else { return }
        phaseDetail = "Stopping…"
        vmm_apt_cancel(handle)
    }

    func stopForGuestHalt() {
        if running {
            cancel()
        }
    }

    func stopAndRelease() {
        let oldHandle = handle
        let oldCB = callbackID
        handle = nil
        callbackID = 0
        RustBridge.unregisterCallback(oldCB)
        if let oldHandle {
            vmm_apt_free(oldHandle)
        }
        running = false
    }

    private func drainEvents() {
        guard let handle else { return }
        let (_, raw) = RustBridge.unpackOptional(vmm_apt_poll(handle))
        guard let raw, !raw.isEmpty else { return }
        let decoder = JSONDecoder()
        var pendingLogs: [String] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let event = try? decoder.decode(AptEventDTO.self, from: data) else {
                continue
            }
            if event.type == "log", let text = event.line {
                pendingLogs.append(text)
            } else {
                if !pendingLogs.isEmpty {
                    appendLogs(pendingLogs)
                    pendingLogs.removeAll(keepingCapacity: true)
                }
                handleEvent(event)
            }
        }
        if !pendingLogs.isEmpty {
            appendLogs(pendingLogs)
        }
    }

    private func appendLogs(_ lines: [String]) {
        logLines.append(contentsOf: lines)
        if logLines.count > Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines)
        }
    }

    private func handleEvent(_ event: AptEventDTO) {
        switch event.type {
        case "phase":
            if let detail = event.detail, !detail.isEmpty {
                phaseDetail = detail
            }
        case "updated":
            updatedPackages = event.packages ?? []
            lastUpdatedAt = Date()
        case "done":
            let ok = event.ok ?? false
            let cancelled = event.cancelled ?? false
            phaseDetail = nil
            stopAndRelease()

            if cancelled {
                status = nil
                error = "Update was stopped."
            } else if ok {
                let count = updatedPackages?.count ?? 0
                let dur = formatDuration(event.durationMs ?? 0)
                lastDurationText = dur
                if lastUpdatedAt == nil {
                    lastUpdatedAt = Date()
                }
                if count == 0 {
                    status = "System is already up to date (\(dur))."
                } else {
                    status = "Updated \(count) \(count == 1 ? "package" : "packages") in \(dur)."
                }
            } else {
                error = event.error ?? "System update failed."
            }
        default:
            break
        }
    }

    private func formatDuration(_ ms: UInt64) -> String {
        if ms < 1000 {
            return "\(ms) ms"
        }
        let secs = Double(ms) / 1000.0
        if secs < 60 {
            return String(format: "%.1fs", secs)
        }
        let mins = Int(secs) / 60
        let rem = Int(secs) % 60
        return "\(mins)m \(rem)s"
    }
}

typealias AptSlot = ObjectSlot<AptRunnerStore>

// MARK: - Right-Panel Updates View

struct MachineUpdatesView: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool
    var ip: String? = nil
    var sshReady: Bool = false
    @ObservedObject var slot: AptSlot
    var onStartMachine: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedLog = false
    @State private var hoveringLogHeader = false


    private var store: AptRunnerStore { slot.session }
    private var guestOnline: Bool { running && !paused && !transitioning }
    private var activeIP: String? {
        GuestSSH.activeIP(running: running, paused: paused, primary: ip, fallback: nil)
    }

    private func triggerUpdate() {
        guard !disk.isEmpty, !store.running, !store.waitingForVM else { return }
        if guestOnline && sshReady {
            store.waitingForVM = false
            store.sawStarting = false
            store.runUpdateAndUpgrade(disk: disk, ip: activeIP)
        } else {
            store.error = nil
            store.status = nil
            store.waitingForVM = true
            store.sawStarting = false
            if !guestOnline {
                onStartMachine?()
            }
        }
    }


    private func startUpdateIfReady() {
        guard store.waitingForVM, guestOnline, sshReady else { return }
        store.waitingForVM = false
        store.sawStarting = false
        store.runUpdateAndUpgrade(disk: disk, ip: activeIP)
    }

    private var isStopping: Bool {
        store.running && store.phaseDetail == "Stopping…"
    }

    private var statusTitle: String {
        if isStopping {
            return "Stopping…"
        }
        if store.running || store.waitingForVM {
            return "Updating…"
        }
        if store.lastUpdatedAt != nil {
            let count = store.updatedPackages?.count ?? 0
            if count == 0 { return "Up to Date" }
            return count == 1 ? "1 Package Updated" : "\(count) Packages Updated"
        }
        return "Updates"
    }

    private var statusSubtitle: String? {
        if isStopping {
            return nil
        }
        if store.running {
            return store.phaseDetail ?? "Checking for updates"
        }
        if store.waitingForVM {
            if guestOnline { return "Connecting" }
            return paused ? "Resuming virtual machine" : "Starting virtual machine"
        }
        if let date = store.lastUpdatedAt {
            let count = store.updatedPackages?.count ?? 0
            let when = Self.relativeTime(date)
            if count == 0 {
                let lower = when.hasPrefix("Today") || when.hasPrefix("Yesterday")
                    ? when.prefix(1).lowercased() + when.dropFirst()
                    : when
                return "Checked \(lower)"
            }
            if let dur = store.lastDurationText, !dur.isEmpty {
                return "\(when), \(dur)"
            }
            return when
        }
        return "Check for Debian updates"
    }

    private var statusTone: VMMHeroStatusTone {
        if isBusy { return .neutral }
        if store.lastUpdatedAt != nil { return .success }
        return .neutral
    }

    /// "Today at 18:02", "Yesterday at 18:00", or "Dec 9 at 18:01" (no middle-dot separators).
    static func relativeTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today at \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday at \(time)" }
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        return "\(day) at \(time)"
    }

    private var isBusy: Bool { store.running || store.waitingForVM }
    private var logVisible: Bool { isBusy || store.showingUpdateLog }
    private var hasLog: Bool { isBusy || !store.logLines.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VMMHeroStatusCard(
                    tone: statusTone,
                    title: statusTitle,
                    subtitle: statusSubtitle,
                    indeterminate: isBusy
                ) {
                    if isBusy {
                        Button("Stop") {
                            if store.waitingForVM {
                                store.waitingForVM = false
                                store.sawStarting = false
                            } else {
                                store.cancel()
                            }
                        }
                        .vmmGlassButtonStyle()
                        .disabled(isStopping)
                    } else {
                        Button("Update") {
                            triggerUpdate()
                        }
                        .vmmGlassProminentButtonStyle()
                        .disabled(disk.isEmpty)
                    }
                }

                if !isBusy, let packages = store.updatedPackages, !packages.isEmpty {
                    VMMSection("Updated") {
                        updatedPackagesList(packages)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if hasLog {
                    logSection
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isBusy)
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: store.updatedPackages?.count ?? 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: logVisible)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            "Update Failed",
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
        .onAppear {
            startUpdateIfReady()
        }
        .onChange(of: disk) { _, newDisk in
            copiedLog = false
            store.retarget(newDisk)
        }
        .onChange(of: guestOnline) { _, _ in
            startUpdateIfReady()
        }
        .onChange(of: sshReady) { _, _ in
            startUpdateIfReady()
        }
        .onChange(of: activeIP) { _, _ in
            startUpdateIfReady()
        }
        .onChange(of: transitioning) { wasTransitioning, isTransitioning in
            guard store.waitingForVM else { return }
            if !wasTransitioning && isTransitioning {
                store.sawStarting = true
            } else if wasTransitioning && !isTransitioning && store.sawStarting && !running {
                store.waitingForVM = false
                store.sawStarting = false
            }
        }
    }

    // MARK: - Updated Packages

    private func updatedPackagesList(_ packages: [AptPackageDTO]) -> some View {
        Group {
            if packages.count <= 6 {
                updatedPackagesRows(packages)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        updatedPackagesRows(packages)
                    }
                }
                .frame(height: 6 * 36)
            }
        }
    }

    private func updatedPackagesRows(_ packages: [AptPackageDTO]) -> some View {
        ForEach(Array(packages.enumerated()), id: \.element.id) { index, pkg in
            if index > 0 {
                VMMRowDivider()
            }
            VMMRow(title: pkg.name, value: upstreamVersion(pkg.newVersion), help: versionSummary(pkg))
                .textSelection(.enabled)
        }
    }

    // MARK: - Log

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            VMMSectionHeader {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        store.showingUpdateLog.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        VMMSectionTitle("Activity Log")
                        if !store.logLines.isEmpty {
                            Text("(\(store.logLines.count))")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(logVisible ? 90 : 0))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(hoveringLogHeader && !isBusy ? Color(nsColor: .quaternarySystemFill) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hoveringLogHeader = $0 }
                .disabled(isBusy)
                .help(logVisible ? "Hide Activity Log" : "Show Activity Log")
                .accessibilityLabel(logVisible ? "Hide Activity Log" : "Show Activity Log")
            } trailing: {
                if logVisible && !store.logLines.isEmpty {
                    copyLogButton
                }
            }
            if logVisible {
                logContainer
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var copyLogButton: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(store.logLines.joined(separator: "\n"), forType: .string)
            copiedLog = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copiedLog = false
            }
        } label: {
            Image(systemName: copiedLog ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(copiedLog ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24)
                .vmmGlassCircle(interactive: true)
        }
        .buttonStyle(.plain)
        .help(copiedLog ? "Copied" : "Copy Log")
        .accessibilityLabel("Copy Log")
    }

    private var logContainer: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if store.logLines.isEmpty {
                        Text(statusTitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(store.logLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(logLineColor(line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .id(index)
                        }
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("update-log-bottom")
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, minHeight: 140, maxHeight: 240)
            .background(
                colorScheme == .dark ? Color.black.opacity(0.28) : Color.black.opacity(0.045),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07),
                        lineWidth: 0.5
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onChange(of: store.logLines.count) { _, _ in
                proxy.scrollTo("update-log-bottom", anchor: .bottom)
            }
        }
    }


    private func logLineColor(_ line: String) -> Color {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("E:") || trimmed.hasPrefix("Err:") {
            return .red
        }
        if trimmed.hasPrefix("W:") {
            return .orange
        }
        if trimmed.hasPrefix("$ ") {
            return .primary
        }
        return .secondary
    }

    private func versionSummary(_ pkg: AptPackageDTO) -> String {
        if pkg.currentVersion.isEmpty {
            return pkg.newVersion
        }
        return "\(pkg.currentVersion) → \(pkg.newVersion)"
    }

    /// Extract the clean upstream version from a Debian package version string
    /// (e.g. `1:2.47.2+dfsg-0+deb13u2` → `2.47.2`, `0.16.2+samba4.22.11-1` → `0.16.2`).
    private func upstreamVersion(_ raw: String) -> String {
        var v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = v.firstIndex(of: ":") {
            let prefix = v[..<colon]
            if !prefix.isEmpty && prefix.allSatisfy(\.isNumber) {
                v = String(v[v.index(after: colon)...])
            }
        }
        if let dash = v.lastIndex(of: "-") {
            let candidate = String(v[..<dash])
            if !candidate.isEmpty {
                v = candidate
            }
        }
        if let really = v.range(of: "+really", options: .caseInsensitive) {
            let candidate = String(v[really.upperBound...])
            if !candidate.isEmpty {
                v = candidate
            }
        }
        if let plus = v.firstIndex(of: "+") {
            let candidate = String(v[..<plus])
            if !candidate.isEmpty {
                v = candidate
            }
        }
        let tildeSuffixes = ["~dfsg", "~ds", "~repack", "~deb", "~bpo", "~git", "~svn"]
        for suffix in tildeSuffixes {
            if let range = v.range(of: suffix, options: .caseInsensitive) {
                let candidate = String(v[..<range.lowerBound])
                if !candidate.isEmpty {
                    v = candidate
                }
            }
        }
        return v.isEmpty ? raw : v
    }
}
