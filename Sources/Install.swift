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

/// Cloned virtual machine view and toolbar (library detail pane or dedicated guest window).
struct Install: View {
    let disk: String
    var machineName: String? = nil
    /// Dedicated guest window mode. When true, uses the compact window toolbar.
    var windowed = false
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var slot: GuestSlot
    @ObservedObject private var tabsSlot: SideTabsSlot
    @State private var confirmingStop = false

    init(
        disk: String,
        machineName: String? = nil,
        windowed: Bool = false,
        slot: GuestSlot? = nil,
        tabsSlot: SideTabsSlot? = nil,
        session: GuestSession? = nil,
        onOpen: (() -> Void)? = nil
    ) {
        self.disk = disk
        self.machineName = machineName
        self.windowed = windowed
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
        mainArea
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
            // Only the pane that currently shows this guest answers (library detail or its dedicated window).
            guard (note.object as? String) == disk, !stopDisabled, windowed || !guest.inDedicatedWindow else { return }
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

    @ViewBuilder
    private var mainArea: some View {
        if windowed {
            guestStage
                .toolbar { windowedToolbar }
                .navigationTitle(machineName ?? "Debian")
                .navigationSubtitle(statusSubtitle)
        } else {
            guestStage
        }
    }

    /// Window subtitle: state, plus the guest address while running (comma, no middle dot).
    private var statusSubtitle: String {
        if !windowed && guest.inDedicatedWindow && !guest.stopped {
            return "Running in separate window"
        }
        if guest.starting { return "Starting…" }
        if guest.stopping { return "Stopping…" }
        if guest.pausing { return "Pausing…" }
        if guest.paused { return "Paused" }
        if guest.stopped { return "Stopped" }
        if let ip = guest.ip, !ip.isEmpty { return "Running, \(ip)" }
        return "Running"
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

    private var showsGuest: Bool { windowed || !guest.inDedicatedWindow }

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
            if let preview = guest.pausePreview {
                Image(nsImage: preview)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .opacity(0.45)
            }
            if let onOpen {
                VStack(spacing: 10) {
                    Button("Show Window", action: onOpen)
                        .vmmGlassProminentButtonStyle()
                        .controlSize(.large)
                    Text("Open in a separate window")
                        .font(.callout)
                        .foregroundStyle(Color.white.opacity(0.7))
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

    @ToolbarContentBuilder
    private var windowedToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            playPauseButton
            stopButton
        }
    }

    private var showPauseIcon: Bool {
        !guest.stopped && !guest.paused && !guest.starting && !guest.stopping
    }

    private var playPauseButton: some View {
        Button {
            if guest.stopped || guest.paused {
                guest.bootDisk(disk, pointer: true)
            } else {
                guest.pauseGuest()
            }
        } label: {
            Image(systemName: showPauseIcon ? "pause.fill" : "play.fill")
        }
        .disabled(guest.starting || guest.pausing || guest.stopping)
        .help(showPauseIcon ? "Pause" : (guest.paused ? "Resume" : "Start"))
    }

    private var stopDisabled: Bool {
        guest.stopping || (guest.stopped && !guest.paused && !guest.pausing)
    }

    private var stopButton: some View {
        Button { confirmingStop = true } label: {
            Image(systemName: "stop.fill")
        }
        .disabled(stopDisabled)
        .help("Stop…")
    }
}

/// Hardware and storage settings displayed in the right-side panel.
struct MachineSettings: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var transitioning: Bool = false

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
    @State private var diskWatch = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var maxCPU: Int { max(1, VZVirtualMachineConfiguration.maximumAllowedCPUCount) }
    private var maxMemory: Int { max(1, Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024 * 1024))) }

    var body: some View {
        ScrollView {
            VStack(alignment: .trailing, spacing: 12) {
                VMMSection {
                    VMMSectionHeader {
                        HStack(spacing: 5) {
                            VMMSectionTitle("Hardware")
                            if locked {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .help("Stop VM to edit hardware")
                                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                            }
                        }
                    } trailing: {
                        EmptyView()
                    }
                } content: {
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

                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: disk)])
                }
                .vmmGlassButtonStyle()
                .disabled(disk.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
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
                apply(status.diskBounds)
            }
        }
    }

    private func refreshEnds() {
        guard running, !resizing, !draggingDisk else { return }
        readEpoch += 1
        let epoch = readEpoch
        let path = disk
        DispatchQueue.global(qos: .utility).async {
            let status = Worker.status(disk: URL(fileURLWithPath: path))
            DispatchQueue.main.async {
                guard epoch == readEpoch, path == disk, running, !resizing, !draggingDisk else { return }
                applyEnds(status.diskBounds)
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

private func failureText(_ error: Error?) -> String? {
    error?.localizedDescription
}

private func failureText(_ result: Result<Void, Error>) -> String? {
    if case .failure(let error) = result { return error.localizedDescription }
    return nil
}

private func pngData(_ image: NSImage) -> Data? {
    var rect = NSRect(origin: .zero, size: image.size)
    if let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
        if let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            return data
        }
    }
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
}

private func ownedImage(_ image: CGImage, size: CGSize) -> NSImage {
    let width = image.width
    let height = image.height
    let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let alpha: CGImageAlphaInfo = switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
        .noneSkipLast
    default:
        .premultipliedLast
    }
    guard width > 0, height > 0, let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: alpha.rawValue
    ) else {
        return NSImage(cgImage: image, size: size)
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let copy = ctx.makeImage() else {
        return NSImage(cgImage: image, size: size)
    }
    return NSImage(cgImage: copy, size: size)
}

