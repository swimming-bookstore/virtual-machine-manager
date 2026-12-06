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
    /// Dedicated guest window mode. When true, omits the scrollable Shell and Settings panes below the display.
    var windowed = false
    var onDelete: (() -> Void)? = nil
    var deleteDisabled = false
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var slot: GuestSlot
    @ObservedObject private var shellSlot: ShellSlot
    @State private var pointerInGuest = false
    @State private var viewport: CGSize = .zero
    @State private var shellExpanded = false
    @State private var copiedToolbarIP = false

    init(
        disk: String,
        windowed: Bool = false,
        slot: GuestSlot? = nil,
        shellSlot: ShellSlot? = nil,
        session: GuestSession? = nil,
        onDelete: (() -> Void)? = nil,
        deleteDisabled: Bool = false,
        onOpen: (() -> Void)? = nil
    ) {
        self.disk = disk
        self.windowed = windowed
        self.onDelete = onDelete
        self.deleteDisabled = deleteDisabled
        self.onOpen = onOpen
        if let slot {
            self.slot = slot
        } else {
            self.slot = GuestSlot(session ?? GuestSession(disk: disk))
        }
        if let shellSlot {
            self.shellSlot = shellSlot
        } else {
            self.shellSlot = ShellSlot(ShellSession(disk: disk))
        }
    }

    private var guest: GuestSession { slot.session }

    private var captureActive: Bool { !guest.stopped && !guest.paused && !guest.pausing }

    private var isGuestRunning: Bool { !guest.stopped && !guest.paused && !guest.pausing }

    var body: some View {
        Group {
            if windowed {
                guestStage
                    .toolbar { windowedToolbar }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            guestStage
                                .id("vm")
                                .frame(
                                    height: viewport.width > 1 && viewport.height > 1
                                        ? min(viewport.width / Guest.aspect, max(320, viewport.height - 44))
                                        : max(WindowMetrics.libraryMin.height - 52, Guest.cloneGuest.height)
                                )
                            MachineShellView(
                                disk: disk,
                                running: isGuestRunning,
                                paused: guest.paused || guest.pausing,
                                ip: guest.ip,
                                sshReady: guest.sshReady,
                                expanded: $shellExpanded,
                                slot: shellSlot,
                                onExpand: {
                                    withAnimation { proxy.scrollTo("shell", anchor: .top) }
                                }
                            )
                            .id("shell")
                            Divider()
                            MachineSettings(
                                disk: disk,
                                running: !guest.stopped,
                                paused: guest.paused || guest.pausing,
                                ip: isGuestRunning ? guest.ip : nil,
                                shellSlot: shellSlot
                            )
                            .id("settings")
                        }
                    }
                    .background {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { viewport = geo.size }
                                .onChange(of: geo.size) { _, size in viewport = size }
                        }
                    }
                    .scrollDisabled(captureActive && pointerInGuest)
                    .toolbar { libraryToolbar(proxy) }
                }
            }
        }
        .onAppear {
            guest.holdClone(disk)
        }
        .onChange(of: disk) { _, next in
            pointerInGuest = false
            copiedToolbarIP = false
            guest.holdClone(next)
        }
        .onChange(of: isGuestRunning) { _, running in
            if !running {
                shellSlot.session.stopForGuestHalt()
            }
        }
    }

    private var guestStage: some View {
        ZStack {
            screenBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
            if let error = guest.error {
                Text(error).font(.callout).foregroundStyle(.red).padding()
            }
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
            }
            if let onOpen {
                Button("Show window", action: onOpen)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var guestScreen: some View {
        GuestView(
            slot: slot,
            capture: captureActive,
            keyboard: captureActive,
            preview: guest.pausePreview,
            onPointerInGuest: { inside in
                DispatchQueue.main.async {
                    if pointerInGuest != inside {
                        pointerInGuest = inside
                    }
                }
            }
        )
        .background(.black)
    }

    @ToolbarContentBuilder
    private var windowedToolbar: some ToolbarContent {
        if isGuestRunning {
            ToolbarItemGroup(placement: .automatic) {
                if let ip = guest.ip, !ip.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ip, forType: .string)
                        copiedToolbarIP = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedToolbarIP = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                            Text(ip)
                                .font(.system(.callout, design: .monospaced))
                            Image(systemName: copiedToolbarIP ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(copiedToolbarIP ? .green : .secondary)
                        }
                    }
                    .help("Copy IP address")

                    Button {
                        GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: ip)
                    } label: {
                        Image(systemName: "apple.terminal")
                    }
                    .help("Open SSH session in Terminal.app")
                } else {
                    Text("Waiting for IP…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { guest.bootDisk(disk, pointer: true) } label: {
                Image(systemName: "play.fill")
            }
            .disabled(!guest.stopped || guest.pausing)
            .help("Start")
            Button { guest.pauseGuest() } label: {
                Image(systemName: "pause.fill")
            }
            .disabled(guest.stopped || guest.paused || guest.pausing)
            .help("Pause")
            Button { guest.halt() } label: {
                Image(systemName: "stop.fill")
            }
            .disabled(guest.stopped && !guest.paused && !guest.pausing)
            .help("Stop")
        }
    }

    @ToolbarContentBuilder
    private func libraryToolbar(_ scroll: ScrollViewProxy) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                withAnimation { scroll.scrollTo("vm", anchor: .top) }
            } label: {
                Image(systemName: "arrow.up.to.line")
            }
            .help("Scroll to top")
            Button {
                shellExpanded = true
                withAnimation { scroll.scrollTo("shell", anchor: .top) }
            } label: {
                Image(systemName: "apple.terminal")
            }
            .help("Shell")
            Button {
                withAnimation { scroll.scrollTo("settings", anchor: .top) }
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Settings")
            Button { onOpen?() } label: {
                Image(systemName: "rectangle.on.rectangle")
            }
            .disabled(onOpen == nil)
            .help("Open in a window")
            Button { guest.bootDisk(disk, pointer: true) } label: {
                Image(systemName: "play.fill")
            }
            .disabled(!guest.stopped || guest.pausing)
            .help("Start")
            Button { guest.pauseGuest() } label: {
                Image(systemName: "pause.fill")
            }
            .disabled(guest.stopped || guest.paused || guest.pausing)
            .help("Pause")
            Button { guest.halt() } label: {
                Image(systemName: "stop.fill")
            }
            .disabled(guest.stopped && !guest.paused && !guest.pausing)
            .help("Stop")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button { onDelete?() } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .tint(.red)
            .disabled(deleteDisabled || onDelete == nil)
            .help("Delete this virtual machine")
        }
    }
}

