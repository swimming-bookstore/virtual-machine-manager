import SwiftUI
import Combine
import AppKit

// MARK: - Memory Pane (`MEMORY.md | SOUL.md | skills/ | daily/` + Full-Height Drill-In)

private struct VMMMarkdownEditorBox: View {
    @Binding var draft: String
    let saved: String
    var readOnly: Bool = false
    let onSave: () -> Void

    private var isDirty: Bool { !readOnly && draft != saved }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: readOnly ? .constant(draft) : $draft)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 280, maxHeight: 380)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                )

            if isDirty {
                HStack(spacing: 6) {
                    Button("Revert") {
                        draft = saved
                    }
                    .controlSize(.small)
                    .vmmGlassButtonStyle()

                    Button("Save") {
                        onSave()
                    }
                    .controlSize(.small)
                    .vmmGlassProminentButtonStyle()
                }
            }
        }
        .padding(10)
    }
}

struct MachineMemoryView: View {
    let disk: String
    private let externalSelectedTab: Binding<MemoryFileTab>?
    private let externalAddingSkill: Binding<Bool>?
    private let externalEnvDirPath: Binding<String>?

    @State private var internalTab: MemoryFileTab = .memory
    @State private var internalAddingSkill: Bool = false
    @State private var internalDirPath: String = ""

    @State private var hoveredTab: MemoryFileTab? = nil
    @Namespace private var tabNamespace

    @State private var draftText: String = ""
    @State private var savedText: String = ""

    @State private var skillFiles: [String] = []
    @State private var drilledSkill: String? = nil
    @State private var newSkillName: String = ""
    @FocusState private var skillNameFocused: Bool

    @State private var dailyFiles: [String] = []
    @State private var drilledDaily: String? = nil

    @State private var pendingDeleteSkill: String? = nil
    @State private var errorMessage: String? = nil
    @State private var lastFingerprint: String = ""
    private let memoryWatch = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    private var selectedTab: MemoryFileTab {
        get { (externalSelectedTab ?? $internalTab).wrappedValue }
        nonmutating set { (externalSelectedTab ?? $internalTab).wrappedValue = newValue }
    }

    private var addingSkill: Bool {
        get { (externalAddingSkill ?? $internalAddingSkill).wrappedValue }
        nonmutating set { (externalAddingSkill ?? $internalAddingSkill).wrappedValue = newValue }
    }

    private var envDirPath: String {
        get { (externalEnvDirPath ?? $internalDirPath).wrappedValue }
        nonmutating set { (externalEnvDirPath ?? $internalDirPath).wrappedValue = newValue }
    }