/// Guest framebuffers (`virtio-gpu` `XRGB8888`, UEFI GOP, X11 Depth 24) leave the 4th byte as `0x00`
/// inside a `'BGRA'` `IOSurface`. Read the scanout with `noneSkipFirst`/`noneSkipLast` so `X=0` pixels
/// (like GRUB or Debian's blue desktop wallpaper) stay opaque instead of becoming transparent over black.
private func ioSurfaceCGImage(_ surface: IOSurfaceRef) -> CGImage? {
    let locked = IOSurfaceLock(surface, .readOnly, nil)
    defer {
        if locked == KERN_SUCCESS {
            IOSurfaceUnlock(surface, .readOnly, nil)
        }
    }
    if locked == KERN_SUCCESS, IOSurfaceGetPlaneCount(surface) <= 1 {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let bytesPerElement = IOSurfaceGetBytesPerElement(surface)
        let format = IOSurfaceGetPixelFormat(surface)
        let bitmapInfo: CGBitmapInfo? = switch format {
        case 0x42475241, 0x42475258: // 'BGRA', 'BGRX'
            CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        case 0x52474241, 0x52474258: // 'RGBA', 'RGBX'
            CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        case 0x41524742, 0x58524742: // 'ARGB', 'XRGB'
            CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        case 0x41424752, 0x58424752: // 'ABGR', 'XBGR'
            CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        default:
            nil
        }
        if width > 1, height > 1, bytesPerElement == 4, bytesPerRow >= width * 4, let bitmapInfo {
            let copy = Data(bytes: IOSurfaceGetBaseAddress(surface), count: bytesPerRow * height)
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            if let provider = CGDataProvider(data: copy as CFData),
               let cg = CGImage(
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bitsPerPixel: 32,
                   bytesPerRow: bytesPerRow,
                   space: space,
                   bitmapInfo: bitmapInfo,
                   provider: provider,
                   decode: nil,
                   shouldInterpolate: true,
                   intent: .defaultIntent
               ) {
                return cg
            }
        }
    }
    let ci = CIImage(ioSurface: surface).settingAlphaOne(in: CGRect(
        x: 0,
        y: 0,
        width: IOSurfaceGetWidth(surface),
        height: IOSurfaceGetHeight(surface)
    ))
    guard ci.extent.width > 1, ci.extent.height > 1 else { return nil }
    return CIContext(options: nil).createCGImage(ci, from: ci.extent)
}

private func opaqueScanoutCGImage(_ cg: CGImage) -> CGImage {
    guard cg.bitsPerComponent == 8, cg.bitsPerPixel == 32 else { return cg }
    let replacement: CGImageAlphaInfo? = switch cg.alphaInfo {
    case .first: .noneSkipFirst
    case .last: .noneSkipLast
    default: nil
    }
    guard let replacement, let provider = cg.dataProvider else { return cg }
    let order = cg.bitmapInfo.intersection(.byteOrderMask)
    let info = order.union(CGBitmapInfo(rawValue: replacement.rawValue))
    let space = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CGImage(
        width: cg.width,
        height: cg.height,
        bitsPerComponent: cg.bitsPerComponent,
        bitsPerPixel: cg.bitsPerPixel,
        bytesPerRow: cg.bytesPerRow,
        space: space,
        bitmapInfo: info,
        provider: provider,
        decode: cg.decode,
        shouldInterpolate: cg.shouldInterpolate,
        intent: cg.renderingIntent
    ) ?? cg
}

private func largerCGImage(_ lhs: CGImage?, _ rhs: CGImage?) -> CGImage? {
    guard let rhs else { return lhs }
    guard let lhs else { return rhs }
    return rhs.width * rhs.height > lhs.width * lhs.height ? rhs : lhs
}

private func layerCGImage(_ layer: CALayer, isRoot: Bool = false) -> CGImage? {
    if !isRoot, (layer.isHidden || layer.opacity <= 0.01) {
        return nil
    }
    var best: CGImage?
    if let contents = layer.contents {
        let cf = contents as CFTypeRef
        let typeID = CFGetTypeID(cf)
        if typeID == IOSurfaceGetTypeID() {
            let surface = unsafeBitCast(cf, to: IOSurfaceRef.self)
            best = largerCGImage(best, ioSurfaceCGImage(surface))
        } else if typeID == CGImage.typeID {
            let cg = unsafeBitCast(cf, to: CGImage.self)
            if cg.width > 1, cg.height > 1 {
                best = largerCGImage(best, opaqueScanoutCGImage(cg))
            }
        }
    }
    for sub in layer.sublayers ?? [] {
        best = largerCGImage(best, layerCGImage(sub))
    }
    return best
}

private func viewCGImage(_ view: NSView, isRoot: Bool = true) -> CGImage? {
    if !isRoot, (view.isHidden || view.alphaValue <= 0.01) {
        return nil
    }
    var best: CGImage?
    if let layer = view.layer {
        best = largerCGImage(best, layerCGImage(layer, isRoot: isRoot))
    }
    for sub in view.subviews {
        best = largerCGImage(best, viewCGImage(sub, isRoot: false))
    }
    return best
}

private func clearLayerContents(_ layer: CALayer) {
    if let contents = layer.contents {
        let typeID = CFGetTypeID(contents as CFTypeRef)
        if typeID == IOSurfaceGetTypeID() || typeID == CGImage.typeID {
            layer.contents = nil
        }
    }
    for sub in layer.sublayers ?? [] {
        clearLayerContents(sub)
    }
}

func scanoutThumbnailImage(from view: NSView, targetSize: CGSize) -> NSImage? {
    guard let cg = viewCGImage(view) else { return nil }
    let width = max(Int(targetSize.width * 2), 1)
    let height = max(Int(targetSize.height * 2), 1)
    let space = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else {
        return NSImage(cgImage: cg, size: targetSize)
    }
    ctx.interpolationQuality = .medium
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let scaled = ctx.makeImage() else {
        return NSImage(cgImage: cg, size: targetSize)
    }
    return NSImage(cgImage: scaled, size: targetSize)
}

func clearResidualFrame(_ view: NSView) {
    if let layer = view.layer {
        clearLayerContents(layer)
    }
    for sub in view.subviews {
        clearResidualFrame(sub)
    }
}

private func visiblePixels(_ image: NSImage) -> Bool {
    var rect = NSRect(origin: .zero, size: image.size)
    guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil), cg.width > 1, cg.height > 1 else {
        return false
    }
    switch cg.alphaInfo {
    case .none, .noneSkipLast, .noneSkipFirst:
        return true
    default:
        break
    }
    var buf = [UInt8](repeating: 0, count: 8 * 8 * 4)
    return buf.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
            data: raw.baseAddress,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return true
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        return stride(from: 3, to: raw.count, by: 4).contains { raw[$0] > 8 }
    }
}

final class MachineDelegate: NSObject, VZVirtualMachineDelegate {
    weak var session: GuestSession?
    var token = 0

    func guestDidStop(_: VZVirtualMachine) {
        deliver(token, nil)
    }

    func virtualMachine(_: VZVirtualMachine, didStopWithError error: Error) {
        deliver(token, error.localizedDescription)
    }

    func virtualMachine(_ vm: VZVirtualMachine, networkDevice: VZNetworkDevice, attachmentWasDisconnectedWithError _: Error) {
        let current = token
        let session = session
        DispatchQueue.main.async {
            session?.reattachDisconnectedNetwork(current, vm: vm, device: networkDevice)
        }
    }

    private func deliver(_ token: Int, _ message: String?) {
        let session = session
        DispatchQueue.main.async {
            session?.stoppedFromDelegate(token, message: message)
        }
    }
}