/// Hardware, storage, and SSH connectivity settings below the shell in the main library window.
private struct MachineSettings: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var ip: String? = nil
    @ObservedObject var shellSlot: ShellSlot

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
    @State private var macAddress: String?
    @State private var leasedIP: String?
    @State private var sshCommandText: String?
    @State private var copiedIP = false
    @State private var copiedSSH = false
    @State private var diskWatch = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var maxCPU: Int { max(1, VZVirtualMachineConfiguration.maximumAllowedCPUCount) }
    private var maxMemory: Int { max(1, Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024 * 1024))) }

    private var effectiveIP: String? {
        guard running && !paused else { return nil }
        if let ip, !ip.isEmpty { return ip }
        if let shellIP = shellSlot.session.ip, !shellIP.isEmpty { return shellIP }
        return leasedIP
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            settingsCard(title: "Settings") {
                VStack(alignment: .leading, spacing: 18) {
                    row(
                        icon: "cpu",
                        title: "CPU",
                        value: cpu,
                        range: 1...maxCPU,
                        unit: cpu == 1 ? "core" : "cores",
                        set: { cpu = $0 },
                        commit: store
                    )
                    Divider()
                    row(
                        icon: "memorychip",
                        title: "Memory",
                        value: memory,
                        range: 1...maxMemory,
                        unit: "GB",
                        set: { memory = $0 },
                        commit: store
                    )
                    Divider()
                    diskRow
                }
            }

            if let error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                .padding(.horizontal, 4)
            }

            settingsCard(title: "Details") {
                VStack(alignment: .leading, spacing: 14) {
                    infoRow(icon: "network", label: "IPv4 Address") {
                        if let ip = effectiveIP {
                            HStack(spacing: 8) {
                                Text(ip)
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                                Button(copiedIP ? "Copied" : "Copy") {
                                    copyToClipboard(ip)
                                    copiedIP = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedIP = false }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            Text(running && !paused ? "Waiting for DHCP lease…" : "Assigned when running")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    infoRow(icon: "personalhotspot", label: "MAC Address") {
                        Text(macAddress ?? "—")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Divider()

                    infoRow(icon: "terminal", label: "External SSH") {
                        if let ip = effectiveIP {
                            HStack(spacing: 8) {
                                Text("\(Guest.user)@\(ip)")
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Button(copiedSSH ? "Copied Command" : "Copy SSH Command") {
                                    let cmd = (ip == leasedIP ? sshCommandText : nil)
                                        ?? GuestSSH.commandString(beside: URL(fileURLWithPath: disk), ip: ip)
                                    copyToClipboard(cmd)
                                    copiedSSH = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedSSH = false }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            Text("Start virtual machine to copy ready-to-run ssh command")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    infoRow(icon: "folder", label: "Disk Image") {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: disk)])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(WindowMetrics.pagePad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background)
        .onAppear { load() }
        .onChange(of: disk) { _, _ in
            copiedIP = false
            copiedSSH = false
            load()
        }
        .onChange(of: running) { _, isRunning in
            if isRunning {
                settleReads = 0
                refreshEnds()
            } else {
                leasedIP = nil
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

    private var locked: Bool { running || paused }
    private var diskLower: Int { max(8, minDiskGB) }
    private var diskUpper: Int { max(diskLower, maxDiskGB) }

    private func settingsCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
            content()
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                )
        }
    }

    private func infoRow<Trailing: View>(
        icon: String,
        label: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(label)
                .font(.body)
            Spacer()
            trailing()
        }
    }

    private func copyToClipboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private var diskRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive")
                    .frame(width: 18)
                    .foregroundStyle(.secondary)
                Text("Storage")
                Spacer()
                TextField("GB", text: $typedGB)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 68)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .disabled(locked || resizing)
                    .focused($sizeField)
                    .onSubmit { commitTyped() }
                Text("GB").foregroundStyle(.secondary)
            }
            ClampedSlider(
                value: $sliderGB,
                trackRange: 0...Double(diskUpper),
                allowedRange: Double(diskLower)...Double(diskUpper),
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
                if diskLower > 0 && diskLower < diskUpper {
                    Text("\(diskLower)")
                }
                Text("\(diskUpper)")
            }
            .frame(maxWidth: .infinity)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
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
        icon: String,
        title: String,
        value: Int,
        range: ClosedRange<Int>,
        unit: String,
        set: @escaping (Int) -> Void,
        commit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .frame(width: 18)
                    .foregroundStyle(.secondary)
                Text(title)
                Spacer()
                Text("\(value) \(unit)")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { min(max(Double(value), Double(range.lowerBound)), Double(range.upperBound)) },
                    set: { set(Int($0.rounded())) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1,
                onEditingChanged: { editing in
                    if !editing { commit() }
                }
            )
            .disabled(locked)
            HStack {
                Text("\(range.lowerBound) \(range.lowerBound == 1 && unit == "cores" ? "core" : unit)")
                Spacer()
                Text("\(range.upperBound) \(unit)")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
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
                macAddress = status.mac
                leasedIP = status.ip
                sshCommandText = status.sshCommand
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
                macAddress = status.mac
                leasedIP = status.ip
                sshCommandText = status.sshCommand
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
        guard let gb = Int(digits), gb >= diskLower, gb <= diskUpper else {
            typedGB = "\(savedDiskGB)"
            error = "Type a size from \(diskLower) to \(diskUpper) GB."
            return
        }
        error = nil
        typedGB = "\(gb)"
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

/// Native macOS slider whose track spans `trackRange` (e.g. starting at 0) while preventing the knob from moving outside `allowedRange`.
private struct ClampedSlider: NSViewRepresentable {
    @Binding var value: Double
    let trackRange: ClosedRange<Double>
    let allowedRange: ClosedRange<Double>
    var onEditingChanged: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(
            value: clamped(value),
            minValue: trackRange.lowerBound,
            maxValue: max(trackRange.lowerBound, trackRange.upperBound),
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        slider.isContinuous = true
        slider.isEnabled = context.environment.isEnabled
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateNSView(_ nsView: NSSlider, context: Context) {
        context.coordinator.parent = self
        let maxTrack = max(trackRange.lowerBound, trackRange.upperBound)
        if nsView.minValue != trackRange.lowerBound {
            nsView.minValue = trackRange.lowerBound
        }
        if nsView.maxValue != maxTrack {
            nsView.maxValue = maxTrack
        }
        let target = clamped(value)
        if !context.coordinator.isDragging && nsView.doubleValue != target {
            nsView.doubleValue = target
        }
        nsView.isEnabled = context.environment.isEnabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSlider, context: Context) -> CGSize? {
        let fitting = nsView.fittingSize
        return CGSize(width: proposal.width ?? fitting.width, height: fitting.height)
    }

    private func clamped(_ raw: Double) -> Double {
        min(max(raw, allowedRange.lowerBound), allowedRange.upperBound)
    }

    final class Coordinator: NSObject {
        var parent: ClampedSlider
        var isDragging = false

        init(_ parent: ClampedSlider) {
            self.parent = parent
        }

        @objc func changed(_ sender: NSSlider) {
            let target = parent.clamped(sender.doubleValue)
            if sender.doubleValue != target {
                sender.doubleValue = target
            }
            switch NSApp.currentEvent?.type {
            case .leftMouseDown, .leftMouseDragged:
                if !isDragging {
                    isDragging = true
                    parent.onEditingChanged(true)
                }
                parent.value = target
            case .leftMouseUp:
                parent.value = target
                if isDragging {
                    isDragging = false
                    parent.onEditingChanged(false)
                }
            default:
                parent.value = target
            }
        }
    }
}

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
        let fraction = maximum > 0 ? min(max(Double(minimum) / Double(maximum), 0), 1) : 0
        let trackWidth = max(0, width - 2 * knobInset)
        let idealCenter = knobInset + CGFloat(fraction) * trackWidth
        let minCenter = minWidth / 2
        let maxCenter = width - maxWidth - minGap - minWidth / 2
        if minCenter <= maxCenter {
            return min(max(idealCenter, minCenter), maxCenter)
        }
        return width / 2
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
    var pixel: [UInt8] = [0, 0, 0, 0]
    return pixel.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
            data: raw.baseAddress,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return true
        }
        let stepX = max(cg.width / 8, 1)
        let stepY = max(cg.height / 8, 1)
        var y = 0
        while y < cg.height {
            var x = 0
            while x < cg.width {
                ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
                ctx.draw(cg, in: CGRect(x: -x, y: -y, width: cg.width, height: cg.height))
                if raw[3] > 8 { return true }
                x += stepX
            }
            y += stepY
        }
        return false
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
    /// Set immediately on Pause click until state saving completes or fails, preventing double-clicks.
    @Published private(set) var pausing = false
    @Published var pausePreview: NSImage?
    /// Resolved guest IPv4 address, polled independently of SSH while the machine is running.
    @Published private(set) var ip: String?
    /// Whether TCP port 22 on the guest is currently accepting connections.
    @Published private(set) var sshReady = false

    weak var activePane: GuestPane?
    var onStopOrPause: (() -> Void)?
    private let callbacks = MachineDelegate()
    private var generation = 0
    private(set) var machine: VZVirtualMachine?
    private var diskURL: URL?
    private var started = false
    private var loadedPreviewPath: String?
    private var ipTimer: Timer?
    private var ipTimerInterval: TimeInterval = 0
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
        let running = machine
        machine = nil
        running?.delegate = nil
        if let pane = activePane, pane.boundSession === self, pane.screen.virtualMachine === running {
            pane.screen.virtualMachine = nil
        }
        running?.stop { _ in }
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
        if started && (!stopped || pausing) { return }
        if paused, machine != nil, diskURL?.path == disk { return }
        stopIPMonitoring()
        diskURL = URL(fileURLWithPath: disk)
        started = true
        if pausing { pausing = false }
        if !stopped { stopped = true }
        if paused != isPaused { paused = isPaused }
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
        if started && (!stopped || pausing) { return }
        if paused, machine != nil, diskURL?.path == path { return }
        let target = URL(fileURLWithPath: path)
        let status = Worker.status(disk: target)
        syncIdleFromWorker(disk: path, paused: status.paused, previewPath: status.preview)
    }

    func bootDisk(_ path: String, pointer: Bool = true) {
        guard (!started || stopped), !pausing else { return }
        started = true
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
        headline = "Starting Debian."
        boot { try Guest.boot(disk: target, pointer: pointer) }
    }

    func pauseGuest() {
        guard !stopped, !paused, !pausing, let vm = machine, let disk = diskURL else { return }
        pausing = true
        stopIPMonitoring()
        onStopOrPause?()
        headline = "Pausing Debian."
        let token = generation
        let earlier = currentPane?.screen.snapshot()
        let failed: (String) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.pauseFailed(token, message) }
        }
        let pausedVM: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                let shot = [earlier, self.currentPane?.screen.cachedPixels()].compactMap { $0 }.first(where: visiblePixels)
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
        guard !stopped || paused || pausing else { return }
        let wasPausing = pausing
        stopped = true
        stopIPMonitoring()
        onStopOrPause?()
        headline = "Debian stopped. The guest disk is the installed system."
        let running = machine
        dropMachine()
        running?.stop { _ in }
        guard let disk = diskURL else {
            paused = false
            loadedPreviewPath = nil
            pausePreview = nil
            return
        }
        let drop = paused || wasPausing || GuestPause.isPaused(beside: disk)
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        if drop {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = Worker.clearPaused(disk: disk)
                DispatchQueue.main.async { self?.publishLibrary() }
            }
        }
    }

    func stop() {
        stopped = true
        pausing = false
        stopIPMonitoring()
        onStopOrPause?()
        let running = machine
        dropMachine()
        running?.stop { _ in }
    }

    fileprivate func stoppedFromDelegate(_ token: Int, message: String?) {
        guard token == generation, !stopped else { return }
        stopped = true
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        stopIPMonitoring()
        onStopOrPause?()
        dropMachine()
        if let message, error == nil {
            fail(message)
        } else {
            headline = "Debian stopped. The guest disk is the installed system."
        }
    }

    private func boot(_ make: () throws -> VZVirtualMachine) {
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
            stopped = true
            stopIPMonitoring()
            fail(error.localizedDescription)
        }
    }

    private func bootFinished(_ token: Int, message: String?) {
        guard token == generation, machine != nil else { return }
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

    private func restorePaused(pointer: Bool) {
        guard let disk = diskURL else { return }
        if !GuestPause.hasMachineID(beside: disk) {
            dropUnrestorablePause(disk, pointer: pointer)
            return
        }
        paused = true
        headline = "Resuming Debian."
        let vm: VZVirtualMachine
        do {
            vm = try Guest.boot(disk: disk, pointer: pointer)
        } catch {
            paused = true
            stopped = true
            stopIPMonitoring()
            fail(error.localizedDescription)
            headline = "Debian is paused."
            return
        }
        bind(vm)
        let token = generation
        let failed: (String) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.restoreFailed(token, message) }
        }
        let resumed: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async {
                self?.resumeFinished(token, disk: disk, restoredFromFile: true, message: message)
            }
        }
        vm.restoreMachineStateFrom(url: GuestPause.state(beside: disk)) { (error: Error?) in
            if let message = failureText(error) {
                failed(message)
                return
            }
            vm.resume { result in
                resumed(failureText(result))
            }
        }
    }

    private func dropUnrestorablePause(_ disk: URL, pointer: Bool) {
        paused = false
        loadedPreviewPath = nil
        pausePreview = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = Worker.clearPaused(disk: disk)
            DispatchQueue.main.async { self?.publishLibrary() }
        }
        headline = "Starting Debian."
        boot { try Guest.boot(disk: disk, pointer: pointer) }
    }

    private func restoreFailed(_ token: Int, _ message: String) {
        guard token == generation else { return }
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
                self.paused = false
                self.loadedPreviewPath = nil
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
    }

    private func writePause(_ token: Int, disk: URL, frame: NSImage?) {
        guard token == generation, let vm = machine else { return }
        let url = GuestPause.state(beside: disk)
        _ = try? FileManager.default.removeItem(at: url)
        let saved: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async { self?.pauseSaved(token, disk: disk, url: url, frame: frame, message: message) }
        }
        vm.saveMachineStateTo(url: url) { (error: Error?) in
            saved(failureText(error))
        }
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
            return
        }
        let shot = [frame, pausePreview, currentPane?.screen.cachedPixels()].compactMap { $0 }.first(where: visiblePixels)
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
                self.pausing = false
                if let err {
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
                        }
                    }
                } else {
                    self.pausing = false
                    self.paused = true
                    self.stopped = true
                    self.headline = "Debian is paused."
                    self.publishLibrary()
                }
            }
        }
    }

    private func bind(_ vm: VZVirtualMachine) {
        generation += 1
        callbacks.token = generation
        vm.delegate = callbacks
        machine = vm
        if let pane = currentPane {
            pane.screen.capture = false
            pane.screen.keyboard = false
            pane.syncMachine()
        }
    }

    private func dropMachine(keepPausing: Bool = false) {
        generation += 1
        callbacks.token = generation
        if !keepPausing {
            pausing = false
        }
        restoredNetRetryPolls = 0
        let running = machine
        machine = nil
        running?.delegate = nil
        if let pane = currentPane, pane.screen.virtualMachine === running {
            pane.screen.virtualMachine = nil
        }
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
        } else if restoredNetRetryPolls > 0 {
            restoredNetRetryPolls -= 1
            if restoredNetRetryPolls == 0 {
                rebindNetworkAttachment(generation)
            }
        }
        if ipTimer != nil, !stopped, !paused, !pausing {
            scheduleIPTimer(interval: resolved.sshReady ? 10.0 : 2.0)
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
        scheduleIPTimer(interval: 2.0)
        refreshIP()
    }

    private func stopIPMonitoring(clear: Bool = true) {
        ipEpoch += 1
        ipProbeInFlight = false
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
    var onPointerInGuest: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> GuestPane {
        let pane = GuestPane()
        pane.bind(
            to: slot.session,
            preview: preview,
            capture: capture,
            keyboard: keyboard,
            onPointerInGuest: onPointerInGuest
        )
        return pane
    }

    func updateNSView(_ nsView: GuestPane, context: Context) {
        nsView.bind(
            to: slot.session,
            preview: preview,
            capture: capture,
            keyboard: keyboard,
            onPointerInGuest: onPointerInGuest
        )
    }

    static func dismantleNSView(_ nsView: GuestPane, coordinator: ()) {
        nsView.detach()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GuestPane, context: Context) -> CGSize? {
        guestProposal(proposal)
    }
}

