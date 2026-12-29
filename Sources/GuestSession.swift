import SwiftUI
import Combine
import AppKit
import CoreGraphics
import CoreImage
import IOSurface
import Virtualization
import Darwin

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
        let (totalBytes, byteOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        if width > 1,
           height > 1,
           bytesPerElement == 4,
           bytesPerRow >= width * 4,
           !byteOverflow,
           totalBytes > 0,
           IOSurfaceGetAllocSize(surface) >= totalBytes,
           let bitmapInfo {
            let baseAddr = IOSurfaceGetBaseAddress(surface)
            let copy = Data(bytes: baseAddr, count: totalBytes)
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
    private var shareObservers: [NSObjectProtocol] = []
    private struct ActivePortTunnel {
        let guestPort: Int
        let ip: String
        let process: Process
        let stderrSource: DispatchSourceRead?
    }
    private var portTunnels: [Int: ActivePortTunnel] = [:]
    private var liveCheckpointInFlight = false
    private var shareSyncInFlight = false
    private var shareSyncPending = false
    private var configuredMemoryBytes: UInt64 = 0
    private(set) var memoryBalloonEnabled = true
    private(set) var appliedBalloonTargetBytes: UInt64 = 0
    private var runningActivity: NSObjectProtocol?
    var hasRunningActivity: Bool { runningActivity != nil }

    init(paused: Bool = false) {
        self.paused = paused
        self.headline = paused
            ? "Debian is paused."
            : "Debian is stopped. The guest disk is the installed system."
        callbacks.session = self
        installShareObservers()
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
        installShareObservers()
    }

    convenience init(disk: String) {
        let url = URL(fileURLWithPath: disk)
        let isPaused = GuestPause.isPaused(beside: url)
        let preview = isPaused ? GuestPause.previewPath(beside: url) : nil
        self.init(disk: disk, paused: isPaused, previewPath: preview)
    }

    deinit {
        for obs in shareObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        shareObservers.removeAll()
        stopAllPortForwards()
        ipTimer?.invalidate()
        finishPauseCompletions()
        endRunningActivity()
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

    /// Hot-reload `VZMultipleDirectoryShare` on the running `VZVirtualMachine` (`0 ms`, zero reboot).
    @discardableResult
    func reloadLiveShares() -> Bool {
        guard let vm = machine, let url = diskURL else { return false }
        for dev in vm.directorySharingDevices {
            if let virtio = dev as? VZVirtioFileSystemDevice, virtio.tag == Guest.liveSharesTag {
                virtio.share = Guest.makeMultipleDirectoryShare(for: url)
                return true
            }
        }
        return false
    }

    private func installShareObservers() {
        let center = NotificationCenter.default
        let handleSync: (String?) -> Void = { [weak self] targetDisk in
            guard let self, let url = self.diskURL else { return }
            if let targetDisk, !targetDisk.isEmpty, targetDisk != url.path {
                return
            }
            let attached = self.reloadLiveShares()
            if attached, !self.stopped, !self.paused, self.sshReady {
                self.scheduleLiveShareSync(url: url)
            }
        }
        let sObs = center.addObserver(forName: .vmmSharesChanged, object: nil, queue: .main) { note in
            handleSync(note.object as? String)
        }
        let portObs = center.addObserver(forName: .vmmPortsChanged, object: nil, queue: .main) { [weak self] note in
            guard let self, let url = self.diskURL else { return }
            if let targetDisk = note.object as? String, !targetDisk.isEmpty, targetDisk != url.path {
                return
            }
            self.reconcilePortForwards()
        }
        let pObs = center.addObserver(forName: .vmmPluginsChanged, object: nil, queue: .main) { [weak self] _ in
            handleSync(nil)
            self?.reconcilePortForwards()
        }
        let bObs = center.addObserver(forName: .vmmMemoryBalloonChanged, object: nil, queue: .main) { [weak self] note in
            guard let self, let url = self.diskURL else { return }
            if let targetDisk = note.object as? String, !targetDisk.isEmpty, targetDisk != url.path {
                return
            }
            let explicit = note.userInfo?["enabled"] as? Bool
            self.reloadMemoryBalloonSetting(enabled: explicit)
        }
        let mObs = center.addObserver(forName: .vmmHostMemoryPressureChanged, object: nil, queue: .main) { [weak self] _ in
            self?.reconcileMemoryBalloon()
        }
        shareObservers = [sObs, portObs, pObs, bObs, mObs]
    }

    private func scheduleLiveShareSync(url: URL) {
        guard !stopped, !paused, sshReady else { return }
        if shareSyncInFlight {
            shareSyncPending = true
            return
        }
        shareSyncInFlight = true
        shareSyncPending = false
        let currentIP = ip
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = Worker.syncLiveShares(disk: url, ip: currentIP)
            DispatchQueue.main.async {
                guard let self else { return }
                self.shareSyncInFlight = false
                if self.shareSyncPending, let latestURL = self.diskURL {
                    self.shareSyncPending = false
                    self.scheduleLiveShareSync(url: latestURL)
                }
            }
        }
    }

    /// Reloads the per-VM `Memory Balloon` toggle from disk (or an explicit value) and immediately
    /// updates `VZVirtioTraditionalMemoryBalloonDevice.targetVirtualMachineMemorySize` on a live VM.
    func reloadMemoryBalloonSetting(enabled override: Bool? = nil) {
        if let override {
            memoryBalloonEnabled = override
        } else if let url = diskURL {
            memoryBalloonEnabled = Worker.isMemoryBalloonEnabled(disk: url)
        } else {
            memoryBalloonEnabled = true
        }
        reconcileMemoryBalloon()
    }

    /// Reconciles the running VM's VirtIO memory balloon target with host memory pressure and the per-VM toggle.
    /// When `Memory Balloon` is Off or host pressure is `.normal`, deflates the balloon back to 100% of configured RAM.
    @discardableResult
    func reconcileMemoryBalloon(pressure overridePressure: GuestMemoryPressureLevel? = nil) -> UInt64 {
        guard !stopped, !paused, !pausing,
              let vm = machine,
              configuredMemoryBytes > 0,
              let balloon = vm.memoryBalloonDevices.compactMap({ $0 as? VZVirtioTraditionalMemoryBalloonDevice }).first else {
            return appliedBalloonTargetBytes
        }
        let target = GuestMemoryBalloon.targetMemorySize(
            configuredBytes: configuredMemoryBytes,
            enabled: memoryBalloonEnabled,
            pressure: overridePressure ?? HostMemoryPressureMonitor.shared.level
        )
        if balloon.targetVirtualMachineMemorySize != target {
            balloon.targetVirtualMachineMemorySize = target
        }
        appliedBalloonTargetBytes = target
        return target
    }

    /// Reconciles live background `/usr/bin/ssh -N -L 127.0.0.1:<hostPort>:127.0.0.1:<guestPort>` tunnels with `ports.json`.
    /// Returns an error message when one or more requested Mac ports are already in use on the host.
    @discardableResult
    func reconcilePortForwards() -> String? {
        guard !stopped, !paused, !pausing, !starting, !stopping,
              sshReady,
              let url = diskURL else {
            stopAllPortForwards()
            return nil
        }
        let hasVsock = GuestVsockRegistry.socketDevice(for: url.path) != nil
        let trimmedIP = ip?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tunnelIdentity = hasVsock ? "vsock" : trimmedIP
        let sshTargetIP = hasVsock ? "127.0.0.1" : trimmedIP
        guard !sshTargetIP.isEmpty else {
            stopAllPortForwards()
            return nil
        }
        let desired = Worker.ports(disk: url, activeOnly: true)
        var wantedByHost: [Int: PortForwardItem] = [:]
        for item in desired {
            wantedByHost[item.hostPort] = item
        }

        // Prune exited, removed, or reconfigured tunnels before probing/rebinding host ports.
        for (hostPort, active) in Array(portTunnels) {
            let keep = active.process.isRunning
                && active.ip == tunnelIdentity
                && wantedByHost[hostPort]?.guestPort == active.guestPort
            if !keep {
                active.stderrSource?.cancel()
                Self.terminatePortTunnelProcess(active.process)
                portTunnels.removeValue(forKey: hostPort)
            }
        }

        var conflictingHostPorts: Set<Int> = []
        var firstConflictError: String? = nil

        // Spawn missing active tunnels after verifying the Mac host port is free across IPv4/IPv6 loopback & wildcard.
        for item in desired where portTunnels[item.hostPort] == nil {
            if let conflict = Worker.checkHostPortAvailable(item.hostPort) {
                conflictingHostPorts.insert(item.hostPort)
                if firstConflictError == nil {
                    firstConflictError = conflict
                }
                continue
            }
            guard let argv = Worker.sshTunnelArgv(
                disk: url,
                ip: sshTargetIP,
                hostPort: item.hostPort,
                guestPort: item.guestPort
            ) else { continue }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = argv
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            proc.standardError = errPipe
            guard (try? proc.run()) != nil else { continue }
            try? errPipe.fileHandleForWriting.close()
            let readFD = Darwin.dup(errPipe.fileHandleForReading.fileDescriptor)
            try? errPipe.fileHandleForReading.close()

            let hostPort = item.hostPort
            var stderrSource: DispatchSourceRead?
            if readFD >= 0 {
                let fl = Darwin.fcntl(readFD, F_GETFL, 0)
                if fl >= 0 { _ = Darwin.fcntl(readFD, F_SETFL, fl | O_NONBLOCK) }
                _ = Darwin.fcntl(readFD, F_SETFD, FD_CLOEXEC)
                let src = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: .main)
                var captured = Data()
                var done = false
                src.setEventHandler { [weak self] in
                    guard !done else { return }
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = Darwin.read(readFD, &buf, buf.count)
                        if n > 0 {
                            let room = 2048 - captured.count
                            if room > 0 {
                                captured.append(buf, count: min(n, room))
                            }
                        } else if n == 0 {
                            done = true
                            src.cancel()
                            let stderrText = String(data: captured, encoding: .utf8) ?? ""
                            guard Self.isLocalForwardBindFailure(stderrText),
                                  let self,
                                  let currentURL = self.diskURL,
                                  currentURL == url,
                                  self.portTunnels[hostPort]?.process === proc else {
                                return
                            }
                            self.portTunnels.removeValue(forKey: hostPort)
                            self.disableConflictingPortForwards([hostPort], for: currentURL)
                            return
                        } else {
                            if errno == EINTR { continue }
                            if errno == EAGAIN || errno == EWOULDBLOCK { break }
                            done = true
                            src.cancel()
                            return
                        }
                    }
                }
                src.setCancelHandler {
                    _ = Darwin.close(readFD)
                }
                stderrSource = src
            }
            portTunnels[hostPort] = ActivePortTunnel(
                guestPort: item.guestPort,
                ip: tunnelIdentity,
                process: proc,
                stderrSource: stderrSource
            )
            stderrSource?.resume()
        }

        if !conflictingHostPorts.isEmpty {
            disableConflictingPortForwards(conflictingHostPorts, for: url)
        }
        return firstConflictError
    }

    private static func isLocalForwardBindFailure(_ stderrText: String) -> Bool {
        let lower = stderrText.lowercased()
        return lower.contains("address already in use")
            || lower.contains("cannot listen to port")
            || lower.contains("could not request local forwarding")
    }

    private static func terminatePortTunnelProcess(_ process: Process) {
        guard process.isRunning else { return }
        process.terminationHandler = nil
        process.terminate()
        for _ in 0..<30 where process.isRunning {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private func disableConflictingPortForwards(_ hostPorts: Set<Int>, for url: URL) {
        guard !hostPorts.isEmpty else { return }
        var rules = Worker.ports(disk: url, activeOnly: false)
        var changed = false
        for idx in rules.indices where hostPorts.contains(rules[idx].hostPort) && rules[idx].enabled {
            rules[idx].enabled = false
            changed = true
        }
        guard changed else { return }
        _ = Worker.savePorts(disk: url, items: rules, checkHost: false)
        NotificationCenter.default.post(name: .vmmPortsChanged, object: url.path)
    }

    private func stopAllPortForwards() {
        guard !portTunnels.isEmpty else { return }
        for (_, active) in portTunnels {
            active.stderrSource?.cancel()
            if active.process.isRunning {
                active.process.terminate()
            }
        }
        portTunnels.removeAll()
    }

    /// Momentarily freezes a running `VZVirtualMachine` and writes its RAM/device state + preview PNG to Rust's staging paths
    /// without tearing down `GuestSession`, `Terminal` PTYs, or port forwards.
    func freezeForLiveCheckpoint(
        stateURL: URL,
        previewURL: URL,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        guard !stopped, !paused, !pausing, !starting, !stopping, !liveCheckpointInFlight, let vm = machine else {
            completion(.failure(CocoaError(
                .fileWriteUnknown,
                userInfo: [NSLocalizedDescriptionKey: "Virtual machine is busy or not running."]
            )))
            return
        }
        liveCheckpointInFlight = true
        let token = generation
        let shot = [currentPane?.screen.snapshot(), currentPane?.screen.cachedPixels(), liveScreen?.cachedPixels(), livePreview]
            .compactMap { $0 }
            .first(where: visiblePixels)
        if let data = shot.flatMap(pngData) {
            try? data.write(to: previewURL, options: .atomic)
        }
        vm.pause { [weak self, weak vm] result in
            DispatchQueue.main.async {
                guard let self, let vm, token == self.generation, self.machine === vm else {
                    self?.liveCheckpointInFlight = false
                    completion(.failure(CocoaError(
                        .fileWriteUnknown,
                        userInfo: [NSLocalizedDescriptionKey: "Virtual machine state changed during checkpoint."]
                    )))
                    return
                }
                if let msg = failureText(result) {
                    self.liveCheckpointInFlight = false
                    completion(.failure(CocoaError(
                        .fileWriteUnknown,
                        userInfo: [NSLocalizedDescriptionKey: msg]
                    )))
                    return
                }
                #if arch(arm64)
                _ = try? FileManager.default.removeItem(at: stateURL)
                vm.saveMachineStateTo(url: stateURL) { [weak self, weak vm] error in
                    DispatchQueue.main.async {
                        guard let self, let vm, token == self.generation, self.machine === vm else {
                            self?.liveCheckpointInFlight = false
                            completion(.failure(CocoaError(
                                .fileWriteUnknown,
                                userInfo: [NSLocalizedDescriptionKey: "Virtual machine stopped during checkpoint."]
                            )))
                            return
                        }
                        if let error {
                            vm.resume { _ in }
                            self.liveCheckpointInFlight = false
                            completion(.failure(error))
                            return
                        }
                        completion(.success(true))
                    }
                }
                #else
                completion(.success(false))
                #endif
            }
        }
    }

    /// Resumes `VZVirtualMachine` immediately after Rust completes its ~10ms APFS `clonefile(2)` checkpoint assembly.
    func thawAfterLiveCheckpoint(completion: @escaping (String?) -> Void) {
        guard liveCheckpointInFlight, let vm = machine else {
            liveCheckpointInFlight = false
            completion(nil)
            return
        }
        let token = generation
        vm.resume { [weak self] result in
            DispatchQueue.main.async {
                if let self, token == self.generation {
                    self.liveCheckpointInFlight = false
                }
                completion(failureText(result))
            }
        }
    }

    /// Cleanly stops/detaches any live or warm-paused `VZVirtualMachine` handle before `checkpoint::restore` swaps `disk.img`.
    func prepareForCheckpointRestore(completion: (() -> Void)? = nil) {
        guard !starting, !pausing, !stopping else {
            completion?()
            return
        }
        liveCheckpointInFlight = false
        stopped = true
        paused = false
        stopIPMonitoring()
        onStopOrPause?(false)
        let lingering = machine
        dropMachine()
        loadedPreviewPath = nil
        pausePreview = nil
        livePreview = nil
        currentPane?.show(nil)
        if let lingering {
            lingering.stop { _ in
                DispatchQueue.main.async {
                    completion?()
                }
            }
        } else {
            completion?()
        }
    }

    /// Reloads paused/stopped disk & preview metadata after an in-place checkpoint rollback.
    func reloadAfterCheckpointRestore() {
        guard let url = diskURL, stopped, !starting, !pausing, !stopping else { return }
        let isPaused = GuestPause.isPaused(beside: url)
        let preview = isPaused ? GuestPause.previewPath(beside: url) : nil
        syncIdleFromWorker(disk: url.path, paused: isPaused, previewPath: preview)
        currentPane?.show(pausePreview)
        publishLibrary()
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
            let previousPath = diskURL?.path
            diskURL = next
            if loadedPreviewPath != nil {
                loadedPreviewPath = GuestPause.preview(beside: next).path
            }
            if let vm = machine {
                if let previousPath {
                    GuestVsockRegistry.unregister(disk: previousPath, vm: vm)
                }
                GuestVsockRegistry.register(disk: next.path, vm: vm)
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
        let isPaused = GuestPause.isPaused(beside: target)
        let preview = isPaused ? GuestPause.previewPath(beside: target) : nil
        syncIdleFromWorker(disk: path, paused: isPaused, previewPath: preview)
    }

    /// Non-blocking variant for tab switches: keeps cached state immediately and refreshes disk metadata off the main thread.
    func holdCloneAsync(_ path: String) {
        if started && (!stopped || pausing || starting || stopping) { return }
        if paused, machine != nil, diskURL?.path == path { return }
        let token = generation
        let expectedStopped = stopped
        let expectedPaused = paused
        let target = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = Worker.status(disk: target)
            DispatchQueue.main.async {
                guard let self,
                      token == self.generation,
                      self.stopped == expectedStopped,
                      self.paused == expectedPaused else { return }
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
        reconcileMemoryBalloon()
        startIPMonitoring()
    }

    private func resumePaused(_ vm: VZVirtualMachine, disk: URL) {
        beginRunningActivity()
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
            screen.fallbackHostCursor = true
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
                self.reconcileMemoryBalloon()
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
                    self.endRunningActivity()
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

    /// Holds a macOS `.userInitiated` activity assertion while a VM is actively running so
    /// App Nap / RunningBoard never demotes the hypervisor coalition or prioritizes swapping out
    /// active guest RAM when `virtual-machine-manager.app` is in the background.
    func beginRunningActivity() {
        guard runningActivity == nil else { return }
        runningActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated,
            reason: "Running Debian virtual machine"
        )
        HostMemoryPressureMonitor.shared.retainActiveVM()
    }

    func endRunningActivity() {
        guard let token = runningActivity else { return }
        runningActivity = nil
        ProcessInfo.processInfo.endActivity(token)
        HostMemoryPressureMonitor.shared.releaseActiveVM()
    }

    private func bind(_ vm: VZVirtualMachine) {
        beginRunningActivity()
        generation += 1
        callbacks.token = generation
        vm.delegate = callbacks
        machine = vm
        if let url = diskURL {
            memoryBalloonEnabled = Worker.isMemoryBalloonEnabled(disk: url)
        } else {
            memoryBalloonEnabled = true
        }
        if let balloon = vm.memoryBalloonDevices.compactMap({ $0 as? VZVirtioTraditionalMemoryBalloonDevice }).first {
            configuredMemoryBytes = balloon.targetVirtualMachineMemorySize
            appliedBalloonTargetBytes = configuredMemoryBytes
        } else {
            configuredMemoryBytes = 0
            appliedBalloonTargetBytes = 0
        }
        if let path = diskURL?.path {
            GuestVsockRegistry.register(disk: path, vm: vm)
        }
        let view = screen
        view.capture = false
        view.keyboard = false
        view.fallbackHostCursor = false
        if let pane = currentPane {
            pane.prepareScreenForBind(self)
        }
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
        configuredMemoryBytes = 0
        appliedBalloonTargetBytes = 0
        endRunningActivity()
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
                nextInterval = 30.0
            } else if nextIP == nil {
                nextInterval = 2.0
            } else {
                let schedule: [TimeInterval] = [3.0, 6.0, 12.0, 20.0, 30.0]
                nextInterval = schedule[min(max(sshUnreadyPolls - 1, 0), schedule.count - 1)]
            }
            scheduleIPTimer(interval: nextInterval)
        }
        reconcilePortForwards()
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
        stopAllPortForwards()
        if clear {
            if ip != nil { ip = nil }
            if sshReady { sshReady = false }
        }
    }

    func refreshIP() {
        guard !stopped, !paused, !pausing, !liveCheckpointInFlight, !ipProbeInFlight, let disk = diskURL else { return }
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

    /// Mounts `session.screen` behind `still` with real non-zero bounds and a live `NSWindow`
    /// before `virtualMachine` is bound or `restoreMachineStateFrom` runs, so `_VZFramebufferView`
    /// initializes with valid window and display geometry during state restoration.
    func prepareScreenForBind(_ session: GuestSession) {
        guard window != nil, boundSession === session, session.activePane === self else { return }
        let target = mountSessionScreen(session)
        target.capture = false
        target.keyboard = false
        if bounds.width > 1, bounds.height > 1, target.frame != bounds {
            target.frame = bounds
        }
        updateVisibility()
        target.needsLayout = true
        target.layoutSubtreeIfNeeded()
    }

    private func updateVisibility() {
        let hasPreview = still.image != nil
        still.isHidden = !hasPreview
        still.alphaValue = hasPreview ? 1 : 0
        still.layer?.zPosition = 10

        let isOwner = boundSession?.activePane === self
        let hasLiveVM = boundSession?.machine != nil
        // Keep the live VZVirtualMachineView unhidden behind the opaque pause still while a VM is
        // actively restoring so `_VZFramebufferView` receives display & cursor updates on restore.
        let showLive = isOwner && hasLiveVM && window != nil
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

    /// Keeps the macOS host arrow cursor visible after `restoreMachineStateFrom`, working around a
    /// macOS Virtualization.framework bug where `VZVirtioGraphicsDevice` drops its hardware cursor
    /// plane across state restoration while `VZVirtualMachineView` still hides the host cursor.
    var fallbackHostCursor = false {
        didSet {
            guard fallbackHostCursor != oldValue else { return }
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
            invalidateAllCursorRects()
        } else {
            disarm()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if capture {
            super.mouseEntered(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if capture { super.mouseExited(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        if capture, eventInGuest(event) {
            super.mouseMoved(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if capture && !fallbackHostCursor {
            super.cursorUpdate(with: event)
        } else {
            restoreVisibleHostCursor()
        }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {
        if capture { super.addTrackingArea(trackingArea) }
    }

    override func updateTrackingAreas() {
        if capture { super.updateTrackingAreas() } else { disarm() }
    }

    override func resetCursorRects() {
        if capture && !fallbackHostCursor {
            super.resetCursorRects()
        } else {
            discardCursorRects()
            for subview in subviews {
                subview.discardCursorRects()
            }
            addCursorRect(bounds, cursor: .arrow)
        }
    }

    override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
        super.addCursorRect(rect, cursor: (capture && !fallbackHostCursor) ? cursor : .arrow)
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
        if capture {
            super.mouseDown(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if capture {
            super.mouseUp(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if capture {
            super.mouseDragged(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if capture {
            super.rightMouseDown(with: event)
            if fallbackHostCursor { restoreVisibleHostCursor() }
        }
    }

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
            if fallbackHostCursor {
                for subview in subviews {
                    subview.discardCursorRects()
                }
                restoreVisibleHostCursor()
            }
        } else {
            disarm()
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            NSCursor.unhide()
            _ = CGAssociateMouseAndMouseCursorPosition(1)
        }
        invalidateAllCursorRects()
    }

    private func restoreVisibleHostCursor() {
        NSCursor.unhide()
        NSCursor.arrow.set()
    }

    private func invalidateAllCursorRects() {
        guard let window else { return }
        window.invalidateCursorRects(for: self)
        for subview in subviews {
            window.invalidateCursorRects(for: subview)
        }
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