/// Lifecycle controller for a cloned virtual machine (start, pause, resume, restore, stop, and window handoff).
final class GuestSession: ObservableObject {
    @Published var headline: String
    @Published var error: String?
    @Published var stopped = true
    @Published var inDedicatedWindow = false
    @Published private(set) var screenEpoch = 0
    @Published var paused = false
    /// Set immediately on Start/Resume click until boot or restore completes or fails, preventing premature Pause.
    @Published private(set) var starting = false
    /// Set immediately on Pause click until state saving completes or fails, preventing double-clicks.
    @Published private(set) var pausing = false
    /// Set immediately on Stop click until VM halt and pause cleanup finish, preventing premature Start.
    @Published private(set) var stopping = false
    @Published private(set) var livePreview: NSImage?
    /// Last rendered frame (saved pause preview or live cached screen pixels) for New Tab thumbnails.
    var previewImage: NSImage? {
        if let pausePreview { return pausePreview }
        if !stopped {
            if let live = currentPane?.screen.cachedPixels() ?? liveScreen?.cachedPixels(), visiblePixels(live) {
                return live
            }
            if let livePreview { return livePreview }
        }
        return nil
    }

    func captureLivePreview(from screen: InstallScreen? = nil) {
        guard !stopped, !paused else { return }
        let target = screen ?? currentPane?.screen ?? liveScreen
        if let shot = target?.cachedPixels(), visiblePixels(shot) {
            livePreview = shot
        }
    }

    @Published var pausePreview: NSImage?
    /// Resolved guest IPv4 address, polled independently of SSH while the machine is running.
    @Published private(set) var ip: String?
    /// Whether TCP port 22 on the guest is currently accepting connections.
    @Published private(set) var sshReady = false

    weak var activePane: GuestPane?
    private var liveScreen: InstallScreen?
    /// Persistent `VZVirtualMachineView` owned by this session so reparenting across tabs or windows
    /// never destroys `_VZFramebufferView`'s display/pointer geometry (macOS Virtualization.framework
    /// leaves `_VZFramebufferView` at `.zero` if a new `VZVirtualMachineView` attaches to an already-running VM).
    var screen: InstallScreen {
        if let existing = liveScreen { return existing }
        let created = InstallScreen()
        created.setContentHuggingPriority(.defaultLow, for: .horizontal)
        created.setContentHuggingPriority(.defaultLow, for: .vertical)
        created.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        created.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        created.wantsLayer = true
        created.isHidden = true
        created.alphaValue = 0
        liveScreen = created
        return created
    }
    var onStopOrPause: ((Bool) -> Void)?
    private let callbacks = MachineDelegate()
    private var generation = 0
    var currentGeneration: Int { generation }
    private(set) var machine: VZVirtualMachine?
    private var diskURL: URL?
    private var started = false
    private var loadedPreviewPath: String?
    private var pauseCompletions: [() -> Void] = []
    private var ipTimer: Timer?
    private var ipTimerInterval: TimeInterval = 0
    private var sshUnreadyPolls = 0
    private var ipProbeInFlight = false
    private var ipEpoch = 0
    private var restoredNetRetryPolls = 0

    init(paused: Bool = false) {
        self.paused = paused
        self.headline = paused
            ? "Debian is paused."
            : "Debian is stopped. The guest disk is the installed system."
        callbacks.session = self
    }

    init(disk: String, paused: Bool, previewPath: String?) {
        self.diskURL = URL(fileURLWithPath: disk)
        self.started = true
        self.stopped = true
        self.paused = paused
        self.loadedPreviewPath = paused ? previewPath : nil
        self.pausePreview = paused ? GuestPause.loadPreview(path: previewPath) : nil
        self.headline = paused
            ? "Debian is paused."
            : "Debian is stopped. The guest disk is the installed system."
        callbacks.session = self
    }

    convenience init(disk: String) {
        let status = Worker.status(disk: URL(fileURLWithPath: disk))
        self.init(disk: disk, paused: status.paused, previewPath: status.preview)
    }

    deinit {
        ipTimer?.invalidate()
        finishPauseCompletions()
        let running = machine
        machine = nil
        running?.delegate = nil
        if let existing = liveScreen, existing.virtualMachine === running {
            existing.virtualMachine = nil
        }
        running?.stop { _ in }
    }

    /// True when this guest is actively running or already mid-pause and should finish saving state before app quit.
    var needsPauseOnQuit: Bool {
        pausing || (!stopped && !paused && !starting && !stopping && machine != nil)
    }