final class GuestPane: NSView {
    let screen = InstallScreen()
    let still = NSImageView()
    weak var boundSession: GuestSession?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        screen.setContentHuggingPriority(.defaultLow, for: .horizontal)
        screen.setContentHuggingPriority(.defaultLow, for: .vertical)
        screen.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        screen.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        screen.wantsLayer = true
        screen.isHidden = true
        screen.alphaValue = 0
        still.imageScaling = .scaleProportionallyUpOrDown
        still.wantsLayer = true
        still.layer?.backgroundColor = NSColor.black.cgColor
        still.layer?.zPosition = 10
        still.isHidden = true
        addSubview(screen)
        addSubview(still, positioned: .above, relativeTo: screen)
    }

    required init?(coder: NSCoder) { nil }

    /// Clears `virtualMachine` and wipes any cached `IOSurface`/`CGImage` contents left on `VZVirtualMachineView` sublayers.
    func clearScreen() {
        if screen.virtualMachine != nil {
            screen.virtualMachine = nil
        }
        clearResidualFrame(screen)
        updateVisibility()
    }

    private func updateVisibility() {
        let hasPreview = still.image != nil
        still.isHidden = !hasPreview
        still.alphaValue = hasPreview ? 1 : 0
        still.layer?.zPosition = 10

        let showLive = !hasPreview && boundSession?.machine != nil && window != nil
        screen.isHidden = !showLive
        screen.alphaValue = showLive ? 1 : 0
        screen.layer?.isHidden = !showLive
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            clearScreen()
            return
        }
        syncMachine()
        DispatchQueue.main.async { [weak self] in
            self?.syncMachine()
        }
    }

    func bind(
        to session: GuestSession,
        preview: NSImage?,
        capture: Bool,
        keyboard: Bool,
        onPointerInGuest: ((Bool) -> Void)?
    ) {
        if boundSession !== session {
            if let previous = boundSession, previous.activePane === self {
                previous.activePane = nil
            }
            boundSession = session
            clearScreen()
        }
        session.activePane = self
        screen.onPointerInGuest = onPointerInGuest
        screen.capture = capture
        screen.keyboard = keyboard
        show(preview)
        syncMachine()
    }

    func detach(from session: GuestSession? = nil) {
        guard session == nil || boundSession === session else { return }
        if let current = boundSession, current.activePane === self {
            current.activePane = nil
        }
        boundSession = nil
        screen.capture = false
        screen.keyboard = false
        clearScreen()
        show(nil)
    }

    func syncMachine() {
        let frozen = still.image != nil && !still.isHidden
        guard window != nil, !frozen, let vm = boundSession?.machine else {
            clearScreen()
            return
        }
        if screen.virtualMachine !== vm {
            clearResidualFrame(screen)
            screen.virtualMachine = vm
        }
        updateVisibility()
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
        screen.frame = bounds
        still.frame = bounds
        updateVisibility()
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
    private var leftWindow = false
    private var pointerWatch: Any?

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

    var onPointerInGuest: ((Bool) -> Void)?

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

    deinit {
        if let pointerWatch {
            NSEvent.removeMonitor(pointerWatch)
        }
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
        didSet { if !capture { disarm() } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            leftWindow = true
            releaseScroll()
            stopWatchingPointer()
            return
        }
        applyCapture()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.applyCapture()
        }
        guard leftWindow, let running = virtualMachine else { return }
        leftWindow = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.virtualMachine = nil
            self.virtualMachine = running
        }
    }

    override func layout() {
        super.layout()
        if capture {
            window?.invalidateCursorRects(for: self)
            followPointer(nil)
        } else {
            disarm()
            releaseScroll()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard capture else { return }
        followPointer(event)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        releaseScroll()
        if capture { super.mouseExited(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        guard capture else { return }
        followPointer(event)
        if eventInGuest(event) { super.mouseMoved(with: event) }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {
        if capture { super.addTrackingArea(trackingArea) }
    }

    override func updateTrackingAreas() {
        if capture {
            super.updateTrackingAreas()
        } else {
            disarm()
        }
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

    override func becomeFirstResponder() -> Bool {
        (capture || keyboard) && super.becomeFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        if capture || keyboard {
            window?.makeFirstResponder(self)
        }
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

    override func keyDown(with event: NSEvent) {
        if capture || keyboard { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if capture || keyboard { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        if capture || keyboard { super.flagsChanged(with: event) }
    }

    private func applyCapture() {
        capturesSystemKeys = (capture || keyboard) && !(window?.firstResponder is TerminalCanvasView)
        if capture {
            updateTrackingAreas()
            window?.acceptsMouseMovedEvents = true
            watchPointer()
            if !(window?.firstResponder is TerminalCanvasView) && !(window?.firstResponder is NSTextView) {
                window?.makeFirstResponder(self)
            }
            followPointer(nil)
        } else {
            disarm()
            releaseScroll()
            stopWatchingPointer()
            if window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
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

    private func followPointer(_ event: NSEvent?) {
        guard capture else {
            releaseScroll()
            return
        }
        holdScroll(event.map { eventInGuest($0) } ?? pointerInside)
    }

    private var pointerInside: Bool {
        guard let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return guestRect.contains(point)
    }

    private func eventInGuest(_ event: NSEvent) -> Bool {
        guestRect.contains(convert(event.locationInWindow, from: nil))
    }

    private func watchPointer() {
        guard pointerWatch == nil else { return }
        pointerWatch = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        ) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.followPointer(event)
            return event
        }
    }

    private func stopWatchingPointer() {
        if let pointerWatch {
            NSEvent.removeMonitor(pointerWatch)
            self.pointerWatch = nil
        }
    }

    private var holdingScroll = false

    private func holdScroll(_ hold: Bool) {
        guard let scroll = enclosingScrollView else {
            if holdingScroll {
                holdingScroll = false
                onPointerInGuest?(false)
            }
            return
        }
        guard hold != holdingScroll else { return }
        holdingScroll = hold
        onPointerInGuest?(hold)
        scroll.verticalScrollElasticity = hold ? .none : .automatic
        scroll.horizontalScrollElasticity = hold ? .none : .automatic
        var views: [NSView] = [scroll, scroll.contentView]
        if let content = scroll.documentView { views.append(content) }
        for view in views {
            for recognizer in view.gestureRecognizers {
                recognizer.isEnabled = !hold
            }
        }
    }

    private func releaseScroll() {
        holdScroll(false)
    }

    private func disarm() {
        trackingAreas.forEach(removeTrackingArea)
    }
}
