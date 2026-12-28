import Foundation
import AppKit
import CoreGraphics
import Darwin
import SQLite3
import Virtualization

enum RustBridge {
    private static var callbacks: [UInt64: () -> Void] = [:]

    static let cNotifyThunk: vmm_notify_fn = { ctx in
        DispatchQueue.main.async {
            RustBridge.callbacks[ctx]?()
        }
    }

    static func registerCallback(_ handler: @escaping () -> Void) -> UInt64 {
        let id = vmm_next_callback_id()
        if Thread.isMainThread {
            callbacks[id] = handler
        } else {
            DispatchQueue.main.async {
                callbacks[id] = handler
            }
        }
        return id
    }

    static func unregisterCallback(_ id: UInt64) {
        guard id != 0 else { return }
        if Thread.isMainThread {
            callbacks.removeValue(forKey: id)
        } else {
            DispatchQueue.main.async {
                callbacks.removeValue(forKey: id)
            }
        }
    }

    static func packShort(_ s: String) -> vmm_str64_t {
        var out = vmm_str64_t()
        let utf8 = Array(s.utf8)
        let count = min(utf8.count, 62)
        out.len = UInt8(count)
        out.present = 1
        if count > 0 {
            withUnsafeMutableBytes(of: &out.data) { dst in
                utf8.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        dst.baseAddress?.copyMemory(from: srcBase, byteCount: count)
                    }
                }
            }
        }
        return out
    }

    static func unpackOptionalShort(_ raw: vmm_str64_t) -> String? {
        guard raw.present != 0 else { return nil }
        let count = min(Int(raw.len), 62)
        guard count > 0 else { return "" }
        var copy = raw.data
        return withUnsafeBytes(of: &copy) { ptr in
            String(decoding: UnsafeRawBufferPointer(start: ptr.baseAddress, count: count), as: UTF8.self)
        }
    }

    static func unpackShort(_ raw: vmm_str64_t) -> String {
        unpackOptionalShort(raw) ?? ""
    }

    static func withBytes<R>(_ s: String, _ body: (UnsafePointer<UInt8>?, Int) -> R) -> R {
        var copy = s
        return copy.withUTF8 { buf in
            body(buf.baseAddress, buf.count)
        }
    }

    static func unpackOptional(_ raw: vmm_buf_t) -> (Int32, String?) {
        defer { vmm_buf_free(raw) }
        guard raw.present != 0 else { return (raw.code, nil) }
        guard let ptr = raw.ptr, raw.len > 0 else { return (raw.code, "") }
        return (raw.code, String(decoding: UnsafeBufferPointer(start: ptr, count: raw.len), as: UTF8.self))
    }

    static func unpack(_ raw: vmm_buf_t) -> String {
        unpackOptional(raw).1 ?? ""
    }

    static func call(_ payload: [String: Any]) -> (Int32, String) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return (1, "")
        }
        let raw = withBytes(json) { ptr, len in vmm_call(ptr, len) }
        let (code, text) = unpackOptional(raw)
        return (code, text ?? "")
    }

    static func colorFromRGBA(_ rgba: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgba >> 24) & 0xFF) / 255.0,
            green: CGFloat((rgba >> 16) & 0xFF) / 255.0,
            blue: CGFloat((rgba >> 8) & 0xFF) / 255.0,
            alpha: CGFloat(rgba & 0xFF) / 255.0
        )
    }

    /// Format byte counts via Rust (`vmm_format_bytes`).
    static func formatBytes(_ n: Double, fallback: String = "") -> String {
        unpackOptionalShort(vmm_format_bytes(n)) ?? fallback
    }

    /// "Today, 18:02", "Yesterday, 18:00", "Dec 9, 18:01", or "Dec 9, 2025" for older years.
    static func formatRelativeDate(_ epochSec: UInt64) -> String {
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
}

/// Shared window sizes across scenes and views.
enum WindowMetrics {
    static let pagePad: CGFloat = 24
    static let quickStartWidth: CGFloat = 440
    static let quickStartMinHeight: CGFloat = 360
    static let splashWidth: CGFloat = 435
    static let libraryMin = CGSize(width: 660, height: 560)
    private static let fallbackStage = CGSize(width: 1280, height: 800)

    /// Usable desktop area excluding the menu bar and the Dock.
    static func visibleFrame(for window: NSWindow? = nil) -> NSRect {
        window?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(origin: .zero, size: fallbackStage)
    }