    private func finishPauseCompletions() {
        guard !pauseCompletions.isEmpty else { return }
        let callbacks = pauseCompletions
        pauseCompletions.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    func retarget(_ path: String) {
        let next = URL(fileURLWithPath: path)
        if diskURL != next {
            diskURL = next
            if loadedPreviewPath != nil {
                loadedPreviewPath = GuestPause.preview(beside: next).path
            }
        }
    }

    func releaseScreen() {
        activePane?.detach(from: self)
    }

    func claimScreen() {
        activePane?.detach(from: self)
        screenEpoch += 1
    }

    func showScreen() {
        guard let pane = activePane, pane.boundSession === self else { return }
        pane.syncMachine()
    }

    func syncIdleFromWorker(disk: String, paused isPaused: Bool, previewPath: String?) {
        if started && (!stopped || pausing || starting || stopping) { return }
        if paused, machine != nil, diskURL?.path == disk { return }
        stopIPMonitoring()
        diskURL = URL(fileURLWithPath: disk)
        started = true
        if pausing { pausing = false }
        if !stopped { stopped = true }
        if paused != isPaused { paused = isPaused }
        if livePreview != nil { livePreview = nil }
        let wantPreview = isPaused ? previewPath : nil
        if loadedPreviewPath != wantPreview || (wantPreview == nil && pausePreview != nil) {
            loadedPreviewPath = wantPreview
            pausePreview = GuestPause.loadPreview(path: wantPreview)
        }
        let nextHeadline = isPaused
            ? "Debian is paused."
            : "Debian is stopped. The guest disk is the installed system."
        if headline != nextHeadline {
            headline = nextHeadline
        }
    }

    func holdClone(_ path: String) {
        if started && (!stopped || pausing || starting || stopping) { return }
        if paused, machine != nil, diskURL?.path == path { return }
        let target = URL(fileURLWithPath: path)
        let status = Worker.status(disk: target)
        syncIdleFromWorker(disk: path, paused: status.paused, previewPath: status.preview)
    }

    /// Non-blocking variant for tab switches: keeps cached state immediately and refreshes disk metadata off the main thread.
    func holdCloneAsync(_ path: String) {
        if started && (!stopped || pausing || starting || stopping) { return }
        if paused, machine != nil, diskURL?.path == path { return }
        let target = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = Worker.status(disk: target)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.started && (!self.stopped || self.pausing || self.starting || self.stopping) { return }
                if self.paused, self.machine != nil, self.diskURL?.path == path { return }
                self.syncIdleFromWorker(disk: path, paused: status.paused, previewPath: status.preview)
            }
        }
    }

    func bootDisk(_ path: String, pointer: Bool = true) {
        guard (!started || stopped || paused), !starting, !pausing, !stopping else { return }
        started = true
        starting = true
        let target = URL(fileURLWithPath: path)
        diskURL = target
        stopIPMonitoring(clear: true)
        stopped = false
        error = nil
        if paused, let vm = machine {
            resumePaused(vm, disk: target)
            return
        }
        if paused || GuestPause.isPaused(beside: target) {
            restorePaused(pointer: pointer)
            return
        }
        paused = false
        restoredNetRetryPolls = 0
        loadedPreviewPath = nil
        pausePreview = nil
        livePreview = nil
        headline = "Starting Debian."
        boot { try Guest.boot(disk: target, pointer: pointer) }
    }

    /// Starts the VM if stopped, resumes it if paused, or queues start once an in-flight pause/stop completes.
    func ensureRunning(_ path: String, pointer: Bool = true) {
        if pausing {
            pauseGuest { [weak self] in
                self?.bootDisk(path, pointer: pointer)
            }
            return
        }
        if stopping {
            let token = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, token == self.generation else { return }
                self.ensureRunning(path, pointer: pointer)
            }
            return
        }
        bootDisk(path, pointer: pointer)
    }

    func pauseGuest(completion: (() -> Void)? = nil) {
        if pausing {
            if let completion { pauseCompletions.append(completion) }
            return
        }
        guard !stopped, !paused, !starting, !stopping, let vm = machine, let disk = diskURL else {
            completion?()
            return
        }
        if let completion { pauseCompletions.append(completion) }
        pausing = true
        stopIPMonitoring()
        onStopOrPause?(true)
        headline = "Pausing Debian."
        let token = generation
        let earlier = currentPane?.screen.snapshot() ?? liveScreen?.snapshot() ?? livePreview
        let failed: (String) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.pauseFailed(token, message) }
        }
        let pausedVM: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                let shot = [earlier, self.currentPane?.screen.cachedPixels(), self.liveScreen?.cachedPixels(), self.livePreview]
                    .compactMap { $0 }
                    .first(where: visiblePixels)
                if let shot {
                    self.pausePreview = shot
                    if let pane = self.currentPane {
                        pane.show(shot)
                        pane.syncMachine()
                    }
                }
                self.writePause(token, disk: disk, frame: shot)
            }
        }
        vm.pause { result in
            if let message = failureText(result) {
                failed(message)
                return
            }
            pausedVM()
        }
    }

    func halt() {
        guard (!stopped || paused || pausing), !stopping else { return }
        let wasPausing = pausing
        stopped = true
        starting = false
        stopIPMonitoring()
        onStopOrPause?(false)
        headline = "Debian stopped. The guest disk is the installed system."
        let running = machine
        dropMachine()
        let disk = diskURL
        let drop = disk.map { paused || wasPausing || GuestPause.isPaused(beside: $0) } ?? false
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        livePreview = nil
        let group = DispatchGroup()
        var needsWait = false
        if let running {
            needsWait = true
            group.enter()
            running.stop { _ in
                group.leave()
            }
        }
        if let disk, drop {
            needsWait = true
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = Worker.clearPaused(disk: disk)
                DispatchQueue.main.async { self?.publishLibrary() }
                group.leave()
            }
        }
        if needsWait {
            stopping = true
            let stopToken = generation
            group.notify(queue: .main) { [weak self] in
                guard let self, stopToken == self.generation else { return }
                self.stopping = false
            }
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        stopped = true
        starting = false
        pausing = false
        stopping = false
        stopIPMonitoring()
        onStopOrPause?(false)
        let running = machine
        dropMachine()
        guard let running else {
            completion?()
            return
        }
        running.stop { _ in DispatchQueue.main.async { completion?() } }
    }

    fileprivate func stoppedFromDelegate(_ token: Int, message: String?) {
        guard token == generation, !stopped else { return }
        stopped = true
        starting = false
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        livePreview = nil
        stopIPMonitoring()
        onStopOrPause?(false)
        dropMachine()
        if let message, error == nil {
            fail(message)
        } else {
            headline = "Debian stopped. The guest disk is the installed system."
        }
    }

    private func boot(_ make: () throws -> VZVirtualMachine) {
        starting = true
        do {
            let vm = try make()
            bind(vm)
            let token = generation
            let startedCallback: (String?) -> Void = { [weak self] message in
                DispatchQueue.main.async {
                    self?.bootFinished(token, message: message)
                }
            }
            vm.start { result in
                startedCallback(failureText(result))
            }
        } catch {
            starting = false
            stopped = true
            stopIPMonitoring()
            fail(error.localizedDescription)
        }
    }

    private func bootFinished(_ token: Int, message: String?) {
        guard token == generation, machine != nil else { return }
        starting = false
        if let message {
            stopped = true
            stopIPMonitoring()
            dropMachine()
            fail(message)
            return
        }
        stopped = false
        headline = "Debian is running from the guest disk."
        startIPMonitoring()
    }

    private func resumePaused(_ vm: VZVirtualMachine, disk: URL) {
        paused = true
        headline = "Resuming Debian."
        let token = generation
        let resumed: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.resumeFinished(token, disk: disk, message: message) }
        }
        vm.resume { result in
            resumed(failureText(result))
        }
    }

    private func restorePaused(pointer: Bool, attachAudio: Bool = true) {
        guard let disk = diskURL else { return }
        if !GuestPause.hasMachineID(beside: disk) {
            dropUnrestorablePause(disk, pointer: pointer)
            return
        }
        #if arch(arm64)
        starting = true
        paused = true
        headline = "Resuming Debian."
        let vm: VZVirtualMachine
        do {
            vm = try Guest.boot(disk: disk, pointer: pointer, attachAudio: attachAudio)
        } catch {
            starting = false
            paused = true
            stopped = true
            stopIPMonitoring()
            fail(error.localizedDescription)
            headline = "Debian is paused."
            return
        }
        bind(vm)
        let token = generation
        let resumed: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async {
                self?.resumeFinished(token, disk: disk, restoredFromFile: true, message: message)
            }
        }
        vm.restoreMachineStateFrom(url: GuestPause.state(beside: disk)) { [weak self] (error: Error?) in
            if let error {
                DispatchQueue.main.async {
                    self?.handleRestoreError(
                        token,
                        vm: vm,
                        disk: disk,
                        pointer: pointer,
                        attachAudio: attachAudio,
                        error: error
                    )
                }
                return
            }
            DispatchQueue.main.async {
                guard let self, token == self.generation, self.machine === vm else {
                    vm.stop { _ in }
                    return
                }
                vm.resume { result in
                    resumed(failureText(result))
                }
            }
        }
        #else
        dropUnrestorablePause(disk, pointer: pointer)
        #endif
    }

    func handleRestoreError(
        _ token: Int,
        vm: VZVirtualMachine?,
        disk: URL,
        pointer: Bool,
        attachAudio: Bool,
        error: Error,
        retryLegacyAudio: ((URL, Bool) -> Void)? = nil,
        fallbackColdBoot: ((URL, Bool) -> Void)? = nil
    ) {
        guard token == generation, machine === vm else { return }
        let nsError = error as NSError
        if nsError.domain == VZErrorDomain && nsError.code == VZError.Code.restore.rawValue {
            dropMachine(keepStarting: true)
            if attachAudio {
                if let retryLegacyAudio {
                    retryLegacyAudio(disk, pointer)
                } else {
                    restorePaused(pointer: pointer, attachAudio: false)
                }
            } else if let fallbackColdBoot {
                fallbackColdBoot(disk, pointer)
            } else {
                dropUnrestorablePause(disk, pointer: pointer)
            }
            return
        }
        restoreFailed(token, failureText(error) ?? error.localizedDescription)
    }

    func dropUnrestorablePause(
        _ disk: URL,
        pointer: Bool,
        startBoot: ((URL, Bool) -> Void)? = nil
    ) {
        generation += 1
        callbacks.token = generation
        let clearToken = generation
        diskURL = disk
        started = true
        starting = true
        stopped = false
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        livePreview = nil
        headline = "Saved state could not be restored. Starting Debian."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = Worker.clearPaused(disk: disk)
            DispatchQueue.main.async {
                guard let self else { return }
                self.publishLibrary()
                guard clearToken == self.generation, !self.stopped else { return }
                if let startBoot {
                    startBoot(disk, pointer)
                } else {
                    self.boot { try Guest.boot(disk: disk, pointer: pointer) }
                }
            }
        }
    }

    private func restoreFailed(_ token: Int, _ message: String) {
        guard token == generation else { return }
        starting = false
        paused = true
        stopped = true
        stopIPMonitoring()
        dropMachine()
        error = message
        headline = "Debian is paused."
    }

    private func resumeFinished(_ token: Int, disk: URL, restoredFromFile: Bool = false, message: String?) {
        guard token == generation, machine != nil else { return }
        if let message {
            starting = false
            paused = true
            stopped = true
            stopIPMonitoring()
            error = message
            headline = "Debian is paused."
            return
        }
        if restoredFromFile {
            restoredNetRetryPolls = 4
            rebindNetworkAttachment(token)
        } else {
            restoredNetRetryPolls = 0
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let err = Worker.clearPaused(disk: disk)
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                if let err { self.error = err }
                self.starting = false
                self.paused = false
                self.loadedPreviewPath = nil
                if let previous = self.pausePreview {
                    self.livePreview = previous
                }
                self.pausePreview = nil
                self.stopped = false
                self.headline = "Debian is running from the guest disk."
                self.startIPMonitoring()
                self.publishLibrary()
            }
        }
    }

    fileprivate func reattachDisconnectedNetwork(_ token: Int, vm: VZVirtualMachine, device: VZNetworkDevice) {
        guard token == generation, machine === vm, !stopped, !pausing else { return }
        device.attachment = VZNATNetworkDeviceAttachment()
    }

    /// Re-seats `VZNATNetworkDeviceAttachment` after `restoreMachineStateFrom` so `vmnet` binds
    /// a fresh host port and VirtIO link-down/link-up prompts the Linux guest to renew DHCP + ARP.
    private func rebindNetworkAttachment(_ token: Int) {
        guard token == generation, let vm = machine else { return }
        let devices = vm.networkDevices
        guard !devices.isEmpty else { return }
        for device in devices {
            device.attachment = nil
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak vm] in
            guard let self, let vm, token == self.generation, self.machine === vm, !self.pausing else { return }
            for device in vm.networkDevices {
                device.attachment = VZNATNetworkDeviceAttachment()
            }
            if !self.stopped && !self.paused {
                self.refreshIP()
            }
        }
    }

    private func pauseFailed(_ token: Int, _ message: String) {
        guard token == generation, machine != nil else { return }
        pausing = false
        error = message
        headline = "Debian is running from the guest disk."
        startIPMonitoring()
        finishPauseCompletions()
    }

    private func writePause(_ token: Int, disk: URL, frame: NSImage?) {
        guard token == generation, let vm = machine else { return }
        let url = GuestPause.state(beside: disk)
        _ = try? FileManager.default.removeItem(at: url)
        #if arch(arm64)
        let saved: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.pauseSaved(token, disk: disk, url: url, frame: frame, message: message) }
        }
        vm.saveMachineStateTo(url: url) { (error: Error?) in
            saved(failureText(error))
        }
        #else
        _ = vm
        pauseSaved(token, disk: disk, url: url, frame: frame, message: "Saving paused virtual machine state requires Apple silicon.")
        #endif
    }

    private var currentPane: GuestPane? {
        guard let pane = activePane, pane.boundSession === self else { return nil }
        return pane
    }

    private func pauseSaved(_ token: Int, disk: URL, url: URL, frame: NSImage?, message: String?) {
        guard token == generation, let vm = machine else { return }
        if let message {
            pausing = false
            error = message
            headline = "Debian is running from the guest disk."
            pausePreview = nil
            if let pane = currentPane {
                pane.show(nil)
                pane.syncMachine()
            }
            vm.resume { _ in }
            startIPMonitoring()
            finishPauseCompletions()
            return
        }
        let shot = [frame, pausePreview, currentPane?.screen.cachedPixels(), liveScreen?.cachedPixels(), livePreview]
            .compactMap { $0 }
            .first(where: visiblePixels)
        let previewData = shot.flatMap(pngData)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let previewURL = GuestPause.preview(beside: disk)
            if let previewData {
                try? previewData.write(to: previewURL, options: .atomic)
            } else {
                _ = try? FileManager.default.removeItem(at: previewURL)
            }
            let err = Worker.markPaused(disk: disk)
            DispatchQueue.main.async {
                guard let self, token == self.generation, self.machine != nil else { return }
                if let err {
                    self.pausing = false
                    self.error = err
                    self.headline = "Debian is running from the guest disk."
                    self.pausePreview = nil
                    if let pane = self.currentPane {
                        pane.show(nil)
                        pane.syncMachine()
                    }
                    self.machine?.resume { _ in }
                    self.startIPMonitoring()
                    _ = try? FileManager.default.removeItem(at: url)
                    _ = try? FileManager.default.removeItem(at: previewURL)
                    self.finishPauseCompletions()
                    return
                }
                let resolvedPreview = shot ?? previewData.flatMap { NSImage(data: $0) }
                self.loadedPreviewPath = previewData != nil ? previewURL.path : nil
                self.pausePreview = resolvedPreview
                if let pane = self.currentPane {
                    pane.show(resolvedPreview)
                    pane.syncMachine()
                }
                if resolvedPreview != nil, let running = self.machine {
                    self.dropMachine(keepPausing: true)
                    let stopToken = self.generation
                    running.stop { [weak self] _ in
                        DispatchQueue.main.async {
                            guard let self, stopToken == self.generation else { return }
                            self.pausing = false
                            self.paused = true
                            self.stopped = true
                            self.headline = "Debian is paused."
                            self.publishLibrary()
                            self.finishPauseCompletions()
                        }
                    }
                } else {
                    self.pausing = false
                    self.paused = true
                    self.stopped = true
                    self.headline = "Debian is paused."
                    self.publishLibrary()
                    self.finishPauseCompletions()
                }
            }
        }
    }

    private func bind(_ vm: VZVirtualMachine) {
        generation += 1
        callbacks.token = generation
        vm.delegate = callbacks
        machine = vm
        if let path = diskURL?.path {
            GuestVsockRegistry.register(disk: path, vm: vm)
        }
        let view = screen
        view.capture = false
        view.keyboard = false
        if view.virtualMachine !== vm {
            clearResidualFrame(view)
            view.virtualMachine = vm
        }
        if let pane = currentPane {
            pane.syncMachine()
        }
    }

    private func dropMachine(keepPausing: Bool = false, keepStarting: Bool = false) {
        generation += 1
        callbacks.token = generation
        if !keepStarting {
            starting = false
        }
        if !keepPausing {
            pausing = false
            finishPauseCompletions()
        }
        restoredNetRetryPolls = 0
        let running = machine
        machine = nil
        running?.delegate = nil
        if let path = diskURL?.path {
            GuestVsockRegistry.unregister(disk: path, vm: running)
        }
        if let existing = liveScreen {
            existing.capture = false
            existing.keyboard = false
            if existing.virtualMachine === running || existing.virtualMachine != nil {
                existing.virtualMachine = nil
            }
            clearResidualFrame(existing)
            existing.removeFromSuperview()
            liveScreen = nil
        }
        currentPane?.syncMachine()
    }

    private func fail(_ message: String) {
        error = message
        headline = "The virtual machine did not start."
        started = false
    }

    func applyResolvedAddress(_ resolved: GuestIP) {
        let cleaned = resolved.ip?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextIP = (cleaned?.isEmpty == false) ? cleaned : nil
        if ip != nextIP {
            ip = nextIP
        }
        if sshReady != resolved.sshReady {
            sshReady = resolved.sshReady
        }
        if resolved.sshReady {
            restoredNetRetryPolls = 0
            sshUnreadyPolls = 0
        } else {
            if nextIP != nil {
                sshUnreadyPolls = min(sshUnreadyPolls + 1, 5)
            } else {
                sshUnreadyPolls = 0
            }
            if restoredNetRetryPolls > 0 {
                restoredNetRetryPolls -= 1
                if restoredNetRetryPolls == 0 {
                    rebindNetworkAttachment(generation)
                }
            }
        }
        if ipTimer != nil, !stopped, !paused, !pausing {
            // Back off when an IP is known but SSH isn't authenticating yet so repeated
            // probes never trip or pin OpenSSH 9.8+ PerSourcePenalties on older VMs.
            let nextInterval: TimeInterval
            if resolved.sshReady {
                nextInterval = 10.0
            } else if nextIP == nil {
                nextInterval = 2.0
            } else {
                let schedule: [TimeInterval] = [3.0, 6.0, 12.0, 20.0, 30.0]
                nextInterval = schedule[min(max(sshUnreadyPolls - 1, 0), schedule.count - 1)]
            }
            scheduleIPTimer(interval: nextInterval)
        }
    }

    private func scheduleIPTimer(interval: TimeInterval) {
        if ipTimer != nil, ipTimerInterval == interval { return }
        ipTimer?.invalidate()
        ipTimerInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshIP()
        }
        RunLoop.main.add(timer, forMode: .common)
        ipTimer = timer
    }

    private func startIPMonitoring() {
        ipEpoch += 1
        ipProbeInFlight = false
        sshUnreadyPolls = 0
        scheduleIPTimer(interval: 2.0)
        refreshIP()
    }

    private func stopIPMonitoring(clear: Bool = true) {
        ipEpoch += 1
        ipProbeInFlight = false
        sshUnreadyPolls = 0
        ipTimer?.invalidate()
        ipTimer = nil
        ipTimerInterval = 0
        if clear {
            if ip != nil { ip = nil }
            if sshReady { sshReady = false }
        }
    }

    func refreshIP() {
        guard !stopped, !paused, !pausing, !ipProbeInFlight, let disk = diskURL else { return }
        ipProbeInFlight = true
        let token = ipEpoch
        let path = disk.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let resolved = GuestSSH.ip(beside: URL(fileURLWithPath: path))
            DispatchQueue.main.async {
                guard let self else { return }
                if token == self.ipEpoch {
                    self.ipProbeInFlight = false
                }
                guard token == self.ipEpoch, !self.stopped, !self.paused, !self.pausing else { return }
                self.applyResolvedAddress(resolved)
            }
        }
    }

    private func publishLibrary() {
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
    }
}

