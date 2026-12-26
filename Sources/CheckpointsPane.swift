import SwiftUI
import Combine
import AppKit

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
        RustBridge.formatRelativeDate(epochSec)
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
