import SwiftUI
import Combine
import AppKit

// MARK: - Shared Folders Pane (Single Headerless Card + Embedded Row 1 2-Line Composer, No Presets)

struct MachineSharesView: View {
    let disk: String
    private let externalAddingFolder: Binding<Bool>?

    @State private var internalAdding: Bool = false
    @State private var shares: [SharedFolderItem] = []
    @State private var newHostPath: String = ""
    @State private var newGuestPath: String = ""
    @State private var newReadOnly: Bool = true
    @FocusState private var hostFieldFocused: Bool
    @FocusState private var guestFieldFocused: Bool

    @State private var editingOriginalGuestPath: String? = nil
    @State private var editGuestPathDraft: String = ""
    @FocusState private var inlineGuestFocused: Bool
    @State private var errorMessage: String? = nil

    private var addingFolder: Bool {
        get { (externalAddingFolder ?? $internalAdding).wrappedValue }
        nonmutating set { (externalAddingFolder ?? $internalAdding).wrappedValue = newValue }
    }

    init(disk: String, addingFolder: Binding<Bool>? = nil) {
        self.disk = disk
        self.externalAddingFolder = addingFolder
    }

    var body: some View {
        ScrollView {
            VMMGroup {
                if addingFolder {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            TextField("Folder", text: $newHostPath)
                                .font(.system(size: 12, design: .monospaced))
                                .vmmGlassInput(cornerRadius: 9, height: 26, focused: hostFieldFocused)
                                .focused($hostFieldFocused)
                            Button("Choose…") {
                                chooseHostFolder()
                            }
                            .controlSize(.small)
                            .vmmGlassButtonStyle()
                        }
                        HStack(spacing: 6) {
                            TextField("Path", text: $newGuestPath)
                                .font(.system(size: 12, design: .monospaced))
                                .vmmGlassInput(cornerRadius: 9, height: 26, focused: guestFieldFocused)
                                .focused($guestFieldFocused)
                                .onSubmit { addFolder() }

                            Button(newReadOnly ? "Read Only" : "Read & Write") {
                                newReadOnly.toggle()
                            }
                            .controlSize(.small)
                            .vmmGlassButtonStyle()

                            Button("Add") {
                                addFolder()
                            }
                            .controlSize(.small)
                            .vmmGlassProminentButtonStyle()
                            .disabled(
                                newHostPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || newGuestPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.05))

                    if !shares.isEmpty {
                        VMMRowDivider()
                    }
                }

                if shares.isEmpty && !addingFolder {
                    VMMRow(title: "None")
                } else {
                    ForEach(Array(shares.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { VMMRowDivider() }
                        shareRow(item)
                    }
                }
            }
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reloadShares() }
        .onChange(of: disk) { _, _ in
            addingFolder = false
            editingOriginalGuestPath = nil
            resetComposer()
            reloadShares()
        }
        .onChange(of: addingFolder) { _, isAdding in
            if isAdding {
                editingOriginalGuestPath = nil
                DispatchQueue.main.async { hostFieldFocused = true }
            } else {
                resetComposer()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmSharesChanged)) { note in
            if note.object == nil || (note.object as? String) == disk {
                reloadShares()
            }
        }
        .alert(
            "Couldn’t Update Shared Folders",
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
    private func shareRow(_ item: SharedFolderItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if editingOriginalGuestPath == item.guestPath {
                    TextField("Path", text: $editGuestPathDraft)
                        .font(.system(size: 11.5, design: .monospaced))
                        .vmmGlassInput(cornerRadius: 7, height: 22, focused: inlineGuestFocused)
                        .focused($inlineGuestFocused)
                        .onSubmit { commitInlineGuestPath(original: item.guestPath) }
                        .onKeyPress(.escape) {
                            editingOriginalGuestPath = nil
                            return .handled
                        }
                        .onChange(of: inlineGuestFocused) { _, focused in
                            if !focused && editingOriginalGuestPath == item.guestPath {
                                commitInlineGuestPath(original: item.guestPath)
                            }
                        }
                } else {
                    Text(item.guestPath)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingOriginalGuestPath = item.guestPath
                            editGuestPathDraft = item.guestPath
                            DispatchQueue.main.async { inlineGuestFocused = true }
                        }
                }

                HStack(spacing: 0) {
                    Text("\(abbreviateHome(item.hostPath)), ")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        setFolderReadOnly(guestPath: item.guestPath, readOnly: !item.readOnly)
                    } label: {
                        Text(item.readOnly ? "Read Only" : "Read & Write")
                            .font(.system(size: 11))
                            .underline()
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .opacity(item.enabled ? 1.0 : 0.45)

            Spacer(minLength: 8)

            Toggle(
                "",
                isOn: Binding(
                    get: { item.enabled },
                    set: { on in setFolderEnabled(guestPath: item.guestPath, enabled: on) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VMMRowIconButton(systemImage: "minus", help: "Remove", destructive: true) {
                removeFolder(guestPath: item.guestPath)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.hostPath)])
            }
            Button(item.readOnly ? "Allow Read & Write" : "Make Read Only") {
                setFolderReadOnly(guestPath: item.guestPath, readOnly: !item.readOnly)
            }
            Divider()
            Button("Remove", role: .destructive) {
                removeFolder(guestPath: item.guestPath)
            }
        }
    }

    private func commitInlineGuestPath(original: String) {
        let trimmed = editGuestPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingOriginalGuestPath = nil
        guard !trimmed.isEmpty, trimmed != original else { return }
        var updated = shares
        guard let idx = updated.firstIndex(where: { $0.guestPath == original }) else { return }
        updated[idx].guestPath = trimmed
        _ = commit(updated)
    }

    private func abbreviateHome(_ raw: String) -> String {
        let home = NSHomeDirectory()
        guard !home.isEmpty else { return raw }
        if raw == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : "\(home)/"
        if raw.hasPrefix(prefix) {
            return "~/\(raw.dropFirst(prefix.count))"
        }
        return raw
    }

    private func defaultGuestPath(for url: URL) -> String {
        let base = url.lastPathComponent
        let slug = String(base.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".") {
                return ch
            }
            return "-"
        }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "/mnt/\(slug.isEmpty ? "share" : slug)"
    }

