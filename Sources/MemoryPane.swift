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

