import Foundation
import AppKit
import CoreGraphics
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
    static let sshPort: UInt16 = 22
    static let liveSharesTag = "vmmshares"
    static let liveSharesMarker = "vmmshares"

    static func hasLiveSharesDevice(beside disk: URL) -> Bool {
        let marker = disk.deletingLastPathComponent().appendingPathComponent(liveSharesMarker)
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
    static let scanoutSize = CGSize(width: CGFloat(scanout.width), height: CGFloat(scanout.height))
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
    static func state(beside disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("paused.vzvmsave")
    }

    static func preview(beside disk: URL) -> URL {
        disk.deletingLastPathComponent().appendingPathComponent("paused.png")
    }

    static func loadPreview(path: String?) -> NSImage? {
        guard let path, !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return NSImage(data: data)
    }

    static func isPaused(beside disk: URL) -> Bool {
        Worker.status(disk: disk).paused
    }

    static func hasMachineID(beside disk: URL) -> Bool {
        Worker.status(disk: disk).machineID
    }
}

/// Main-thread single-owner mapping from VM disk path to its running `VZVirtualMachine`
/// so direct VirtIO vsock shell sessions connect over the hypervisor bus (zero locks).
enum GuestVsockRegistry {
    static let shellPort: UInt32 = 2222

    private final class WeakVM {
        weak var vm: VZVirtualMachine?
        init(_ vm: VZVirtualMachine) { self.vm = vm }
    }

    private static var entries: [String: WeakVM] = [:]

    static func register(disk: String, vm: VZVirtualMachine) {
        guard !disk.isEmpty else { return }
        let apply = { entries[disk] = WeakVM(vm) }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    static func unregister(disk: String, vm: VZVirtualMachine?) {
        guard !disk.isEmpty else { return }
        let apply = {
            if let existing = entries[disk]?.vm, let vm, existing !== vm { return }
            entries.removeValue(forKey: disk)
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    static func socketDevice(for disk: String) -> VZVirtioSocketDevice? {
        guard !disk.isEmpty, Thread.isMainThread, let vm = entries[disk]?.vm else { return nil }
        return vm.socketDevices.compactMap { $0 as? VZVirtioSocketDevice }.first
    }
}
