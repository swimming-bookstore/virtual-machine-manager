import Foundation
import AppKit
import CoreGraphics
import Virtualization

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

    static var defaultStage: CGSize {
        visibleFrame().size
    }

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
    static let cloneGuest: CGSize = {
        let width: CGFloat = 800
        return CGSize(width: width, height: width / aspect)
    }()

    static func boot(iso: URL, preseed: URL, disk: URL) throws -> VZVirtualMachine {
        try machine(disk: disk, extra: [iso, preseed], pointer: false)
    }

    static func boot(disk: URL, pointer: Bool = false) throws -> VZVirtualMachine {
        try machine(disk: disk, extra: [], pointer: pointer, keyboard: pointer)
    }

    /// Locally administered MAC, stable for this disk, computed in Rust so the DHCP lease matches.
    static func macString(for disk: URL) -> String? {
        Worker.status(disk: disk).mac
    }

    /// A HID boot keyboard makes Keyboard configuration a critical question, so the installer does not get one.
    private static func machine(disk: URL, extra: [URL], pointer: Bool, keyboard: Bool = false) throws -> VZVirtualMachine {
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
        var devices: [VZStorageDeviceConfiguration] = []
        for url in extra {
            devices.append(try usb(url, readOnly: true))
        }
        devices.append(try guestDisk(disk))
        let seed = disk.deletingLastPathComponent().appendingPathComponent("cidata.img")
        if FileManager.default.fileExists(atPath: seed.path) {
            devices.append(try virtioReadOnly(seed))
        }
        config.storageDevices = devices
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: scanout.width, heightInPixels: scanout.height)]
        config.graphicsDevices = [graphics]
        config.keyboards = extra.isEmpty && keyboard ? [VZUSBKeyboardConfiguration()] : []
        config.pointingDevices = pointer ? [VZUSBScreenCoordinatePointingDeviceConfiguration()] : []
        config.networkDevices = [try network(disk: disk, macText: prepared.mac)]
        try config.validate()
        return VZVirtualMachine(configuration: config)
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

    private static func usb(_ url: URL, readOnly: Bool) throws -> VZUSBMassStorageDeviceConfiguration {
        let attachment = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: readOnly)
        return VZUSBMassStorageDeviceConfiguration(attachment: attachment)
    }

    private static func guestDisk(_ url: URL) throws -> VZVirtioBlockDeviceConfiguration {
        let attachment = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: false)
        return VZVirtioBlockDeviceConfiguration(attachment: attachment)
    }

    private static func virtioReadOnly(_ url: URL) throws -> VZVirtioBlockDeviceConfiguration {
        let attachment = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: true)
        return VZVirtioBlockDeviceConfiguration(attachment: attachment)
    }
}

/// CPU and memory beside the disk. Rust stores the file. Swift only clamps to what this Mac will boot.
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
        let minBytes = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let maxBytes = max(minBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        let minGB = max(1, Int((minBytes + (1024 * 1024 * 1024) - 1) / (1024 * 1024 * 1024)))
        let maxGB = max(minGB, Int(maxBytes / (1024 * 1024 * 1024)))
        return (
            min(max(cpuCount, minCPU), maxCPU),
            min(max(memoryGB, minGB), maxGB)
        )
    }

    static func save(beside disk: URL, cpu: Int, memoryGB: Int) -> String? {
        let hardware = clamp(cpuCount: cpu, memoryGB: memoryGB)
        return Worker.hardware(disk: disk, cpu: hardware.cpu, memoryGB: hardware.memoryGB) == nil
            ? "Could not save CPU and memory."
            : nil
    }
}

struct SSHProbeStatus: Equatable {
    var verified = false
    var portOpen = false
    var ip: String?
}

/// Rust checks the login proof, queries DHCP leases / ARP / open port 22, and logs in with the host key.
enum GuestSSH {
    static func loggedIn(beside disk: URL) -> Bool {
        Worker.status(disk: disk).loggedIn
    }

    static func probe(beside disk: URL, done: @escaping (Bool) -> Void) {
        Worker.probe(disk: disk) { status in
            done(status.verified)
        }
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
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cmd = Worker.sshCommand(disk: disk, ip: cleanIP) {
            return cmd
        }
        let support = disk
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let keyPath = support.appendingPathComponent("ssh/id_ed25519").path
        let quotedKey = "'" + keyPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let target = cleanIP.contains(":") && !cleanIP.hasPrefix("[") ? "[\(cleanIP)]" : cleanIP
        return "ssh -F /dev/null -i \(quotedKey) -o IdentityAgent=none -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -- \(Guest.user)@\(target)"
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