    static var defaultStage: CGSize { visibleFrame().size }
    static var quickStart: CGSize { defaultStage }
    static var library: CGSize { defaultStage }
}

/// Boots the patched netinst, then the disk the installer writes.
/// Virtualization.framework has no CD drive, so the installer is a USB disk.
/// The guest disk is virtio (`/dev/vda`), which is the disk the preseed selects.
enum Guest {
    static let user = "debian"
    static let liveSharesTag = "vmmshares"
    static let liveSharesMarker = "vmmshares"
    static let memoryBalloonMarker = "balloon"

    static func hasLiveSharesDevice(beside disk: URL) -> Bool {
        let marker = disk.deletingLastPathComponent().appendingPathComponent(liveSharesMarker)
        return FileManager.default.fileExists(atPath: marker.path)
    }

    static func hasMemoryBalloonDevice(beside disk: URL) -> Bool {
        let marker = disk.deletingLastPathComponent().appendingPathComponent(memoryBalloonMarker)
        return FileManager.default.fileExists(atPath: marker.path)
    }

    static func makeMultipleDirectoryShare(for disk: URL) -> VZMultipleDirectoryShare {
        guard VMMPluginsBridge.isSharesEnabled(for: disk.path) else {
            return VZMultipleDirectoryShare(directories: [:])
        }
        var map: [String: VZSharedDirectory] = [:]
        for item in Worker.shares(disk: disk) where item.enabled {
            var isDir: ObjCBool = false
            guard !item.tag.isEmpty,
                  FileManager.default.fileExists(atPath: item.hostPath, isDirectory: &isDir),
                  isDir.boolValue else {
                continue
            }
            let dir = VZSharedDirectory(
                url: URL(fileURLWithPath: item.hostPath, isDirectory: true),
                readOnly: item.readOnly
            )
            map[item.tag] = dir
        }
        return VZMultipleDirectoryShare(directories: map)
    }
    static let scanout = (width: 1280, height: 800)
    static let aspect = CGFloat(scanout.width) / CGFloat(scanout.height)
    static let installerMin = CGSize(width: CGFloat(scanout.width) / 2, height: CGFloat(scanout.height) / 2)
    static let thumbnail = CGSize(width: CGFloat(scanout.width) / 8, height: CGFloat(scanout.height) / 8)
    static let cloneGuest = CGSize(width: 800, height: 800 / aspect)

    static func boot(iso: URL, preseed: URL, disk: URL) throws -> VZVirtualMachine {
        try machine(disk: disk, extra: [iso, preseed], pointer: false)
    }

    static func boot(
        disk: URL,
        pointer: Bool = false,
        attachAudio: Bool = true,
        hostAudio: Bool? = nil
    ) throws -> VZVirtualMachine {
        try machine(
            disk: disk,
            extra: [],
            pointer: pointer,
            keyboard: pointer,
            attachAudio: attachAudio,
            hostAudio: hostAudio ?? pointer
        )
    }

    static func macString(for disk: URL) -> String? {
        Worker.status(disk: disk).mac
    }

    /// A HID boot keyboard makes Keyboard configuration a critical question, so the installer does not get one.
    private static func machine(
        disk: URL,
        extra: [URL],
        pointer: Bool,
        keyboard: Bool = false,
        attachAudio: Bool = true,
        hostAudio: Bool = true
    ) throws -> VZVirtualMachine {
        let config = try configuration(
            disk: disk,
            extra: extra,
            pointer: pointer,
            keyboard: keyboard,
            attachAudio: attachAudio,
            hostAudio: hostAudio
        )
        try config.validate()
        return VZVirtualMachine(configuration: config)
    }

