import SwiftUI
import Combine
import AppKit
import CoreGraphics
import CoreImage
import IOSurface
import Virtualization

/// Constant-identity observable wrapper so SwiftUI views never swap `@ObservedObject` references in place.
/// Forwards session updates over a bounded `AsyncStream` channel with zero lock re-entrancy.
final class ObjectSlot<Session: ObservableObject>: ObservableObject where Session.ObjectWillChangePublisher == ObservableObjectPublisher {
    private(set) var session: Session
    private let channel: AsyncStream<Void>.Continuation
    private var reader: Task<Void, Never>?
    private var sub: AnyCancellable?

    init(_ initial: Session) {
        self.session = initial
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.channel = continuation
        self.reader = Task { @MainActor [weak self] in
            for await _ in stream {
                self?.objectWillChange.send()
            }
        }
        watch(initial)
    }

    deinit {
        sub?.cancel()
        channel.finish()
        reader?.cancel()
    }

    func select(_ next: Session) {
        guard (session as AnyObject) !== (next as AnyObject) else { return }
        sub?.cancel()
        sub = nil
        let previous = session
        session = next
        watch(next)
        channel.yield(())
        _ = previous
    }

    private func watch(_ target: Session) {
        let channel = self.channel
        sub = target.objectWillChange.sink { _ in
            channel.yield(())
        }
    }
}

typealias GuestSlot = ObjectSlot<GuestSession>
typealias ShellSlot = ObjectSlot<ShellSession>

extension ObjectSlot where Session == GuestSession {
    convenience init() { self.init(GuestSession()) }
}

extension ObjectSlot where Session == ShellSession {
    convenience init() { self.init(ShellSession()) }
}

/// Cloned virtual machine view (library detail pane).
struct Install: View {
    let disk: String
    var machineName: String? = nil
    var ownedByOtherWindow = false
    var isActiveWindow = true
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var slot: GuestSlot
    @ObservedObject private var tabsSlot: SideTabsSlot
    @State private var confirmingStop = false

    init(
        disk: String,
        machineName: String? = nil,
        ownedByOtherWindow: Bool = false,
        isActiveWindow: Bool = true,
        slot: GuestSlot? = nil,
        tabsSlot: SideTabsSlot? = nil,
        session: GuestSession? = nil,
        onOpen: (() -> Void)? = nil
    ) {
        self.disk = disk
        self.machineName = machineName
        self.ownedByOtherWindow = ownedByOtherWindow
        self.isActiveWindow = isActiveWindow
        self.onOpen = onOpen
        if let slot {
            self.slot = slot
        } else {
            self.slot = GuestSlot(session ?? GuestSession(disk: disk))
        }
        if let tabsSlot {
            self.tabsSlot = tabsSlot
        } else {
            self.tabsSlot = SideTabsSlot(MachineSideTabs(disk: disk))
        }
    }

    private var guest: GuestSession { slot.session }

    private var captureActive: Bool { !guest.stopped && !guest.paused && !guest.pausing && !guest.starting && !guest.stopping }

    private var isGuestRunning: Bool { !guest.stopped && !guest.paused && !guest.pausing && !guest.starting && !guest.stopping }

    var body: some View {
        guestStage
        .onAppear {
            guest.holdCloneAsync(disk)
        }
        .onChange(of: disk) { _, next in
            confirmingStop = false
            guest.holdCloneAsync(next)
        }
        .onChange(of: isGuestRunning) { _, running in
            if !running {
                tabsSlot.session.stopAllForGuestHalt(paused: guest.paused || guest.pausing)
            }
        }
        .onChange(of: stopDisabled) { _, disabled in
            if disabled {
                confirmingStop = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmRequestStop)) { note in
            guard (note.object as? String) == disk, !stopDisabled, isActiveWindow else { return }
            confirmingStop = true
        }
        .alert(
            "Stop “\(machineName ?? "this virtual machine")”?",
            isPresented: $confirmingStop
        ) {
            Button("Cancel", role: .cancel) { confirmingStop = false }
            Button("Stop", role: .destructive) {
                confirmingStop = false
                guest.halt()
            }
        } message: {
            Text("The virtual machine will be powered off immediately. Unsaved work in the guest may be lost.")
        }
    }

