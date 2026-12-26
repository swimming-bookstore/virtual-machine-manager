import SwiftUI
import Combine
import AppKit

// MARK: - Compact Progressive New Virtual Machine Modal Sheet (`docs/ui-spec.md` §3.15)

struct CreateMachineSheet: View {
    @ObservedObject var library: LibraryModel

    @State private var hardwareExpanded = false
    @State private var typedGB: String = "\(LibraryModel.defaultMinDiskGB)"
    @State private var sliderGB: Double = Double(LibraryModel.defaultMinDiskGB)
    @State private var typedAtFocus: String = "\(LibraryModel.defaultMinDiskGB)"
    @State private var draggingDisk = false
    @FocusState private var nameFocused: Bool
    @FocusState private var sizeField: Bool

    private var hardwareBounds: (minCPU: Int, maxCPU: Int, minMemoryGB: Int, maxMemoryGB: Int) {
        GuestHardware.bounds
    }

    private var diskLower: Int { LibraryModel.defaultMinDiskGB }
    private var diskUpper: Int { LibraryModel.defaultMaxDiskGB }

    private var trimmedName: String {
        library.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var inlineError: String? {
        library.validateCandidateName(library.draftName) ?? library.error
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Virtual Machine")
                .font(.system(size: 14.5, weight: .semibold))

            if library.cloning {
                VMMGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Creating “\(trimmedName.isEmpty ? "My Debian" : trimmedName)”…")
                            .font(.system(size: 13, weight: .semibold))
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    .padding(14)
                }
            } else {
                // 1. Name + inline .red validation error
                VMMGroup {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 12) {
                            Text("Name")
                                .font(.system(size: 12.5, weight: .medium))
                            Spacer(minLength: 10)
                            TextField("Name", text: $library.draftName)
                                .labelsHidden()
                                .vmmGlassInput(cornerRadius: 9, height: 28, focused: nameFocused)
                                .frame(maxWidth: 245)
                                .focused($nameFocused)
                                .onChange(of: library.draftName) { _, _ in
                                    if library.error != nil { library.error = nil }
                                }
                                .onSubmit { submit() }
                        }
                        if let inlineError {
                            Text(inlineError)
                                .font(.system(size: 11))
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                }

                // 2. Collapsible Hardware summary row + symmetric CPU / Memory / Storage sliders
                VMMGroup {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            hardwareExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text("Hardware")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text("\(MachineSettings.cores(library.draftCPU)), \(library.draftMemoryGB) GB, \(library.draftDiskGB) GB")
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Image(systemName: hardwareExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if hardwareExpanded {
                        VMMRowDivider()
                        sliderRow(
                            title: "CPU",
                            systemImage: "cpu",
                            valueText: MachineSettings.cores(library.draftCPU),
                            minText: MachineSettings.cores(hardwareBounds.minCPU),
                            maxText: MachineSettings.cores(hardwareBounds.maxCPU),
                            value: $library.draftCPU,
                            range: hardwareBounds.minCPU...hardwareBounds.maxCPU
                        )
                        VMMRowDivider()
                        sliderRow(
                            title: "Memory",
                            systemImage: "memorychip",
                            valueText: "\(library.draftMemoryGB) GB",
                            minText: "\(hardwareBounds.minMemoryGB) GB",
                            maxText: "\(hardwareBounds.maxMemoryGB) GB",
                            value: $library.draftMemoryGB,
                            range: hardwareBounds.minMemoryGB...hardwareBounds.maxMemoryGB
                        )
                        VMMRowDivider()
                        storageRow
                    }
                }

                // 3. Creation options: Start automatically + Delete protection
                VMMGroup {
                    HStack(spacing: 12) {
                        Text("Start automatically")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Toggle("Start automatically", isOn: $library.draftAutoStart)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)

                    VMMRowDivider()

                    HStack(spacing: 12) {
                        Text("Delete protection")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Toggle("Delete protection", isOn: $library.draftDeleteProtected)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                }

                // 4. Cancel / Create
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        library.cancelName()
                    }
                    .vmmGlassButtonStyle()
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)

                    Button("Create") {
                        submit()
                    }
                    .vmmGlassProminentButtonStyle()
                    .controlSize(.large)
                    .disabled(trimmedName.isEmpty || inlineError != nil || library.cloning)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 2)
            }
        }
        .padding(18)
        .frame(width: 388)
        .onAppear {
            syncDiskControls(from: library.draftDiskGB)
            DispatchQueue.main.async { nameFocused = true }
        }
        .onChange(of: library.draftDiskGB) { _, next in
            if !draggingDisk {
                syncDiskControls(from: next)
            }
        }
    }

    private func sliderRow(
        title: String,
        systemImage: String,
        valueText: String,
        minText: String,
        maxText: String,
        value: Binding<Int>,
        range: ClosedRange<Int>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            VMMGlassSlider(
                value: Binding(
                    get: { min(max(Double(value.wrappedValue), Double(range.lowerBound)), Double(range.upperBound)) },
                    set: { value.wrappedValue = min(max(Int($0.rounded()), range.lowerBound), range.upperBound) }
                ),
                trackRange: Double(range.lowerBound)...Double(range.upperBound),
                valueLabel: { raw in
                    let n = min(max(Int(raw.rounded()), range.lowerBound), range.upperBound)
                    return title == "CPU" ? MachineSettings.cores(n) : "\(n) GB"
                }
            )
            .frame(maxWidth: .infinity)
            HStack {
                Text(minText)
                Spacer()
                Text(maxText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var storageRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text("Storage")
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                HStack(spacing: 6) {
                    TextField("GB", text: $typedGB)
                        .labelsHidden()
                        .vmmGlassInput(cornerRadius: 8, height: 24, focused: sizeField)
                        .frame(width: 58)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($sizeField)
                        .onSubmit { commitTypedDisk() }
                    Text("GB")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            VMMGlassSlider(
                value: $sliderGB,
                trackRange: 0...Double(diskUpper),
                allowedRange: Double(diskLower)...Double(diskUpper),
                valueLabel: { "\(wholeDisk($0)) GB" },
                onEditingChanged: { editing in
                    draggingDisk = editing
                    if !editing {
                        let gb = wholeDisk(sliderGB)
                        library.draftDiskGB = gb
                        if !sizeField { typedGB = "\(gb)" }
                    }
                }
            )
            StorageScaleLayout(minimum: diskLower, maximum: diskUpper) {
                if diskLower < diskUpper {
                    Text("\(diskLower) GB")
                }
                Text("\(diskUpper) GB")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .onChange(of: sizeField) { _, focused in
            if focused {
                typedAtFocus = typedGB
            } else if typedGB == typedAtFocus || typedGB == "\(library.draftDiskGB)" {
                typedGB = "\(library.draftDiskGB)"
            } else {
                commitTypedDisk()
            }
        }
        .onChange(of: sliderGB) { _, value in
            let gb = wholeDisk(value)
            library.draftDiskGB = gb
            if !sizeField { typedGB = "\(gb)" }
        }
    }

    private func wholeDisk(_ value: Double) -> Int {
        min(max(Int(value.rounded()), diskLower), diskUpper)
    }

    private func syncDiskControls(from gb: Int) {
        let clamped = min(max(gb, diskLower), diskUpper)
        sliderGB = Double(clamped)
        if !sizeField { typedGB = "\(clamped)" }
    }

    private func commitTypedDisk() {
        let digits = typedGB.trimmingCharacters(in: .whitespaces)
        guard let parsed = Int(digits) else {
            typedGB = "\(library.draftDiskGB)"
            typedAtFocus = typedGB
            NSSound.beep()
            return
        }
        let gb = min(max(parsed, diskLower), diskUpper)
        if gb != parsed {
            NSSound.beep()
        }
        library.draftDiskGB = gb
        typedGB = "\(gb)"
        typedAtFocus = typedGB
        sliderGB = Double(gb)
    }

    private func submit() {
        if sizeField {
            commitTypedDisk()
        }
        guard !trimmedName.isEmpty, inlineError == nil else { return }
        library.createNamed()
    }
}

// MARK: - Rename Virtual Machine Sheet (`~340pt`)

struct NameMachine: View {
    @ObservedObject var library: LibraryModel
    @FocusState private var nameFocused: Bool

    private var renamingName: String {
        library.machines.first { $0.disk == (library.renamingDisk ?? library.selected) }?.name ?? library.draftName
    }

    private var inlineError: String? {
        library.validateCandidateName(library.draftName, excludingDisk: library.renamingDisk) ?? library.error
    }

    private var trimmedName: String {
        library.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Rename Virtual Machine")
                .font(.headline)
            Text("Choose a new name for “\(renamingName)”.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            TextField("Name", text: $library.draftName)
                .vmmGlassInput(cornerRadius: 12, height: 34, focused: nameFocused)
                .focused($nameFocused)
                .onChange(of: library.draftName) { _, _ in
                    if library.error != nil { library.error = nil }
                }
                .onSubmit {
                    if !trimmedName.isEmpty && inlineError == nil {
                        library.createNamed()
                    }
                }
                .padding(.top, 14)
                .onAppear {
                    DispatchQueue.main.async { nameFocused = true }
                }
            if let inlineError {
                Text(inlineError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    library.cancelName()
                }
                .vmmGlassButtonStyle()
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
                Button("Rename") { library.createNamed() }
                    .vmmGlassProminentButtonStyle()
                    .controlSize(.large)
                    .disabled(trimmedName.isEmpty || inlineError != nil || library.cloning)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 20)
        }
        .padding(22)
        .frame(width: 340)
    }
}