private func guestProposal(_ proposal: ProposedViewSize) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite && $0 > 1 ? $0 : nil } ?? Guest.cloneGuest.width
    let height = proposal.height.flatMap { $0.isFinite && $0 > 1 ? $0 : nil } ?? width / Guest.aspect
    return CGSize(width: width, height: height)
}

struct GuestView: NSViewRepresentable {
    @ObservedObject var slot: GuestSlot
    var capture: Bool
    var keyboard: Bool = false
    var preview: NSImage? = nil

    func makeNSView(context: Context) -> GuestPane {
        let pane = GuestPane()
        pane.bind(to: slot.session, preview: preview, capture: capture, keyboard: keyboard)
        return pane
    }

    func updateNSView(_ nsView: GuestPane, context: Context) {
        nsView.bind(to: slot.session, preview: preview, capture: capture, keyboard: keyboard)
    }

    static func dismantleNSView(_ nsView: GuestPane, coordinator: ()) {
        nsView.detach()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GuestPane, context: Context) -> CGSize? {
        guestProposal(proposal)
    }
}

final class GuestPane: NSView {
    private let fallbackScreen = InstallScreen()
    private weak var hostedScreen: InstallScreen?
    var screen: InstallScreen { hostedScreen ?? fallbackScreen }
    let still = NSImageView()
    weak var boundSession: GuestSession?
    private var desiredCapture = false
    private var desiredKeyboard = false
    private var windowObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        fallbackScreen.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fallbackScreen.setContentHuggingPriority(.defaultLow, for: .vertical)
        fallbackScreen.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fallbackScreen.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        fallbackScreen.wantsLayer = true
        fallbackScreen.isHidden = true
        fallbackScreen.alphaValue = 0
        fallbackScreen.translatesAutoresizingMaskIntoConstraints = true
        fallbackScreen.autoresizingMask = [.width, .height]
        still.imageScaling = .scaleProportionallyUpOrDown
        still.wantsLayer = true
        still.layer?.backgroundColor = NSColor.black.cgColor
        still.layer?.zPosition = 10
        still.isHidden = true
        addSubview(fallbackScreen)
        addSubview(still, positioned: .above, relativeTo: fallbackScreen)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        removeWindowObservers()
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    private func mountSessionScreen(_ session: GuestSession) -> InstallScreen {
        let target = session.screen
        if hostedScreen !== target {
            if let old = hostedScreen, old.superview === self {
                old.capture = false
                old.keyboard = false
                old.removeFromSuperview()
            }
            hostedScreen = target
        }
        if target.superview !== self {
            target.removeFromSuperview()
            // VZVirtualMachineView opts out of autoresizing; without constraints Auto Layout falls back to
            // `intrinsicContentSize` (the last drawn size), which shrinks the guest after an inspector/tab switch.
            target.translatesAutoresizingMaskIntoConstraints = true
            target.autoresizingMask = [.width, .height]
            addSubview(target, positioned: .below, relativeTo: still)
        }
        if bounds.width > 1, bounds.height > 1, target.frame != bounds {
            target.frame = bounds
        }
        return target
    }

