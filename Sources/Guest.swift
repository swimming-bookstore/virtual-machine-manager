import Foundation
import AppKit
import CoreGraphics
import Virtualization

enum RustBridge {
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

    static func packInput(_ s: String) -> vmm_in_chunk_t {
        let utf8 = Array(s.utf8)
        let cap = 4080
        if utf8.count <= cap {
            var chunk = vmm_in_chunk_t()
            chunk.len = UInt16(utf8.count)
            chunk.finish = 1
            if !utf8.isEmpty {
                withUnsafeMutableBytes(of: &chunk.data) { dst in
                    utf8.withUnsafeBytes { src in
                        if let srcBase = src.baseAddress {
                            dst.baseAddress?.copyMemory(from: srcBase, byteCount: utf8.count)
                        }
                    }
                }
            }
            return chunk
        }
        var streamID: UInt64 = 0
        var offset = 0
        while utf8.count - offset > cap {
            var part = vmm_in_chunk_t()
            part.stream_id = streamID
            part.len = UInt16(cap)
            part.finish = 0
            withUnsafeMutableBytes(of: &part.data) { dst in
                utf8.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        dst.baseAddress?.copyMemory(from: srcBase.advanced(by: offset), byteCount: cap)
                    }
                }
            }
            streamID = vmm_in_push(part)
            offset += cap
        }
        let tailCount = utf8.count - offset
        var finalChunk = vmm_in_chunk_t()
        finalChunk.stream_id = streamID
        finalChunk.len = UInt16(tailCount)
        finalChunk.finish = 1
        if tailCount > 0 {
            withUnsafeMutableBytes(of: &finalChunk.data) { dst in
                utf8.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        dst.baseAddress?.copyMemory(from: srcBase.advanced(by: offset), byteCount: tailCount)
                    }
                }
            }
        }
        return finalChunk
    }

    static func unpackOptionalOutput(_ first: vmm_out_chunk_t) -> (Int32, String?) {
        guard first.present != 0 else { return (first.code, nil) }
        let cap = 4080
        if first.more == 0 {
            let count = min(Int(first.len), cap)
            guard count > 0 else { return (first.code, "") }
            var copy = first.data
            let str = withUnsafeBytes(of: &copy) { ptr in
                String(decoding: UnsafeRawBufferPointer(start: ptr.baseAddress, count: count), as: UTF8.self)
            }
            return (first.code, str)
        }
        var acc = Data()
        var cur = first
        while true {
            let count = min(Int(cur.len), cap)
            if count > 0 {
                var copy = cur.data
                withUnsafeBytes(of: &copy) { ptr in
                    if let base = ptr.baseAddress {
                        acc.append(base.assumingMemoryBound(to: UInt8.self), count: count)
                    }
                }
            }
            guard cur.more != 0, cur.stream_id != 0 else { break }
            cur = vmm_out_pull(cur.stream_id)
        }
        return (first.code, String(decoding: acc, as: UTF8.self))
    }

    static func unpackOutput(_ first: vmm_out_chunk_t) -> String {
        unpackOptionalOutput(first).1 ?? ""
    }

    static func call(_ payload: [String: Any]) -> (Int32, String) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return (1, "")
        }
        let (code, text) = unpackOptionalOutput(vmm_call(packInput(json)))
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
}

/// Shared window sizes across scenes and views.
enum WindowMetrics {
    static let pagePad: CGFloat = 24
    static let quickStartWidth: CGFloat = 440
    static let quickStartMinHeight: CGFloat = 360
    static let splashWidth: CGFloat = 380
    static let libraryMin = CGSize(width: 900, height: 560)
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
        config.networkDevices = [try network(disk: disk, macText: prepared.mac)]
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

    static func clamp(cpuCount: Int, memoryGB: Int) -> (cpu: Int, memoryGB: Int) {
        let minCPU = max(1, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        let maxCPU = max(minCPU, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let gib: UInt64 = 1024 * 1024 * 1024
        let minBytes = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let maxBytes = max(minBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        let minGB = max(1, Int((minBytes + gib - 1) / gib))
        let maxGB = max(minGB, Int(maxBytes / gib))
        return (min(max(cpuCount, minCPU), maxCPU), min(max(memoryGB, minGB), maxGB))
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