    private var guestStage: some View {
        ZStack {
            screenBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black, ignoresSafeAreaEdges: [])
            if showsGuest {
                idleOverlay
            }
            if let error = guest.error {
                Text(error).font(.callout).foregroundStyle(.red).padding()
            }
        }
    }

    /// Paused or stopped canvas: one centred transparent Liquid Glass Play button (no caption).
    @ViewBuilder
    private var idleOverlay: some View {
        let isPaused = guest.paused && !guest.starting && !guest.stopping
        let isStopped = guest.stopped && !guest.paused && !guest.pausing && !guest.starting && !guest.stopping
        if isPaused || isStopped {
            Button {
                guest.bootDisk(disk, pointer: true)
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 56, height: 56)
            }
            .vmmGlassButtonStyle(shape: .circle)
            .environment(\.colorScheme, .dark)
            .help(isPaused ? "Resume" : "Start")
            .accessibilityLabel(isPaused ? "Resume" : "Start")
        }
    }

    private var showsGuest: Bool { !ownedByOtherWindow }

    @ViewBuilder private var screenBody: some View {
        if showsGuest {
            guestScreen.allowsHitTesting(!guest.stopped)
        } else {
            dedicatedNote
        }
    }

    private var dedicatedNote: some View {
        ZStack {
            Color.black
            if let preview = guest.previewImage ?? guest.pausePreview {
                Image(nsImage: preview)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .opacity(0.45)
            }
            if let onOpen {
                VStack(spacing: 10) {
                    Text("Open in another window")
                        .font(.callout)
                        .foregroundStyle(Color.white.opacity(0.7))
                    Button("Show Window", action: onOpen)
                        .vmmGlassButtonStyle()
                        .environment(\.colorScheme, .dark)
                }
            }
        }
    }

    private var guestScreen: some View {
        GuestView(
            slot: slot,
            capture: captureActive,
            keyboard: captureActive,
            preview: guest.pausePreview
        )
        .background(.black, ignoresSafeAreaEdges: [])
    }

    private var stopDisabled: Bool {
        guest.stopping || (guest.stopped && !guest.paused && !guest.pausing)
    }
}