    private func resetComposer() {
        newHostPath = ""
        newGuestPath = ""
        newReadOnly = true
    }

    private func reloadShares() {
        guard !disk.isEmpty else {
            shares = []
            return
        }
        shares = Worker.shares(disk: URL(fileURLWithPath: disk))
    }

    private func chooseHostFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Shared Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        newHostPath = url.path
        if newGuestPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            newGuestPath = defaultGuestPath(for: url)
        }
    }

    private func commit(_ updated: [SharedFolderItem]) -> Bool {
        guard !disk.isEmpty else { return false }
        let url = URL(fileURLWithPath: disk)
        let (saved, err) = Worker.saveShares(disk: url, items: updated)
        if let err {
            errorMessage = err
            return false
        }
        shares = saved
        NotificationCenter.default.post(name: .vmmSharesChanged, object: disk)
        return true
    }

    private func addFolder() {
        let host = newHostPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let guest = newGuestPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !guest.isEmpty else { return }
        var updated = shares
        if let idx = updated.firstIndex(where: { $0.guestPath == guest }) {
            updated[idx].hostPath = host
            updated[idx].readOnly = newReadOnly
            updated[idx].enabled = true
        } else {
            updated.append(
                SharedFolderItem(
                    hostPath: host,
                    guestPath: guest,
                    readOnly: newReadOnly,
                    enabled: true
                )
            )
        }
        if commit(updated) {
            addingFolder = false
            resetComposer()
        }
    }

    private func setFolderEnabled(guestPath: String, enabled: Bool) {
        var updated = shares
        guard let idx = updated.firstIndex(where: { $0.guestPath == guestPath }) else { return }
        updated[idx].enabled = enabled
        _ = commit(updated)
    }

    private func setFolderReadOnly(guestPath: String, readOnly: Bool) {
        var updated = shares
        guard let idx = updated.firstIndex(where: { $0.guestPath == guestPath }) else { return }
        updated[idx].readOnly = readOnly
        _ = commit(updated)
    }

    private func removeFolder(guestPath: String) {
        let updated = shares.filter { $0.guestPath != guestPath }
        _ = commit(updated)
    }
}