    init(
        disk: String,
        selectedTab: Binding<MemoryFileTab>? = nil,
        addingSkill: Binding<Bool>? = nil,
        envDirPath: Binding<String>? = nil
    ) {
        self.disk = disk
        self.externalSelectedTab = selectedTab
        self.externalAddingSkill = addingSkill
        self.externalEnvDirPath = envDirPath
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                fileTabPicker

                VMMGroup {
                    if addingSkill && selectedTab == .skills {
                        HStack(spacing: 8) {
                            TextField("Name", text: $newSkillName)
                                .font(.system(size: 12, design: .monospaced))
                                .vmmGlassInput(cornerRadius: 9, height: 26, focused: skillNameFocused)
                                .focused($skillNameFocused)
                                .onSubmit { createSkill() }
                            Button("Add") {
                                createSkill()
                            }
                            .controlSize(.small)
                            .vmmGlassProminentButtonStyle()
                            .disabled(newSkillName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.accentColor.opacity(0.05))
                        VMMRowDivider()
                    }

                    switch selectedTab {
                    case .memory:
                        VMMMarkdownEditorBox(
                            draft: $draftText,
                            saved: savedText
                        ) {
                            saveCurrentFile()
                        }
                    case .soul:
                        VMMMarkdownEditorBox(
                            draft: $draftText,
                            saved: savedText
                        ) {
                            saveCurrentFile()
                        }
                    case .skills:
                        if let file = drilledSkill {
                            HStack(spacing: 8) {
                                Button {
                                    drilledSkill = nil
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text("skills/\(file)")
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .lineLimit(1)
                                    }
                                }
                                .controlSize(.small)
                                .vmmGlassButtonStyle()

                                Spacer(minLength: 8)

                                VMMRowIconButton(systemImage: "trash", help: "Delete", destructive: true) {
                                    pendingDeleteSkill = file
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)

                            VMMRowDivider()

                            VMMMarkdownEditorBox(
                                draft: $draftText,
                                saved: savedText
                            ) {
                                saveCurrentFile()
                            }
                        } else if skillFiles.isEmpty && !addingSkill {
                            VMMRow(title: "None")
                        } else {
                            ForEach(Array(skillFiles.enumerated()), id: \.element) { idx, file in
                                if idx > 0 { VMMRowDivider() }
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16)
                                    Text("skills/\(file)")
                                        .font(.system(size: 12, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    VMMRowIconButton(systemImage: "trash", help: "Delete", destructive: true) {
                                        pendingDeleteSkill = file
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 38)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    drilledSkill = file
                                }
                            }
                        }
                    case .daily:
                        if let file = drilledDaily {
                            HStack(spacing: 8) {
                                Button {
                                    drilledDaily = nil
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text("daily/\(file)")
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .lineLimit(1)
                                    }
                                }
                                .controlSize(.small)
                                .vmmGlassButtonStyle()

                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)

                            VMMRowDivider()

                            VMMMarkdownEditorBox(
                                draft: $draftText,
                                saved: savedText,
                                readOnly: true
                            ) {}
                        } else if dailyFiles.isEmpty {
                            VMMRow(title: "None")
                        } else {
                            ForEach(Array(dailyFiles.enumerated()), id: \.element) { idx, file in
                                if idx > 0 { VMMRowDivider() }
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16)
                                    Text("daily/\(file)")
                                        .font(.system(size: 12, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 38)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    drilledDaily = file
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reloadAll() }
        .onChange(of: disk) { _, _ in
            drilledSkill = nil
            drilledDaily = nil
            addingSkill = false
            reloadAll()
        }
        .onChange(of: addingSkill) { _, adding in
            if adding {
                newSkillName = ""
                DispatchQueue.main.async { skillNameFocused = true }
            }
        }
        .onChange(of: selectedTab) { _, _ in
            addingSkill = false
            drilledSkill = nil
            drilledDaily = nil
            loadActiveContent()
        }
        .onChange(of: drilledSkill) { _, _ in
            if selectedTab == .skills { loadActiveContent() }
        }
        .onChange(of: drilledDaily) { _, _ in
            if selectedTab == .daily { loadActiveContent() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmMemoryChanged)) { note in
            if let target = note.object as? String, !target.isEmpty, target != disk { return }
            reloadExternalChanges()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reloadExternalChanges()
        }
        .onReceive(memoryWatch) { _ in
            guard !disk.isEmpty else { return }
            let fp = memoryFingerprint()
            if fp != lastFingerprint {
                lastFingerprint = fp
                reloadExternalChanges()
            }
        }
        .alert(
            pendingDeleteSkill.map { "Delete “\($0)”?" } ?? "Delete Skill?",
            isPresented: Binding(
                get: { pendingDeleteSkill != nil },
                set: { if !$0 { pendingDeleteSkill = nil } }
            ),
            presenting: pendingDeleteSkill
        ) { file in
            Button("Cancel", role: .cancel) { pendingDeleteSkill = nil }
            Button("Delete", role: .destructive) {
                pendingDeleteSkill = nil
                deleteSkillFile(file)
            }
        } message: { _ in
            Text("The skill file will be deleted from this virtual machine’s memory.")
        }
        .alert(
            "Memory Error",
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

    private var fileTabPicker: some View {
        VMMGlassContainer(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(MemoryFileTab.allCases) { tab in
                    let active = selectedTab == tab
                    let hovered = hoveredTab == tab
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            selectedTab = tab
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 11, weight: active ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(active ? .primary : .secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 23)
                            .contentShape(Capsule())
                            .vmmGlassTabSurface(
                                active: active,
                                hovered: hovered,
                                id: "vm-memory-file-tab",
                                namespace: tabNamespace
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredTab = inside ? tab : (hoveredTab == tab ? nil : hoveredTab)
                    }
                }
            }
            .padding(2.5)
            .background { VMMGlassTabRailBackground() }
        }
    }

    private func reloadAll() {
        guard !disk.isEmpty else { return }
        loadFileIndex()
        loadActiveContent(preserveLocalEdits: false)
        lastFingerprint = memoryFingerprint()
    }

    private func reloadExternalChanges() {
        let targetDisk = disk
        guard !targetDisk.isEmpty else { return }
        let targetRel = activeRelPath()
        let tabSnapshot = selectedTab
        DispatchQueue.global(qos: .utility).async {
            let info = try? VMMPluginsBridge.invoke(
                id: "vmm-memory",
                disk: targetDisk,
                args: ["files", "--vm", targetDisk]
            )
            let fetchedContent: String? = targetRel.flatMap { rel in
                guard let res = try? VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: targetDisk,
                    args: ["get", "--vm", targetDisk, "--path", rel]
                ), let content = res["content"] as? String else {
                    return ""
                }
                return content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            DispatchQueue.main.async {
                guard self.disk == targetDisk else { return }
                if let info {
                    if let dir = info["dir"] as? String {
                        self.envDirPath = dir
                    }
                    let skills = (info["skills"] as? [String]) ?? []
                    self.skillFiles = skills
                    if let cur = self.drilledSkill, !skills.contains(cur) {
                        self.drilledSkill = nil
                    }
                    let daily = (info["daily"] as? [String]) ?? []
                    self.dailyFiles = daily
                    if let cur = self.drilledDaily, !daily.contains(cur) {
                        self.drilledDaily = nil
                    }
                }
                if self.selectedTab == tabSnapshot, self.activeRelPath() == targetRel, let latest = fetchedContent {
                    let wasDirty = self.selectedTab != .daily && self.draftText != self.savedText
                    self.savedText = latest
                    if !wasDirty {
                        self.draftText = latest
                    }
                }
                self.lastFingerprint = self.memoryFingerprint()
            }
        }
    }

    private func memoryFingerprint() -> String {
        guard !disk.isEmpty else { return "" }
        let fm = FileManager.default
        let memDir = URL(fileURLWithPath: disk)
            .deletingLastPathComponent()
            .appendingPathComponent("memory", isDirectory: true)
        var paths = [
            memDir.path,
            memDir.appendingPathComponent("MEMORY.md").path,
            memDir.appendingPathComponent("SOUL.md").path,
            memDir.appendingPathComponent("skills", isDirectory: true).path,
            memDir.appendingPathComponent("daily", isDirectory: true).path,
        ]
        if let skill = drilledSkill {
            paths.append(memDir.appendingPathComponent("skills/\(skill)").path)
        }
        if let daily = drilledDaily {
            paths.append(memDir.appendingPathComponent("daily/\(daily)").path)
        }
        return paths.map { path in
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { return "-" }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size):\(mtime)"
        }.joined(separator: "|")
    }

    private func loadFileIndex() {
        guard let info = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: disk,
            args: ["files", "--vm", disk]
        ) else {
            skillFiles = []
            dailyFiles = []
            return
        }
        if let dir = info["dir"] as? String {
            envDirPath = dir
        }
        skillFiles = (info["skills"] as? [String]) ?? []
        if let cur = drilledSkill, !skillFiles.contains(cur) {
            drilledSkill = nil
        }
        dailyFiles = (info["daily"] as? [String]) ?? []
        if let cur = drilledDaily, !dailyFiles.contains(cur) {
            drilledDaily = nil
        }
    }

    private func activeRelPath() -> String? {
        switch selectedTab {
        case .memory: return "MEMORY.md"
        case .soul: return "SOUL.md"
        case .skills: return drilledSkill.map { "skills/\($0)" }
        case .daily: return drilledDaily.map { "daily/\($0)" }
        }
    }

    private func loadActiveContent(preserveLocalEdits: Bool = false) {
        guard !disk.isEmpty, let rel = activeRelPath() else {
            draftText = ""
            savedText = ""
            return
        }
        let wasDirty = preserveLocalEdits && selectedTab != .daily && draftText != savedText
        let latest: String
        if let res = try? VMMPluginsBridge.invoke(
            id: "vmm-memory",
            disk: disk,
            args: ["get", "--vm", disk, "--path", rel]
        ), let content = res["content"] as? String {
            latest = content.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            latest = ""
        }
        savedText = latest
        if !wasDirty {
            draftText = latest
        }
    }

    private func saveCurrentFile() {
        do {
            switch selectedTab {
            case .memory:
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "memory", "--mode", "replace"],
                    stdin: draftText
                )
            case .soul:
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "soul", "--mode", "replace"],
                    stdin: draftText
                )
            case .skills:
                guard let file = drilledSkill else { return }
                let slug = file.replacingOccurrences(of: ".md", with: "")
                guard !slug.isEmpty else { return }
                _ = try VMMPluginsBridge.invoke(
                    id: "vmm-memory",
                    disk: disk,
                    args: ["write", "--vm", disk, "--target", "skill", "--name", slug, "--mode", "replace"],
                    stdin: draftText
                )
            case .daily:
                return
            }
            savedText = draftText
            loadFileIndex()
            lastFingerprint = memoryFingerprint()
            NotificationCenter.default.post(name: .vmmMemoryChanged, object: disk)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createSkill() {
        let clean = newSkillName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ".md", with: "")
        guard !clean.isEmpty else { return }
        do {
            let res = try VMMPluginsBridge.invoke(
                id: "vmm-memory",
                disk: disk,
                args: ["write", "--vm", disk, "--target", "skill", "--name", clean, "--mode", "replace"],
                stdin: "# \(clean)\n"
            )
            newSkillName = ""
            addingSkill = false
            loadFileIndex()
            if let rel = res["path"] as? String {
                drilledSkill = URL(fileURLWithPath: rel).lastPathComponent
            } else {
                drilledSkill = "\(clean).md"
            }
            loadActiveContent()
            lastFingerprint = memoryFingerprint()
            NotificationCenter.default.post(name: .vmmMemoryChanged, object: disk)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSkillFile(_ file: String) {
        do {
            _ = try VMMPluginsBridge.invoke(
                id: "vmm-memory",
                disk: disk,
                args: ["forget", "--vm", disk, "--path", "skills/\(file)"]
            )
            if drilledSkill == file {
                drilledSkill = nil
            }
            loadFileIndex()
            loadActiveContent()
            lastFingerprint = memoryFingerprint()
            NotificationCenter.default.post(name: .vmmMemoryChanged, object: disk)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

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

// MARK: - Checkpoints Pane (Single Headerless Card + Embedded Row 1 `[Name (optional)] [Create]`)

struct MachineCheckpointsView: View {
    let disk: String
    var running: Bool = false
    var paused: Bool = false
    var transitioning: Bool = false
    private let externalAddingCheckpoint: Binding<Bool>?

    @State private var internalAdding: Bool = false
    @State private var checkpoints: [CheckpointItem] = []
    @State private var newName: String = ""
    @FocusState private var nameFocused: Bool
    @State private var pendingRestore: CheckpointItem? = nil
    @State private var pendingDelete: CheckpointItem? = nil
    @State private var busyAction: String? = nil
    @State private var errorMessage: String? = nil

    private var addingCheckpoint: Bool {
        get { (externalAddingCheckpoint ?? $internalAdding).wrappedValue }
        nonmutating set { (externalAddingCheckpoint ?? $internalAdding).wrappedValue = newValue }
    }

    init(
        disk: String,
        running: Bool = false,
        paused: Bool = false,
        transitioning: Bool = false,
        addingCheckpoint: Binding<Bool>? = nil
    ) {
        self.disk = disk
        self.running = running
        self.paused = paused
        self.transitioning = transitioning
        self.externalAddingCheckpoint = addingCheckpoint
    }

    private var canMutateState: Bool {
        !disk.isEmpty && !transitioning && busyAction == nil
    }

    var body: some View {
        ScrollView {
            VMMGroup {
                if let action = busyAction {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(action == "restore" ? "Restoring…" : "Creating…")
                            .font(.system(size: 12.5, weight: .semibold))
                        VMMGlassProgressBar(value: nil)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    if !checkpoints.isEmpty {
                        VMMRowDivider()
                    }
                } else if addingCheckpoint {
                    HStack(spacing: 8) {
                        TextField("Name (optional)", text: $newName)
                            .font(.system(size: 12))
                            .vmmGlassInput(cornerRadius: 9, height: 26, focused: nameFocused)
                            .focused($nameFocused)
                            .onSubmit { submitCheckpoint() }
                        Button("Create") {
                            submitCheckpoint()
                        }
                        .controlSize(.small)
                        .vmmGlassProminentButtonStyle()
                        .disabled(!canMutateState)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.accentColor.opacity(0.05))

                    if !checkpoints.isEmpty {
                        VMMRowDivider()
                    }
                }

                if checkpoints.isEmpty && !addingCheckpoint && busyAction == nil {
                    VMMRow(title: "None")
                } else {
                    ForEach(Array(checkpoints.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { VMMRowDivider() }
                        checkpointRow(item)
                    }
                }
            }
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reloadCheckpoints() }
        .onChange(of: disk) { _, _ in
            addingCheckpoint = false
            newName = ""
            reloadCheckpoints()
        }
        .onChange(of: addingCheckpoint) { _, isAdding in
            if isAdding {
                newName = ""
                DispatchQueue.main.async { nameFocused = true }
            }
        }
        .onChange(of: canMutateState) { _, allowed in
            if !allowed && addingCheckpoint {
                addingCheckpoint = false
                newName = ""
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmCheckpointsChanged)) { note in
            if note.object == nil || (note.object as? String) == disk {
                reloadCheckpoints()
            }
        }
        .alert(
            "Restore Checkpoint?",
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            presenting: pendingRestore
        ) { item in
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                pendingRestore = nil
                restoreCheckpoint(item)
            }
        } message: { item in
            Text("Roll back this VM to “\(item.name)”? Changes made since this checkpoint will be replaced.")
        }
        .alert(
            "Delete Checkpoint?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { item in
            Button("Cancel", role: .cancel) { pendingDelete = nil }
            Button("Delete", role: .destructive) {
                pendingDelete = nil
                deleteCheckpoint(item)
            }
        } message: { item in
            Text("Delete the checkpoint “\(item.name)”?")
        }
        .alert(
            "Checkpoint Error",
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
    private func checkpointRow(_ item: CheckpointItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(formatCheckpointDate(item.createdAt))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VMMRowIconButton(systemImage: "arrow.counterclockwise", help: "Restore…", disabled: !canMutateState) {
                pendingRestore = item
            }

            VMMRowIconButton(systemImage: "trash", help: "Delete…", destructive: true, disabled: busyAction != nil) {
                pendingDelete = item
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .contextMenu {
            Button("Restore…") {
                pendingRestore = item
            }
            .disabled(!canMutateState)
            Divider()
            Button("Delete…", role: .destructive) {
                pendingDelete = item
            }
        }
    }

    private func formatCheckpointDate(_ epochSec: UInt64) -> String {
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

    private func reloadCheckpoints() {
        guard !disk.isEmpty else {
            checkpoints = []
            return
        }
        let (list, _) = Worker.checkpoints(disk: URL(fileURLWithPath: disk), op: "list")
        checkpoints = list
    }

    private func submitCheckpoint() {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        createCheckpoint(label: trimmed.isEmpty ? nil : trimmed)
    }

    private func createCheckpoint(label: String?) {
        guard canMutateState else { return }
        let targetDisk = disk
        busyAction = "create"
        addingCheckpoint = false
        newName = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let (list, err) = Worker.checkpoints(
                disk: URL(fileURLWithPath: targetDisk),
                op: "create",
                name: label,
                viaControl: true
            )
            DispatchQueue.main.async {
                guard self.disk == targetDisk else { return }
                self.busyAction = nil
                if let err {
                    self.errorMessage = err
                    return
                }
                self.checkpoints = list
                NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: targetDisk)
            }
        }
    }

    private func restoreCheckpoint(_ item: CheckpointItem) {
        guard canMutateState else { return }
        let targetDisk = disk
        let targetID = item.id
        busyAction = "restore"
        DispatchQueue.global(qos: .userInitiated).async {
            let (list, err) = Worker.checkpoints(
                disk: URL(fileURLWithPath: targetDisk),
                op: "restore",
                id: targetID,
                viaControl: true
            )
            DispatchQueue.main.async {
                guard self.disk == targetDisk else { return }
                self.busyAction = nil
                if let err {
                    self.errorMessage = err
                    return
                }
                self.checkpoints = list
                NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: targetDisk)
            }
        }
    }

    private func deleteCheckpoint(_ item: CheckpointItem) {
        let (list, err) = Worker.checkpoints(
            disk: URL(fileURLWithPath: disk),
            op: "delete",
            id: item.id
        )
        if let err {
            errorMessage = err
            return
        }
        checkpoints = list
        NotificationCenter.default.post(name: .vmmCheckpointsChanged, object: disk)
    }
}