    private func unmountHostedScreen() {
        if let hosted = hostedScreen, hosted.superview === self {
            hosted.capture = false
            hosted.keyboard = false
            hosted.isHidden = true
            hosted.alphaValue = 0
            hosted.removeFromSuperview()
        }
        hostedScreen = nil
    }

    /// Hides and unmounts the hosted `VZVirtualMachineView` from this pane WITHOUT clearing its `virtualMachine`,
    /// preserving `_VZFramebufferView` geometry and pointer state for re-mounting in another tab or window.
    func clearScreen() {
        if let hosted = hostedScreen, hosted.virtualMachine == nil || boundSession?.machine == nil {
            // No live VM behind this screen: drop any stale scanout so it can't flash on the next mount.
            clearResidualFrame(hosted)
        }
        unmountHostedScreen()
        clearResidualFrame(fallbackScreen)
        fallbackScreen.isHidden = true
        fallbackScreen.alphaValue = 0
        updateVisibility()
    }

    /// Releases `VZVirtualMachineView` ownership when another window/tab claims the same `GuestSession`,
    /// while keeping `boundSession` so becoming key again can seamlessly re-claim display and mouse input.
    func yieldScreen(for session: GuestSession) {
        guard boundSession === session else { return }
        session.captureLivePreview(from: hostedScreen)
        if session.activePane === self {
            session.activePane = nil
        }
        unmountHostedScreen()
        updateVisibility()
    }