/// Hardware and storage settings displayed in the right-side panel.
struct MachineSettings: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool = false
    var onDelete: (() -> Void)? = nil

    @State private var cpu = GuestHardware.defaultCPU
    @State private var memory = GuestHardware.defaultMemoryGB
    @State private var error: String?
    @State private var savedCPU = GuestHardware.defaultCPU
    @State private var savedMemory = GuestHardware.defaultMemoryGB
    @State private var diskGB = 8
    @State private var savedDiskGB = 8
    @State private var typedGB = "8"
    @State private var sliderGB = 8.0
    @State private var dragStartGB = 8.0
    @State private var minDiskGB = 8
    @State private var maxDiskGB = 510
    @State private var resizing = false
    @State private var draggingDisk = false
    @State private var typedAtFocus = "8"
    @FocusState private var sizeField: Bool
    @State private var ignoreSlider = false
    @State private var readEpoch = 0
    @State private var settleReads = 0
    @State private var refreshingEnds = false
    @State private var deleteProtected = false
    @State private var savingDeleteProtection = false
    @State private var memoryBalloon = true
    @State private var savingMemoryBalloon = false
    @State private var diskWatch = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var maxCPU: Int { max(1, VZVirtualMachineConfiguration.maximumAllowedCPUCount) }
    private var maxMemory: Int { max(1, Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024 * 1024))) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VMMGroup {
                    row(
                        title: "CPU",
                        systemImage: "cpu",
                        valueText: Self.cores(cpu),
                        minText: Self.cores(1),
                        maxText: Self.cores(maxCPU),
                        value: cpu,
                        range: 1...maxCPU,
                        set: { cpu = $0 },
                        commit: store
                    )
                    VMMRowDivider()
                    row(
                        title: "Memory",
                        systemImage: "memorychip",
                        valueText: "\(memory) GB",
                        minText: "1 GB",
                        maxText: "\(maxMemory) GB",
                        value: memory,
                        range: 1...maxMemory,
                        set: { memory = $0 },
                        commit: store
                    )
                    VMMRowDivider()
                    diskRow
                }
                .animation(.easeInOut(duration: 0.18), value: locked)

                VMMGroup {
                    HStack(spacing: 10) {
                        Text("Memory Balloon")
                        Spacer()
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { memoryBalloon },
                                set: { setMemoryBalloon($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(disk.isEmpty || savingMemoryBalloon)
                        .help("Reclaim unused guest memory when Mac memory is low")
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 42)

                    VMMRowDivider()

                    HStack(spacing: 10) {
                        Text("Delete Protection")
                        Spacer()
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { deleteProtected },
                                set: { setDeleteProtected($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(disk.isEmpty)
                        .help("Prevent this virtual machine from being deleted")
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 42)
                }

                Button(role: .destructive) {
                    onDelete?()
                } label: {
                    Text("Delete Virtual Machine…")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                }
                .vmmGlassButtonStyle(shape: .capsule)
                .controlSize(.large)
                .disabled(disk.isEmpty || savingDeleteProtection)
                .help("Delete this virtual machine")
            }
            .padding(14)
        }
        .vmmSoftScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            "Couldn’t Update Settings",
            isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            ),
            presenting: error
        ) { _ in
            Button("OK", role: .cancel) { error = nil }
        } message: { message in
            Text(message)
        }
        .onAppear { load() }
        .onChange(of: disk) { _, _ in
            sizeField = false
            load()
        }
        .onChange(of: running) { _, isRunning in
            if isRunning {
                sizeField = false
                settleReads = 0
                refreshEnds()
            } else {
                settleReads = 2
                load(keepError: true)
            }
        }
        .onReceive(diskWatch) { _ in
            if running {
                refreshEnds()
            } else if settleReads > 0, !resizing, !draggingDisk, !sizeField {
                settleReads -= 1
                load(keepError: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmDeleteProtectionChanged)) { note in
            if note.object == nil || (note.object as? String) == disk, !disk.isEmpty {
                deleteProtected = Worker.isDeleteProtected(disk: URL(fileURLWithPath: disk))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmMemoryBalloonChanged)) { note in
            if note.object == nil || (note.object as? String) == disk, !disk.isEmpty {
                memoryBalloon = Worker.isMemoryBalloonEnabled(disk: URL(fileURLWithPath: disk))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmmCheckpointsChanged)) { note in
            if note.object == nil || (note.object as? String) == disk, !disk.isEmpty {
                load(keepError: true)
            }
        }
    }

    private var locked: Bool { running || paused || transitioning }
    private var diskLower: Int { max(8, minDiskGB) }
    private var diskUpper: Int { max(diskLower, maxDiskGB) }

    static func cores(_ count: Int) -> String {
        count == 1 ? "1 core" : "\(count) cores"
    }

    private var diskRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 18, alignment: .center)
                Text("Storage")
                Spacer()
                HStack(spacing: 6) {
                    TextField("GB", text: $typedGB)
                        .labelsHidden()
                        .vmmGlassInput(cornerRadius: 8, height: 26, focused: sizeField)
                        .frame(width: 62)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .disabled(locked || resizing)
                        .focused($sizeField)
                        .onSubmit { commitTyped() }
                        .help(locked ? "Stop VM to resize storage" : "Enter size in GB")
                    Text("GB")
                        .foregroundStyle(.secondary)
                }
            }
            VMMGlassSlider(
                value: $sliderGB,
                trackRange: 0...Double(diskUpper),
                allowedRange: Double(diskLower)...Double(diskUpper),
                valueLabel: { "\(Self.whole($0, from: diskLower, through: diskUpper)) GB" },
                onEditingChanged: { editing in
                    if editing {
                        draggingDisk = true
                        dragStartGB = sliderGB
                    } else {
                        draggingDisk = false
                        let gb = Self.whole(sliderGB, from: diskLower, through: diskUpper)
                        if gb != Self.whole(dragStartGB, from: diskLower, through: diskUpper) {
                            if !sizeField { typedGB = "\(gb)" }
                            resize(gb)
                        }
                    }
                }
            )
            .disabled(locked || resizing)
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
            } else if typedGB == typedAtFocus || typedGB == "\(savedDiskGB)" {
                typedGB = "\(savedDiskGB)"
            } else {
                commitTyped()
            }
        }
        .onChange(of: sliderGB) { _, value in
            if ignoreSlider {
                ignoreSlider = false
                return
            }
            let gb = Self.whole(value, from: diskLower, through: diskUpper)
            if !sizeField { typedGB = "\(gb)" }
            guard !draggingDisk else { return }
            resize(gb)
        }
    }

    private func row(
        title: String,
        systemImage: String,
        valueText: String,
        minText: String,
        maxText: String,
        value: Int,
        range: ClosedRange<Int>,
        set: @escaping (Int) -> Void,
        commit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 18, alignment: .center)
                Text(title)
                Spacer()
                Text(valueText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            VMMGlassSlider(
                value: Binding(
                    get: { min(max(Double(value), Double(range.lowerBound)), Double(range.upperBound)) },
                    set: { set(Int($0.rounded())) }
                ),
                trackRange: Double(range.lowerBound)...Double(range.upperBound),
                valueLabel: { raw in
                    let n = Int(raw.rounded())
                    return title == "CPU" ? Self.cores(n) : "\(n) GB"
                },
                onEditingChanged: { editing in
                    if !editing { commit() }
                }
            )
            .frame(maxWidth: .infinity)
            .disabled(locked)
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

    private func load(keepError: Bool = false) {
        if !keepError { error = nil }
        readEpoch += 1
        let epoch = readEpoch
        let path = disk
        DispatchQueue.global(qos: .userInitiated).async {
            let status = Worker.status(disk: URL(fileURLWithPath: path))
            let hardware = GuestHardware.clamp(
                cpuCount: status.cpu ?? GuestHardware.defaultCPU,
                memoryGB: status.memoryGB ?? GuestHardware.defaultMemoryGB
            )
            DispatchQueue.main.async {
                guard epoch == readEpoch, path == disk, !resizing, !draggingDisk else { return }
                cpu = hardware.cpu
                memory = hardware.memoryGB
                savedCPU = cpu
                savedMemory = memory
                deleteProtected = path.isEmpty ? false : status.deleteProtected
                memoryBalloon = path.isEmpty ? true : status.memoryBalloon
                apply(status.diskBounds)
            }
        }
    }

    private func setMemoryBalloon(_ on: Bool) {
        guard !disk.isEmpty, on != memoryBalloon else { return }
        memoryBalloon = on
        savingMemoryBalloon = true
        let path = disk
        DispatchQueue.global(qos: .userInitiated).async {
            let err = Worker.setMemoryBalloonEnabled(disk: URL(fileURLWithPath: path), enabled: on)
            DispatchQueue.main.async {
                guard path == disk else { return }
                savingMemoryBalloon = false
                if let err {
                    memoryBalloon = !on
                    error = err
                } else {
                    NotificationCenter.default.post(
                        name: .vmmMemoryBalloonChanged,
                        object: path,
                        userInfo: ["enabled": on]
                    )
                }
            }
        }
    }

    private func setDeleteProtected(_ on: Bool) {
        guard !disk.isEmpty, on != deleteProtected else { return }
        deleteProtected = on
        savingDeleteProtection = true
        let path = disk
        DispatchQueue.global(qos: .userInitiated).async {
            let err = Worker.setDeleteProtected(disk: URL(fileURLWithPath: path), protected: on)
            DispatchQueue.main.async {
                guard path == disk else { return }
                savingDeleteProtection = false
                if let err {
                    deleteProtected = !on
                    error = err
                } else {
                    NotificationCenter.default.post(
                        name: .vmmDeleteProtectionChanged,
                        object: path,
                        userInfo: ["protected": on]
                    )
                }
            }
        }
    }

    private func refreshEnds() {
        guard running, !resizing, !draggingDisk, !refreshingEnds, !disk.isEmpty else { return }
        refreshingEnds = true
        let epoch = readEpoch
        let path = disk
        DispatchQueue.global(qos: .utility).async {
            let bounds = Worker.diskSize(disk: URL(fileURLWithPath: path))
            DispatchQueue.main.async {
                refreshingEnds = false
                guard epoch == readEpoch, path == disk, running, !resizing, !draggingDisk else { return }
                applyEnds(bounds)
            }
        }
    }

    private func apply(_ size: (current: Int, min: Int, max: Int)?) {
        guard let size else { return }
        minDiskGB = min(size.current, size.min)
        maxDiskGB = max(size.current, size.max)
        diskGB = min(max(size.current, diskLower), diskUpper)
        savedDiskGB = diskGB
        if !sizeField { typedGB = "\(diskGB)" }
        let next = Double(diskGB)
        ignoreSlider = next != sliderGB
        sliderGB = next
    }

    private func applyEnds(_ size: (current: Int, min: Int, max: Int)?) {
        guard let size else { return }
        minDiskGB = min(size.current, size.min)
        maxDiskGB = max(size.current, size.max)
    }

    private static func whole(_ value: Double, from lower: Int, through upper: Int) -> Int {
        min(max(Int(value.rounded()), lower), upper)
    }

    private func commitTyped() {
        let digits = typedGB.trimmingCharacters(in: .whitespaces)
        guard let parsed = Int(digits) else {
            typedGB = "\(savedDiskGB)"
            typedAtFocus = typedGB
            NSSound.beep()
            return
        }
        let gb = min(max(parsed, diskLower), diskUpper)
        if gb != parsed {
            NSSound.beep()
        }
        error = nil
        typedGB = "\(gb)"
        typedAtFocus = typedGB
        let next = Double(gb)
        ignoreSlider = next != sliderGB
        sliderGB = next
        resize(gb)
    }

    private func resize(_ gb: Int) {
        guard !locked, !resizing, gb != savedDiskGB else { return }
        resizing = true
        error = nil
        readEpoch += 1
        let path = disk
        DispatchQueue.global(qos: .userInitiated).async {
            let (read, failure) = Worker.resizeDisk(disk: URL(fileURLWithPath: path), gb: gb)
            DispatchQueue.main.async {
                resizing = false
                guard path == disk else { return }
                if let failure {
                    error = failure
                    diskGB = savedDiskGB
                    typedGB = "\(savedDiskGB)"
                    let next = Double(savedDiskGB)
                    ignoreSlider = next != sliderGB
                    sliderGB = next
                } else if read != nil {
                    apply(read)
                }
            }
        }
    }

    private func store() {
        let hardware = GuestHardware.clamp(cpuCount: cpu, memoryGB: memory)
        cpu = hardware.cpu
        memory = hardware.memoryGB
        guard !locked else { return }
        guard cpu != savedCPU || memory != savedMemory else { return }
        let path = disk
        let nextCPU = cpu
        let nextMemory = memory
        DispatchQueue.global(qos: .userInitiated).async {
            let err = GuestHardware.save(beside: URL(fileURLWithPath: path), cpu: nextCPU, memoryGB: nextMemory)
            DispatchQueue.main.async {
                guard path == disk else { return }
                error = err
                if err == nil {
                    savedCPU = nextCPU
                    savedMemory = nextMemory
                }
            }
        }
    }
}