    static func configuration(
        disk: URL,
        extra: [URL],
        pointer: Bool,
        keyboard: Bool = false,
        attachAudio: Bool = true,
        hostAudio: Bool = true
    ) throws -> VZVirtualMachineConfiguration {
        let isInstaller = !extra.isEmpty
        if isInstaller {
            let dir = disk.deletingLastPathComponent()
            for stale in ["ip", "ssh-ready", "ssh-ok"] {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(stale))
            }
        }
        let prepared = Worker.status(disk: disk, prepare: !isInstaller)
        let config = VZVirtualMachineConfiguration()
        let hardware = !isInstaller
            ? GuestHardware.clamp(
                cpuCount: prepared.cpu ?? GuestHardware.defaultCPU,
                memoryGB: prepared.memoryGB ?? GuestHardware.defaultMemoryGB
            )
            : (cpu: GuestHardware.defaultCPU, memoryGB: GuestHardware.defaultMemoryGB)
        config.cpuCount = hardware.cpu
        config.memorySize = UInt64(hardware.memoryGB) * 1024 * 1024 * 1024
        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = try machineIdentifier(beside: disk)
        config.platform = platform
        let loader = VZEFIBootLoader()
        loader.variableStore = try efiStore(beside: disk, fresh: isInstaller)
        config.bootLoader = loader
        var devices: [VZStorageDeviceConfiguration] = try extra.map {
            VZUSBMassStorageDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: $0, readOnly: true))
        }
        devices.append(VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false)))
        let seed = disk.deletingLastPathComponent().appendingPathComponent("cidata.img")
        if FileManager.default.fileExists(atPath: seed.path) {
            devices.append(VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)))
        }
        config.storageDevices = devices
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: scanout.width, heightInPixels: scanout.height)]
        config.graphicsDevices = [graphics]
        config.audioDevices = (!isInstaller && attachAudio) ? [audio(hostOutput: hostAudio)] : []
        config.keyboards = (!isInstaller && keyboard) ? [VZUSBKeyboardConfiguration()] : []
        config.pointingDevices = pointer ? [VZUSBScreenCoordinatePointingDeviceConfiguration()] : []
        config.consoleDevices = !isInstaller ? [spiceClipboard()] : []
        config.networkDevices = [try network(disk: disk, macText: prepared.mac)]
        var shared: [VZDirectorySharingDeviceConfiguration] = []
        if !isInstaller {
            if hasLiveSharesDevice(beside: disk),
               (try? VZVirtioFileSystemDeviceConfiguration.validateTag(liveSharesTag)) != nil {
                let mux = VZVirtioFileSystemDeviceConfiguration(tag: liveSharesTag)
                mux.share = makeMultipleDirectoryShare(for: disk)
                shared.append(mux)
            } else {
                shared = Worker.shares(disk: disk).compactMap { item -> VZDirectorySharingDeviceConfiguration? in
                    var isDir: ObjCBool = false
                    guard item.enabled,
                          FileManager.default.fileExists(atPath: item.hostPath, isDirectory: &isDir),
                          isDir.boolValue,
                          (try? VZVirtioFileSystemDeviceConfiguration.validateTag(item.tag)) != nil else {
                        return nil
                    }
                    let dir = VZSharedDirectory(
                        url: URL(fileURLWithPath: item.hostPath, isDirectory: true),
                        readOnly: item.readOnly
                    )
                    let fs = VZVirtioFileSystemDeviceConfiguration(tag: item.tag)
                    fs.share = VZSingleDirectoryShare(directory: dir)
                    return fs
                }
            }
        }
        // `vmmssh` is attached to the installer VM too: the guest's sshd reads keys only from this share,
        // so the first boot after the installer reboots can already pass SSH verification.
        let sshKeysURL = disk.deletingLastPathComponent().appendingPathComponent("ssh-keys", isDirectory: true)
        let sshMarkerURL = sshKeysURL.appendingPathComponent(".attached")
        var sshIsDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: sshKeysURL.path, isDirectory: &sshIsDir),
           sshIsDir.boolValue,
           (try? VZVirtioFileSystemDeviceConfiguration.validateTag("vmmssh")) != nil {
            let dir = VZSharedDirectory(url: sshKeysURL, readOnly: true)
            let fs = VZVirtioFileSystemDeviceConfiguration(tag: "vmmssh")
            fs.share = VZSingleDirectoryShare(directory: dir)
            shared.append(fs)
            try? Data("1\n".utf8).write(to: sshMarkerURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: sshMarkerURL)
        }
        if !shared.isEmpty {
            config.directorySharingDevices = shared
        }
        if !isInstaller {
            if hasMemoryBalloonDevice(beside: disk) {
                config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
            }
            let vsockMarker = disk.deletingLastPathComponent().appendingPathComponent("vsock")
            if FileManager.default.fileExists(atPath: vsockMarker.path) {
                config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
            }
            var inFD: Int32 = -1
            var outFD: Int32 = -1
            let openedConsole = RustBridge.withBytes(disk.path) { ptr, len in
                vmm_console_open(ptr, len, &inFD, &outFD)
            }
            if openedConsole {
                let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
                serial.attachment = VZFileHandleSerialPortAttachment(
                    fileHandleForReading: FileHandle(fileDescriptor: inFD, closeOnDealloc: true),
                    fileHandleForWriting: FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
                )
                config.serialPorts = [serial]
            }
        }
        return config
    }

    private static func audio(hostOutput: Bool = true) -> VZVirtioSoundDeviceConfiguration {
        let sound = VZVirtioSoundDeviceConfiguration()
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        if hostOutput {
            output.sink = VZHostAudioOutputStreamSink()
        }
        sound.streams = [output]
        return sound
    }

    private static func spiceClipboard() -> VZVirtioConsoleDeviceConfiguration {
        let console = VZVirtioConsoleDeviceConfiguration()
        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        let attachment = VZSpiceAgentPortAttachment()
        attachment.sharesClipboard = true
        port.attachment = attachment
        console.ports[0] = port
        return console
    }

    private static func network(disk: URL, macText: String?) throws -> VZVirtioNetworkDeviceConfiguration {
        guard let text = macText ?? macString(for: disk), let mac = VZMACAddress(string: text) else {
            throw CocoaError(
                .fileReadUnknown,
                userInfo: [NSLocalizedDescriptionKey: "Could not read MAC address for \(disk.path)."]
            )
        }
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        network.macAddress = mac
        return network
    }

    private static func efiStore(beside disk: URL, fresh: Bool = false) throws -> VZEFIVariableStore {
        let url = disk.deletingLastPathComponent().appendingPathComponent("nvram.bin")
        if fresh {
            try? FileManager.default.removeItem(at: url)
            return try VZEFIVariableStore(creatingVariableStoreAt: url, options: [.allowOverwrite])
        }
        if FileManager.default.fileExists(atPath: url.path) {
            return VZEFIVariableStore(url: url)
        }
        return try VZEFIVariableStore(creatingVariableStoreAt: url, options: [])
    }

    private static func machineIdentifier(beside disk: URL) throws -> VZGenericMachineIdentifier {
        let url = disk.deletingLastPathComponent().appendingPathComponent("machine-id")
        if let data = try? Data(contentsOf: url), let id = VZGenericMachineIdentifier(dataRepresentation: data) {
            return id
        }
        let id = VZGenericMachineIdentifier()
        try id.dataRepresentation.write(to: url, options: .atomic)
        return id
    }
}