    private func reclaimIfNeeded() {
        guard window != nil, let session = boundSession else { return }
        if let existing = session.activePane, existing !== self {
            if let existingWin = existing.window, existingWin.isKeyWindow, window?.isKeyWindow != true {
                clearScreen()
                return
            }
            existing.yieldScreen(for: session)
        }
        session.activePane = self
        let target = mountSessionScreen(session)
        target.capture = desiredCapture
        target.keyboard = desiredKeyboard
        syncMachine()
    }

    private func updateVisibility() {
        let hasPreview = still.image != nil
        still.isHidden = !hasPreview
        still.alphaValue = hasPreview ? 1 : 0
        still.layer?.zPosition = 10

        let isOwner = boundSession?.activePane === self
        let showLive = !hasPreview && isOwner && boundSession?.machine != nil && window != nil
        let activeScreen = screen
        activeScreen.isHidden = !showLive
        activeScreen.alphaValue = showLive ? 1 : 0
        activeScreen.layer?.isHidden = !showLive
        if activeScreen !== fallbackScreen {
            fallbackScreen.isHidden = true
            fallbackScreen.alphaValue = 0
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        guard let win = window else {
            if let current = boundSession, current.activePane === self {
                current.activePane = nil
            }
            clearScreen()
            return
        }
        windowObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                if let current = self.boundSession, current.activePane === self {
                    current.activePane = nil
                }
                self.clearScreen()
            }
        )
        windowObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.reclaimIfNeeded()
            }
        )
        reclaimIfNeeded()
        DispatchQueue.main.async { [weak self] in
            self?.syncMachine()
        }
    }

    func bind(
        to session: GuestSession,
        preview: NSImage?,
        capture: Bool,
        keyboard: Bool
    ) {
        desiredCapture = capture
        desiredKeyboard = keyboard
        if boundSession !== session {
            if let previous = boundSession {
                previous.captureLivePreview(from: hostedScreen)
                if previous.activePane === self {
                    previous.activePane = nil
                }
            }
            boundSession = session
            clearScreen()
        }
        if let existing = session.activePane, existing !== self {
            if let existingWin = existing.window, existingWin.isKeyWindow, window?.isKeyWindow != true {
                show(preview)
                clearScreen()
                return
            }
            existing.yieldScreen(for: session)
        }
        session.activePane = self
        let target = mountSessionScreen(session)
        if !capture && !keyboard {
            target.capture = false
            target.keyboard = false
        }
        show(preview)
        target.capture = capture
        target.keyboard = keyboard
        syncMachine()
    }

    func detach(from session: GuestSession? = nil) {
        guard session == nil || boundSession === session else { return }
        if let current = boundSession {
            current.captureLivePreview(from: hostedScreen)
            if current.activePane === self {
                current.activePane = nil
            }
        }
        boundSession = nil
        desiredCapture = false
        desiredKeyboard = false
        clearScreen()
        show(nil)
    }

    func syncMachine() {
        let frozen = still.image != nil && !still.isHidden
        guard window != nil, !frozen, let session = boundSession, let vm = session.machine else {
            if let hosted = hostedScreen, hosted.superview === self, frozen {
                hosted.capture = false
                hosted.keyboard = false
            }
            updateVisibility()
            return
        }
        guard session.activePane === self else {
            unmountHostedScreen()
            updateVisibility()
            return
        }
        let target = mountSessionScreen(session)
        guard bounds.width > 1, bounds.height > 1 else {
            updateVisibility()
            return
        }
        if target.frame != bounds {
            target.frame = bounds
        }
        updateVisibility()
        if target.virtualMachine !== vm {
            clearResidualFrame(target)
            target.virtualMachine = vm
        }
        target.capture = desiredCapture
        target.keyboard = desiredKeyboard
        target.needsLayout = true
        target.layoutSubtreeIfNeeded()
        if target.capture || target.keyboard {
            target.rearmCapture()
        }
    }

    func show(_ image: NSImage?) {
        if still.image !== image {
            still.image = image
        }
        if still.layer?.contents != nil {
            still.layer?.contents = nil
        }
        updateVisibility()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        let activeScreen = screen
        let hadZeroFrame = activeScreen.frame.width <= 1 || activeScreen.frame.height <= 1
        activeScreen.frame = bounds
        fallbackScreen.frame = bounds
        still.frame = bounds
        updateVisibility()
        if hadZeroFrame && bounds.width > 1 && bounds.height > 1 {
            syncMachine()
        }
    }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !screen.isHidden, screen.capture || screen.keyboard else { return nil }
        guard let hit = super.hitTest(point), hit === screen || hit.isDescendant(of: screen) else {
            return nil
        }
        return hit
    }
}