// ClampedSlider replaced by shared Liquid Glass VMMGlassSlider in SidePanel.swift.

/// Places the storage slider's minimum and maximum numbers along a 0-based track width,
/// positioning the minimum value at its proportional track location without clipping or overlapping the maximum.
struct StorageScaleLayout: Layout {
    let minimum: Int
    let maximum: Int

    static let knobInset: CGFloat = 10
    static let minGap: CGFloat = 6

    static func minimumCenterX(
        width: CGFloat,
        minimum: Int,
        maximum: Int,
        minWidth: CGFloat,
        maxWidth: CGFloat
    ) -> CGFloat {
        CGFloat(vmm_storage_min_center_x(
            Double(width),
            Int64(minimum),
            Int64(maximum),
            Double(minWidth),
            Double(maxWidth),
            Double(knobInset),
            Double(minGap)
        ))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        let naturalWidth = sizes.reduce(0) { $0 + $1.width } + Self.minGap * CGFloat(max(0, sizes.count - 1))
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = proposed
        } else {
            width = naturalWidth
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if subviews.count == 1 {
            let maxSize = subviews[0].sizeThatFits(.unspecified)
            subviews[0].place(
                at: CGPoint(x: bounds.maxX, y: bounds.midY),
                anchor: .trailing,
                proposal: ProposedViewSize(maxSize)
            )
            return
        }
        guard subviews.count == 2 else { return }

        let minSize = subviews[0].sizeThatFits(.unspecified)
        let maxSize = subviews[1].sizeThatFits(.unspecified)

        let centerX = bounds.minX + Self.minimumCenterX(
            width: bounds.width,
            minimum: minimum,
            maximum: maximum,
            minWidth: minSize.width,
            maxWidth: maxSize.width
        )
        subviews[0].place(
            at: CGPoint(x: centerX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(minSize)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(maxSize)
        )
    }
}

