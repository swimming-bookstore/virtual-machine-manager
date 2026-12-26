import SwiftUI
import Combine
import AppKit

// MARK: - Port Forwards Pane (`Forwards` with Direct-Click Port Chips + `Detected` Listening Guest Ports)

struct MachinePortsView: View {
    private enum EditingPortSide: Equatable {
        case mac
        case vm
    }

    let disk: String
    var running: Bool = false
    var paused: Bool = false
    var ip: String? = nil
    var sshReady: Bool = false

    @State private var rules: [PortForwardItem] = []
    @State private var detectedGuestPorts: [Int] = []
    @State private var probingPorts = false
    private let detectTimer = Timer.publish(every: 4.0, on: .main, in: .common).autoconnect()

    @State private var addingForward: Bool = false
    @State private var newHostPort: String = ""
    @State private var newGuestPort: String = ""
    @FocusState private var hostPortFocused: Bool
    @FocusState private var guestPortFocused: Bool

    @State private var editingRuleHostPort: Int? = nil
    @State private var editingSide: EditingPortSide? = nil
    @State private var inlinePortDraft: String = ""
    @FocusState private var inlinePortFocused: Bool

    @State private var errorMessage: String? = nil

    private var unforwardedDetectedPorts: [Int] {
        let forwardedGuestPorts = Set(rules.map(\.guestPort))
        return detectedGuestPorts.filter { !forwardedGuestPorts.contains($0) && $0 != 22 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                forwardsSection

                if !unforwardedDetectedPorts.isEmpty {
                    VMMSection("Detected") {
                        ForEach(Array(unforwardedDetectedPorts.enumerated()), id: \.element) { idx, port in
                            if idx > 0 { VMMRowDivider() }
                            HStack(spacing: 8) {
                                Text(":\(port)")
                                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                Spacer(minLength: 8)
                                Button("Forward") {
                                    quickForwardDetected(port: port)
                                }
                                .controlSize(.small)
                                .vmmGlassButtonStyle()
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 38)
                        }
                    }
                }
            }
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            reloadPorts()
            refreshDetectedPorts()
        }
        .onChange(of: disk) { _, _ in
            cancelInlineEdit()
            addingForward = false
            resetComposer()
            detectedGuestPorts = []
            reloadPorts()
            refreshDetectedPorts()
        }
        .onChange(of: running) { _, _ in refreshDetectedPorts() }
        .onChange(of: sshReady) { _, _ in refreshDetectedPorts() }
        .onReceive(detectTimer) { _ in
            refreshDetectedPorts()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmPortsChanged)) { note in
            if note.object == nil || (note.object as? String) == disk {
                reloadPorts()
            }
        }
        .alert(
            "Couldn’t Update Port Forwards",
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
    private var forwardsSection: some View {
        VMMSection(
            "Forwards",
            trailing: {
                VMMHeaderAddButton(help: "Add Port Forward", active: addingForward) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        addingForward.toggle()
                        if addingForward {
                            cancelInlineEdit()
                        } else {
                            resetComposer()
                        }
                    }
                    if addingForward {
                        DispatchQueue.main.async { hostPortFocused = true }
                    }
                }
            }
        ) {
            if addingForward {
                HStack(spacing: 6) {
                    TextField("Mac Port", text: $newHostPort)
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .vmmGlassInput(cornerRadius: 9, height: 26, focused: hostPortFocused)
                        .focused($hostPortFocused)
                        .onSubmit { addForward() }
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TextField("VM Port", text: $newGuestPort)
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .vmmGlassInput(cornerRadius: 9, height: 26, focused: guestPortFocused)
                        .focused($guestPortFocused)
                        .onSubmit { addForward() }
                    Button("Add") {
                        addForward()
                    }
                    .controlSize(.small)
                    .vmmGlassProminentButtonStyle()
                    .disabled(!canAddForward)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.05))

                if !rules.isEmpty {
                    VMMRowDivider()
                }
            }

            if rules.isEmpty && !addingForward {
                VMMRow(title: "None")
            } else {
                ForEach(Array(rules.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 { VMMRowDivider() }
                    portRow(item)
                }
            }
        }
    }

    private var canAddForward: Bool {
        guard let hp = Int(newHostPort.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(hp) else {
            return false
        }
        let gpRaw = newGuestPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if gpRaw.isEmpty { return true }
        guard let gp = Int(gpRaw), (1...65535).contains(gp) else { return false }
        return true
    }

    @ViewBuilder
    private func portRow(_ item: PortForwardItem) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Text("127.0.0.1:")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))

                if editingRuleHostPort == item.hostPort && editingSide == .mac {
                    inlinePortField(originalHostPort: item.hostPort, side: .mac)
                } else {
                    portChip(text: "\(item.hostPort)", secondary: false) {
                        beginInlineEdit(item: item, side: .mac)
                    }
                }

                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)

                if editingRuleHostPort == item.hostPort && editingSide == .vm {
                    inlinePortField(originalHostPort: item.hostPort, side: .vm)
                } else {
                    portChip(text: "\(item.guestPort)", secondary: true) {
                        beginInlineEdit(item: item, side: .vm)
                    }
                }
            }
            .monospacedDigit()
            .opacity(item.enabled ? 1.0 : 0.45)

            Spacer(minLength: 4)

            VMMRowIconButton(systemImage: "arrow.up.right", help: "Open in Browser") {
                openInBrowser(hostPort: item.hostPort)
            }

            Toggle(
                "",
                isOn: Binding(
                    get: { item.enabled },
                    set: { on in setRuleEnabled(hostPort: item.hostPort, enabled: on) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VMMRowIconButton(systemImage: "minus", help: "Remove", destructive: true) {
                removeRule(hostPort: item.hostPort)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .contextMenu {
            Button("Open in Browser") {
                openInBrowser(hostPort: item.hostPort)
            }
            Button("Copy Local URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("http://127.0.0.1:\(item.hostPort)", forType: .string)
            }
            Divider()
            Button("Remove", role: .destructive) {
                removeRule(hostPort: item.hostPort)
            }
        }
    }

    @ViewBuilder
    private func portChip(text: String, secondary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(secondary ? .secondary : .primary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))
                )
        }
        .buttonStyle(.plain)
        .help(secondary ? "Edit VM Port" : "Edit Mac Port")
    }

    @ViewBuilder
    private func inlinePortField(originalHostPort: Int, side: EditingPortSide) -> some View {
        TextField("", text: $inlinePortDraft)
            .font(.system(size: 11.5, design: .monospaced))
            .monospacedDigit()
            .vmmGlassInput(cornerRadius: 6, height: 22, focused: inlinePortFocused)
            .frame(width: 56)
            .focused($inlinePortFocused)
            .onSubmit { commitInlinePortEdit(originalHostPort: originalHostPort, side: side) }
            .onKeyPress(.escape) {
                cancelInlineEdit()
                return .handled
            }
            .onChange(of: inlinePortFocused) { _, focused in
                if !focused && editingRuleHostPort == originalHostPort && editingSide == side {
                    commitInlinePortEdit(originalHostPort: originalHostPort, side: side)
                }
            }
    }

    private func beginInlineEdit(item: PortForwardItem, side: EditingPortSide) {
        addingForward = false
        resetComposer()
        editingRuleHostPort = item.hostPort
        editingSide = side
        inlinePortDraft = side == .mac ? "\(item.hostPort)" : "\(item.guestPort)"
        DispatchQueue.main.async { inlinePortFocused = true }
    }

    private func cancelInlineEdit() {
        editingRuleHostPort = nil
        editingSide = nil
        inlinePortDraft = ""
    }

    private func commitInlinePortEdit(originalHostPort: Int, side: EditingPortSide) {
        let raw = inlinePortDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelInlineEdit()
        guard let parsed = Int(raw), (1...65535).contains(parsed) else {
            NSSound.beep()
            return
        }
        var updated = rules
        guard let idx = updated.firstIndex(where: { $0.hostPort == originalHostPort }) else { return }
        if side == .mac {
            if parsed == originalHostPort { return }
            if updated.contains(where: { $0.hostPort == parsed }) {
                NSSound.beep()
                return
            }
            updated[idx].hostPort = parsed
        } else {
            if parsed == updated[idx].guestPort { return }
            updated[idx].guestPort = parsed
        }
        _ = commit(updated)
    }

    private func quickForwardDetected(port: Int) {
        var hostCandidate = port
        let usedHostPorts = Set(rules.map(\.hostPort))
        while usedHostPorts.contains(hostCandidate) && hostCandidate < 65535 {
            hostCandidate += 1
        }
        var updated = rules
        updated.append(PortForwardItem(hostPort: hostCandidate, guestPort: port, label: "", enabled: true))
        _ = commit(updated)
    }

    /// Reads listening guest TCP ports from `/proc/net/tcp` and `/proc/net/tcp6` over the VM's isolated SSH key.
    private func refreshDetectedPorts() {
        guard running, !paused, sshReady,
              !probingPorts,
              !disk.isEmpty,
              let guestIP = ip?.trimmingCharacters(in: .whitespacesAndNewlines),
              !guestIP.isEmpty else {
            if !running || paused {
                detectedGuestPorts = []
            }
            return
        }
        let targetDisk = disk
        guard let tunnelArgv = Worker.sshTunnelArgv(
            disk: URL(fileURLWithPath: targetDisk),
            ip: guestIP,
            hostPort: 65535,
            guestPort: 65535
        ) else { return }

        // Strip `-N` and `-L <spec>` from tunnel argv and run `cat /proc/net/tcp /proc/net/tcp6`.
        var sshArgs: [String] = []
        var skipNext = false
        for tok in tunnelArgv {
            if skipNext {
                skipNext = false
                continue
            }
            if tok == "-N" { continue }
            if tok == "-L" {
                skipNext = true
                continue
            }
            sshArgs.append(tok)
        }
        sshArgs.append("cat /proc/net/tcp /proc/net/tcp6 2>/dev/null")

        probingPorts = true
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = sshArgs
            let outPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            var parsedPorts: [Int] = []
            if (try? proc.run()) != nil {
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) {
                    parsedPorts = Self.parseProcNetListeningPorts(text)
                }
            }
            DispatchQueue.main.async {
                self.probingPorts = false
                guard self.disk == targetDisk, self.running, !self.paused else { return }
                if self.detectedGuestPorts != parsedPorts {
                    self.detectedGuestPorts = parsedPorts
                }
            }
        }
    }

    static func parseProcNetListeningPorts(_ content: String) -> [Int] {
        var found: Set<Int> = []
        for line in content.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            // Format: sl local_address rem_address st ...
            guard cols.count >= 4, cols[3].uppercased() == "0A" else { continue }
            let localParts = cols[1].split(separator: ":")
            guard localParts.count == 2,
                  let port = Int(localParts[1], radix: 16),
                  port > 0, port <= 65535, port != 22 else { continue }
            found.insert(port)
        }
        return found.sorted()
    }

    private func openInBrowser(hostPort: Int) {
        guard let url = URL(string: "http://127.0.0.1:\(hostPort)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func resetComposer() {
        newHostPort = ""
        newGuestPort = ""
    }

    private func reloadPorts() {
        guard !disk.isEmpty else {
            rules = []
            cancelInlineEdit()
            return
        }
        rules = Worker.ports(disk: URL(fileURLWithPath: disk))
        if let editing = editingRuleHostPort, !rules.contains(where: { $0.hostPort == editing }) {
            cancelInlineEdit()
        }
    }

    private func commit(_ updated: [PortForwardItem]) -> Bool {
        guard !disk.isEmpty else { return false }
        let url = URL(fileURLWithPath: disk)
        let (saved, err) = Worker.savePorts(disk: url, items: updated)
        if let err {
            errorMessage = err
            return false
        }
        rules = saved
        NotificationCenter.default.post(name: .vmmPortsChanged, object: disk)
        return true
    }

    private func addForward() {
        let hpText = newHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let gpText = newGuestPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hp = Int(hpText), (1...65535).contains(hp) else {
            NSSound.beep()
            return
        }
        let gp: Int
        if gpText.isEmpty {
            gp = hp
        } else if let parsed = Int(gpText), (1...65535).contains(parsed) {
            gp = parsed
        } else {
            NSSound.beep()
            return
        }
        var updated = rules
        if let idx = updated.firstIndex(where: { $0.hostPort == hp }) {
            updated[idx].guestPort = gp
            updated[idx].enabled = true
        } else {
            updated.append(
                PortForwardItem(
                    hostPort: hp,
                    guestPort: gp,
                    label: "",
                    enabled: true
                )
            )
        }
        if commit(updated) {
            addingForward = false
            resetComposer()
        }
    }

    private func setRuleEnabled(hostPort: Int, enabled: Bool) {
        var updated = rules
        guard let idx = updated.firstIndex(where: { $0.hostPort == hostPort }) else { return }
        updated[idx].enabled = enabled
        _ = commit(updated)
    }

    private func removeRule(hostPort: Int) {
        if editingRuleHostPort == hostPort {
            cancelInlineEdit()
        }
        let updated = rules.filter { $0.hostPort != hostPort }
        _ = commit(updated)
    }
}