final class InstallScreen: VZVirtualMachineView {
    private var drawn = Guest.cloneGuest

    var capture = false {
        didSet {
            guard capture != oldValue else { return }
            applyCapture()
        }
    }

    var keyboard = false {
        didSet {
            guard keyboard != oldValue else { return }
            applyCapture()
        }
    }

    func snapshot() -> NSImage? {
        cachedPixels()
    }

    func cachedPixels() -> NSImage? {
        if let cg = viewCGImage(self) {
            let captured = ownedImage(cg, size: NSSize(width: cg.width, height: cg.height))
            if visiblePixels(captured) {
                return captured
            }
        }
        let rect = guestRect
        guard rect.width > 1, rect.height > 1, let rep = bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        cacheDisplay(in: rect, to: rep)
        guard let cg = rep.cgImage else { return nil }
        let cached = ownedImage(cg, size: rect.size)
        return visiblePixels(cached) ? cached : nil
    }

    override var intrinsicContentSize: NSSize { drawn }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width > 1, newSize.height > 1 {
            drawn = newSize
            super.setFrameSize(newSize)
        } else if drawn.width > 1 {
            super.setFrameSize(drawn)
        } else {
            super.setFrameSize(newSize)
        }
    }

    override var virtualMachine: VZVirtualMachine? {
        didSet {
            if virtualMachine != nil, capture || keyboard {
                applyCapture()
            } else if !capture {
                disarm()
            }
        }
    }

    func rearmCapture() {
        guard window != nil, !isHidden else { return }
        applyCapture()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        needsLayout = true
        applyCapture()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.needsLayout = true
            self.applyCapture()
        }
    }

    override func layout() {
        super.layout()
        if capture {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        } else {
            disarm()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if capture { super.mouseEntered(with: event) }
    }

    override func mouseExited(with event: NSEvent) {
        if capture { super.mouseExited(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        if capture, eventInGuest(event) { super.mouseMoved(with: event) }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {
        if capture { super.addTrackingArea(trackingArea) }
    }

    override func updateTrackingAreas() {
        if capture { super.updateTrackingAreas() } else { disarm() }
    }

    override func resetCursorRects() {
        if capture {
            super.resetCursorRects()
        } else {
            discardCursorRects()
            addCursorRect(bounds, cursor: .arrow)
        }
    }

    override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
        super.addCursorRect(rect, cursor: capture ? cursor : .arrow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard (capture || keyboard), guestRect.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override var acceptsFirstResponder: Bool { capture || keyboard }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        capture || keyboard
    }

    override func becomeFirstResponder() -> Bool {
        (capture || keyboard) && super.becomeFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        if capture || keyboard { window?.makeFirstResponder(self) }
        if capture { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) { if capture { super.mouseUp(with: event) } }
    override func mouseDragged(with event: NSEvent) { if capture { super.mouseDragged(with: event) } }
    override func rightMouseDown(with event: NSEvent) { if capture { super.rightMouseDown(with: event) } }

    override func scrollWheel(with event: NSEvent) {
        guard capture, eventInGuest(event) else {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) { if capture || keyboard { super.keyDown(with: event) } }
    override func keyUp(with event: NSEvent) { if capture || keyboard { super.keyUp(with: event) } }
    override func flagsChanged(with event: NSEvent) { if capture || keyboard { super.flagsChanged(with: event) } }

    private func applyCapture() {
        // Keep system/Command shortcuts (⌘T, ⌘W, ⌘1–⌘9, ⇧⌘], ⌥⌘→, ⌥⌘I, ⌘Tab) on the Mac host
        // while forwarding normal typing, Ctrl, and Alt keys into the Linux guest.
        capturesSystemKeys = false
        if capture {
            updateTrackingAreas()
            window?.acceptsMouseMovedEvents = true
            if !(window?.firstResponder is TerminalCanvasView) && !(window?.firstResponder is NSTextView) {
                window?.makeFirstResponder(self)
            }
        } else {
            disarm()
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            NSCursor.unhide()
            _ = CGAssociateMouseAndMouseCursorPosition(1)
        }
        window?.invalidateCursorRects(for: self)
    }

    private var guestRect: NSRect {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1 else { return bounds }
        let aspect = Guest.aspect
        if bounds.width / bounds.height > aspect {
            let width = bounds.height * aspect
            return NSRect(x: bounds.midX - width / 2, y: bounds.minY, width: width, height: bounds.height)
        }
        let height = bounds.width / aspect
        return NSRect(x: bounds.minX, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }

    private func eventInGuest(_ event: NSEvent) -> Bool {
        guestRect.contains(convert(event.locationInWindow, from: nil))
    }

    private func disarm() {
        trackingAreas.forEach(removeTrackingArea)
    }
}