/// CPU and memory beside the disk. Rust stores the file; Swift clamps to what this Mac will boot.
enum GuestHardware {
    static let defaultCPU = 2
    static let defaultMemoryGB = 2

    static func load(beside disk: URL) -> (cpu: Int, memoryGB: Int) {
        let pair = Worker.hardware(disk: disk) ?? (defaultCPU, defaultMemoryGB)
        return clamp(cpuCount: pair.0, memoryGB: pair.1)
    }

    static var bounds: (minCPU: Int, maxCPU: Int, minMemoryGB: Int, maxMemoryGB: Int) {
        let minCPU = max(1, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        let maxCPU = max(minCPU, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let gib: UInt64 = 1024 * 1024 * 1024
        let minBytes = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let maxBytes = max(minBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        let minGB = max(1, Int((minBytes + gib - 1) / gib))
        let maxGB = max(minGB, Int(maxBytes / gib))
        return (minCPU, maxCPU, minGB, maxGB)
    }

    static func clamp(cpuCount: Int, memoryGB: Int) -> (cpu: Int, memoryGB: Int) {
        let b = bounds
        return (min(max(cpuCount, b.minCPU), b.maxCPU), min(max(memoryGB, b.minMemoryGB), b.maxMemoryGB))
    }

    static func save(beside disk: URL, cpu: Int, memoryGB: Int) -> String? {
        let hw = clamp(cpuCount: cpu, memoryGB: memoryGB)
        return Worker.hardware(disk: disk, cpu: hw.cpu, memoryGB: hw.memoryGB) == nil
            ? "Could not save CPU and memory."
            : nil
    }
}

struct SSHProbeStatus: Equatable {
    var verified = false
    var portOpen = false
    var ip: String?
}

/// Rust checks the login proof, queries DHCP leases / ARP / open port 22, and builds isolated SSH commands.
enum GuestSSH {
    static func activeIP(running: Bool, paused: Bool, primary: String?, fallback: String?) -> String? {
        guard running && !paused else { return nil }
        if let primary, !primary.isEmpty { return primary }
        if let fallback, !fallback.isEmpty { return fallback }
        return nil
    }

    static func loggedIn(beside disk: URL) -> Bool {
        Worker.status(disk: disk).loggedIn
    }

    static func probeStatus(beside disk: URL, done: @escaping (SSHProbeStatus) -> Void) {
        Worker.probe(disk: disk, done: done)
    }

    static func stop() {
        Worker.stopProbe()
    }

    static func ip(beside disk: URL) -> GuestIP {
        Worker.ip(disk: disk)
    }

    static func commandString(beside disk: URL, ip: String) -> String {
        Worker.sshCommand(disk: disk, ip: ip.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }

    static func openTerminal(beside disk: URL, ip: String?) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let url = Worker.sshLauncher(disk: disk, ip: ip) else { return }
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

/// Pause files beside a clone. The save is Virtualization state; Rust records and clears the marker.
enum GuestPause {
    static func marker(beside disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("paused")
    }

    static func state(beside disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("paused.vzvmsave")
    }

    static func preview(beside disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("paused.png")
    }

    static func previewPath(beside disk: URL) -> String? {
        guard isPaused(beside: disk) else { return nil }
        let url = preview(beside: disk)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url.path
    }

    static func loadPreview(path: String?) -> NSImage? {
        guard let path, !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return NSImage(data: data)
    }

    static func isPaused(beside disk: URL) -> Bool {
        var markerDir: ObjCBool = false
        var stateDir: ObjCBool = false
        let fm = FileManager.default
        return fm.fileExists(atPath: marker(beside: disk).path, isDirectory: &markerDir)
            && !markerDir.boolValue
            && fm.fileExists(atPath: state(beside: disk).path, isDirectory: &stateDir)
            && !stateDir.boolValue
    }

    static func hasMachineID(beside disk: URL) -> Bool {
        var isDir: ObjCBool = false
        let url = disk.deletingLastPathComponent().appendingPathComponent("machine-id")
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

/// Main-thread single-owner mapping from VM disk path to its running `VZVirtualMachine`,
/// exposing a local `0600` Unix domain socket beside `.vsock-ssh` that bridges OpenSSH
/// (`ProxyUseFdpass=yes`) directly to Debian 13's built-in `sshd-vsock.socket` (`vsock:22`).
enum GuestVsockRegistry {
    static let sshPort: UInt32 = 22
    static let pointerFileName = ".vsock-ssh"

    private final class RelayCompletionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining = 2
        private let clientWriteFD: Int32
        private let connection: VZVirtioSocketConnection

        init(clientWriteFD: Int32, connection: VZVirtioSocketConnection) {
            self.clientWriteFD = clientWriteFD
            self.connection = connection
        }

        func pumpFinished() {
            lock.lock()
            remaining -= 1
            let done = (remaining == 0)
            lock.unlock()
            guard done else { return }
            _ = Darwin.close(clientWriteFD)
            let conn = connection
            DispatchQueue.main.async {
                conn.close()
            }
        }
    }

    private final class Entry {
        weak var vm: VZVirtualMachine?
        let diskPath: String
        let socketPath: String?
        let pointerPath: String
        private var acceptSource: DispatchSourceRead?

        init(diskPath: String, vm: VZVirtualMachine) {
            self.diskPath = diskPath
            self.vm = vm
            let vmDir = URL(fileURLWithPath: diskPath).deletingLastPathComponent()
            self.pointerPath = vmDir.appendingPathComponent(GuestVsockRegistry.pointerFileName).path

            guard vm.socketDevices.contains(where: { $0 is VZVirtioSocketDevice }),
                  let (listenFD, sockPath) = Self.bindUnixListener() else {
                self.socketPath = nil
                try? FileManager.default.removeItem(atPath: self.pointerPath)
                return
            }
            self.socketPath = sockPath
            Self.writePointerFile(at: self.pointerPath, socketPath: sockPath)

            let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: .main)
            src.setEventHandler { [weak self] in
                Self.acceptPendingClients(listenFD: listenFD, owner: self)
            }
            src.setCancelHandler {
                _ = Darwin.close(listenFD)
                _ = Darwin.unlink(sockPath)
            }
            self.acceptSource = src
            src.resume()
        }

        func stop() {
            try? FileManager.default.removeItem(atPath: pointerPath)
            if let src = acceptSource {
                acceptSource = nil
                src.cancel()
            } else if let sockPath = socketPath {
                _ = Darwin.unlink(sockPath)
            }
        }

        private static func bindUnixListener() -> (Int32, String)? {
            let dirPath = "/tmp/vmm-\(Darwin.getuid())"
            _ = Darwin.mkdir(dirPath, 0o700)
            _ = Darwin.chmod(dirPath, 0o700)

            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            let sockPath = "\(dirPath)/vsock-\(token).sock"
            _ = Darwin.unlink(sockPath)

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
            _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let utf8 = Array(sockPath.utf8CString)
            let maxSun = MemoryLayout.size(ofValue: addr.sun_path)
            guard utf8.count <= maxSun else {
                _ = Darwin.close(fd)
                return nil
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { sunPtr in
                let raw = UnsafeMutableRawPointer(sunPtr).assumingMemoryBound(to: CChar.self)
                for (idx, ch) in utf8.enumerated() {
                    raw[idx] = ch
                }
            }
            let bindRC = withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindRC == 0 else {
                _ = Darwin.close(fd)
                return nil
            }
            _ = Darwin.chmod(sockPath, 0o600)
            guard Darwin.listen(fd, 32) == 0 else {
                _ = Darwin.close(fd)
                _ = Darwin.unlink(sockPath)
                return nil
            }
            return (fd, sockPath)
        }

        private static func writePointerFile(at pointerPath: String, socketPath: String) {
            let tmpPath = "\(pointerPath).tmp.\(Darwin.getpid())"
            let data = Data("\(socketPath)\n".utf8)
            guard FileManager.default.createFile(
                atPath: tmpPath,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            ) else {
                return
            }
            _ = Darwin.chmod(tmpPath, 0o600)
            _ = Darwin.rename(tmpPath, pointerPath)
        }

        private static func acceptPendingClients(listenFD: Int32, owner: Entry?) {
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                let fl = Darwin.fcntl(clientFD, F_GETFL, 0)
                if fl >= 0 && (fl & O_NONBLOCK) != 0 {
                    _ = Darwin.fcntl(clientFD, F_SETFL, fl & ~O_NONBLOCK)
                }
                _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                var one: Int32 = 1
                _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

                guard let device = owner?.vm?.socketDevices.compactMap({ $0 as? VZVirtioSocketDevice }).first else {
                    _ = Darwin.close(clientFD)
                    continue
                }
                device.connect(toPort: GuestVsockRegistry.sshPort) { result in
                    switch result {
                    case .failure:
                        _ = Darwin.close(clientFD)
                    case .success(let conn):
                        Self.startRelay(clientWriteFD: clientFD, connection: conn)
                    }
                }
            }
        }

        private static func startRelay(clientWriteFD: Int32, connection: VZVirtioSocketConnection) {
            let vsockWriteFD = connection.fileDescriptor
            guard vsockWriteFD >= 0 else {
                _ = Darwin.close(clientWriteFD)
                connection.close()
                return
            }
            var one: Int32 = 1
            _ = Darwin.setsockopt(vsockWriteFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let clientReadFD = Darwin.dup(clientWriteFD)
            let vsockReadFD = Darwin.dup(vsockWriteFD)
            guard clientReadFD >= 0, vsockReadFD >= 0 else {
                if clientReadFD >= 0 { _ = Darwin.close(clientReadFD) }
                if vsockReadFD >= 0 { _ = Darwin.close(vsockReadFD) }
                _ = Darwin.close(clientWriteFD)
                connection.close()
                return
            }

            let gate = RelayCompletionGate(clientWriteFD: clientWriteFD, connection: connection)
            DispatchQueue.global(qos: .userInitiated).async {
                Self.pumpHalf(readFD: clientReadFD, writeFD: vsockWriteFD)
                gate.pumpFinished()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                Self.pumpHalf(readFD: vsockReadFD, writeFD: clientWriteFD)
                gate.pumpFinished()
            }
        }

        private static func pumpHalf(readFD: Int32, writeFD: Int32) {
            defer {
                _ = Darwin.close(readFD)
                _ = Darwin.shutdown(writeFD, SHUT_WR)
            }
            var buf = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                var written = 0
                while written < n {
                    let w = buf.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.write(writeFD, base.advanced(by: written), n - written)
                    }
                    if w <= 0 {
                        if w < 0 && errno == EINTR { continue }
                        return
                    }
                    written += w
                }
            }
        }
    }

    private static var entries: [String: Entry] = [:]

    static func register(disk: String, vm: VZVirtualMachine) {
        guard !disk.isEmpty else { return }
        let apply = {
            entries.removeValue(forKey: disk)?.stop()
            entries[disk] = Entry(diskPath: disk, vm: vm)
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    static func unregister(disk: String, vm: VZVirtualMachine?) {
        guard !disk.isEmpty else { return }
        let apply = {
            if let existing = entries[disk]?.vm, let vm, existing !== vm { return }
            entries.removeValue(forKey: disk)?.stop()
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    static func socketDevice(for disk: String) -> VZVirtioSocketDevice? {
        guard !disk.isEmpty, Thread.isMainThread, let vm = entries[disk]?.vm else { return nil }
        return vm.socketDevices.compactMap { $0 as? VZVirtioSocketDevice }.first
    }
}

/// Host memory-pressure tier mapped from macOS `DispatchSource.MemoryPressureEvent`.
enum GuestMemoryPressureLevel: String, Equatable {
    case normal
    case warning
    case critical
}

/// Dynamic `virtio-balloon` target sizing with a guest-safe OOM floor.
///
/// Follows Apple's `VZVirtioTraditionalMemoryBalloonDevice` contract (`1 MiB` multiples clamped to
/// `[minimumAllowedMemorySize, configuredBytes]`) while preserving a minimum working-set floor so
/// balloon inflation never triggers the guest OOM killer.
enum GuestMemoryBalloon {
    static let mib: UInt64 = 1024 * 1024
    static let gib: UInt64 = 1024 * mib

    static func severity(_ level: GuestMemoryPressureLevel) -> Int {
        switch level {
        case .normal: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }

    /// Classifies host memory pressure with 5-percentage-point hysteresis deadbands on XNU's
    /// reclaimable-memory percentage (`kern.memorystatus_level` / `host_statistics64`, which
    /// includes clean file-backed cache so normal macOS uptime never false-positives):
    /// - Tightens to `.warning` at `<= 20%` and `.critical` at `<= 10%` available memory.
    /// - Relaxes from `.critical` to `.warning` at `>= 15%`, and back to `.normal` at `>= 25%`.
    /// - Always honors `kernelPressure` (`DispatchSource` / `kern.memorystatus_vm_pressure_level`)
    ///   when the kernel reports a higher severity.
    static func classifyHostPressure(
        current: GuestMemoryPressureLevel,
        availablePercent: Int?,
        kernelPressure: GuestMemoryPressureLevel = .normal
    ) -> GuestMemoryPressureLevel {
        guard let pct = availablePercent else {
            return kernelPressure
        }
        let fromAvailable: GuestMemoryPressureLevel
        switch current {
        case .normal:
            if pct <= 10 {
                fromAvailable = .critical
            } else if pct <= 20 {
                fromAvailable = .warning
            } else {
                fromAvailable = .normal
            }
        case .warning:
            if pct <= 10 {
                fromAvailable = .critical
            } else if pct >= 25 {
                fromAvailable = .normal
            } else {
                fromAvailable = .warning
            }
        case .critical:
            if pct >= 25 {
                fromAvailable = .normal
            } else if pct >= 15 {
                fromAvailable = .warning
            } else {
                fromAvailable = .critical
            }
        }
        return severity(kernelPressure) > severity(fromAvailable) ? kernelPressure : fromAvailable
    }

    static func targetMemorySize(
        configuredBytes: UInt64,
        minimumAllowedBytes: UInt64 = VZVirtualMachineConfiguration.minimumAllowedMemorySize,
        enabled: Bool,
        pressure: GuestMemoryPressureLevel
    ) -> UInt64 {
        let alignedConfigured = max(mib, (configuredBytes / mib) * mib)
        let alignedMin = min(alignedConfigured, max(mib, ((minimumAllowedBytes + mib - 1) / mib) * mib))
        guard enabled, pressure != .normal else {
            return alignedConfigured
        }
        // Keep >= 1 GiB on >= 2 GiB VMs (or >= 640 MiB on 1 GiB VMs) so Debian's kernel and active
        // services never hit OOM when reclaiming idle page cache back to macOS.
        let rawFloor: UInt64 = alignedConfigured >= 2 * gib ? gib : 640 * mib
        let safeFloor = min(alignedConfigured, max(alignedMin, rawFloor))
        let pct: UInt64 = pressure == .warning ? 70 : 50
        let scaled = ((alignedConfigured * pct / 100) / mib) * mib
        return min(alignedConfigured, max(safeFloor, scaled))
    }
}

/// Process-wide macOS memory-pressure monitor driving live `VZVirtioTraditionalMemoryBalloonDevice` targets.
///
/// Combines instant XNU `DispatchSourceMemoryPressure` notifications with periodic (`2s`) sampling of
/// `vmm_host_memory_status` (`kern.memorystatus_level` / `host_statistics64`) strictly while 1+ VMs are
/// active—catching real memory exhaustion before XNU swaps out background VM pages, with zero idle wakeups.
final class HostMemoryPressureMonitor {
    static let shared = HostMemoryPressureMonitor()

    private(set) var level: GuestMemoryPressureLevel = .normal
    private var source: DispatchSourceMemoryPressure?
    private var sourceLevel: GuestMemoryPressureLevel = .normal
    private var pollTimer: Timer?
    private var activeVMSessions = 0
    private var isTestingOverride = false
    private var pendingPolledLevel: GuestMemoryPressureLevel?
    private var pendingPolledSamples = 0

    var isPollingActive: Bool { pollTimer != nil }

    private init() {}

    func start() {
        if Thread.isMainThread {
            installSource()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.installSource()
            }
        }
    }

    func retainActiveVM() {
        let apply = {
            self.installSource()
            self.activeVMSessions += 1
            if self.activeVMSessions == 1 {
                self.pollHostMemory(immediate: true)
                self.startPollTimer()
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func releaseActiveVM() {
        let apply = {
            guard self.activeVMSessions > 0 else { return }
            self.activeVMSessions -= 1
            if self.activeVMSessions == 0 {
                self.pollTimer?.invalidate()
                self.pollTimer = nil
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func installSource() {
        guard source == nil else { return }
        let src = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            let flags = src.data
            if flags.contains(.critical) {
                self.sourceLevel = .critical
            } else if flags.contains(.warning) {
                self.sourceLevel = .warning
            } else {
                self.sourceLevel = .normal
            }
            if !self.isTestingOverride {
                self.pollHostMemory(immediate: true)
            }
        }
        source = src
        src.resume()
    }

    private func startPollTimer() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pollHostMemory()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func pollHostMemory(immediate: Bool = false) {
        guard !isTestingOverride else { return }
        var availPct: Int32 = -1
        var rawPressure: Int32 = 1
        let ok = vmm_host_memory_status(&availPct, &rawPressure)
        let sysctlPressure: GuestMemoryPressureLevel
        if rawPressure >= 4 {
            sysctlPressure = .critical
        } else if rawPressure >= 2 {
            sysctlPressure = .warning
        } else {
            sysctlPressure = .normal
        }
        let combinedKernel = GuestMemoryBalloon.severity(sourceLevel) > GuestMemoryBalloon.severity(sysctlPressure)
            ? sourceLevel
            : sysctlPressure
        let next = GuestMemoryBalloon.classifyHostPressure(
            current: level,
            availablePercent: (ok && availPct >= 0) ? Int(availPct) : nil,
            kernelPressure: combinedKernel
        )
        guard next != level else {
            pendingPolledLevel = nil
            pendingPolledSamples = 0
            return
        }
        // Apply immediately on explicit kernel memory-pressure notifications or initial VM attach;
        // require 2 consecutive 2s samples on periodic percentage polls so brief swap fluctuations
        // never rapidly oscillate the VirtIO balloon target.
        if immediate || combinedKernel != .normal {
            pendingPolledLevel = nil
            pendingPolledSamples = 0
            applyLevel(next)
            return
        }
        if pendingPolledLevel == next {
            pendingPolledSamples += 1
        } else {
            pendingPolledLevel = next
            pendingPolledSamples = 1
        }
        if pendingPolledSamples >= 2 {
            pendingPolledLevel = nil
            pendingPolledSamples = 0
            applyLevel(next)
        }
    }

    func simulatePressureForTesting(_ next: GuestMemoryPressureLevel?) {
        let apply = {
            self.pendingPolledLevel = nil
            self.pendingPolledSamples = 0
            if let next {
                self.isTestingOverride = true
                self.applyLevel(next)
            } else {
                self.isTestingOverride = false
                self.pollHostMemory(immediate: true)
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.sync(execute: apply)
        }
    }

    private func applyLevel(_ next: GuestMemoryPressureLevel) {
        guard level != next else { return }
        level = next
        NotificationCenter.default.post(name: .vmmHostMemoryPressureChanged, object: nil)
    }
}
