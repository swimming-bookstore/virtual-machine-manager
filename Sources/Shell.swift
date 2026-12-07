import SwiftUI
import Combine
import AppKit
import Darwin

// MARK: - Rust-Backed VT100 / ANSI Terminal Screen Buffer

enum TermColor: Equatable {
    case defaultFG
    case defaultBG
    case ansi(UInt8)
    case rgb(UInt8, UInt8, UInt8)
}

struct TermStyle: OptionSet, Equatable {
    let rawValue: UInt8
    static let bold      = TermStyle(rawValue: 1 << 0)
    static let dim       = TermStyle(rawValue: 1 << 1)
    static let italic    = TermStyle(rawValue: 1 << 2)
    static let underline = TermStyle(rawValue: 1 << 3)
    static let inverse   = TermStyle(rawValue: 1 << 4)
    static let hidden    = TermStyle(rawValue: 1 << 5)
}

struct TermCell: Equatable {
    var ch: Character = " "
    var fg: TermColor = .defaultFG
    var bg: TermColor = .defaultBG
    var style: TermStyle = []
    var isContinuation = false

    static let blank = TermCell()
}

struct GridPos: Equatable, Comparable {
    var line: Int
    var col: Int

    static func < (lhs: GridPos, rhs: GridPos) -> Bool {
        lhs.line != rhs.line ? lhs.line < rhs.line : lhs.col < rhs.col
    }
}

/// Thin Swift wrapper over the Rust VT100 / xterm-256color / TrueColor engine (`src/vt.rs`).
final class TerminalBuffer {
    private let handle: UInt64
    var onReply: ((String) -> Void)?

    init(cols: Int = 100, rows: Int = 28) {
        self.handle = vmm_vt_new(UInt32(max(10, cols)), UInt32(max(2, rows)))
    }

    deinit {
        vmm_vt_free(handle)
    }

    private var rawState: vmm_vt_state_t { vmm_vt_state(handle) }

    var cols: Int { Int(rawState.cols) }
    var rows: Int { Int(rawState.rows) }
    var scrollbackCount: Int { Int(rawState.scrollback_len) }
    var totalLines: Int { scrollbackCount + rows }
    var cursorRow: Int { Int(rawState.cursor_row) }
    var cursorCol: Int { Int(rawState.cursor_col) }
    var cursorVisible: Bool { rawState.flags & 1 != 0 }
    var applicationCursorKeys: Bool { rawState.flags & 2 != 0 }
    var bracketedPaste: Bool { rawState.flags & 4 != 0 }
    var inAltScreen: Bool { rawState.flags & 8 != 0 }
    var windowTitle: String { RustBridge.unpackOutput(vmm_vt_window_title(handle)) }
    var shellName: String { RustBridge.unpackOutput(vmm_vt_shell_name(handle)) }
    var renderRevision: UInt64 { rawState.revision }

    var grid: [[TermCell]] {
        let st = rawState
        let base = Int(st.scrollback_len)
        return (0..<Int(st.rows)).map { line(at: base + $0) ?? [] }
    }

    var scrollback: [[TermCell]] {
        (0..<scrollbackCount).map { line(at: $0) ?? [] }
    }

    func copyRawLine(at absoluteIndex: Int, into buffer: inout [vmm_vt_cell_t]) -> Int {
        guard absoluteIndex >= 0 else { return 0 }
        var startCol = 0
        var written = 0
        while true {
            var chunk = vmm_vt_line_chunk(handle, absoluteIndex, startCol)
            let total = Int(chunk.total_cols)
            if startCol == 0 {
                guard total > 0 else { return 0 }
                if buffer.count < total {
                    buffer = Array(repeating: vmm_vt_cell_t(), count: total)
                }
            }
            let count = min(Int(chunk.len), 64, max(0, buffer.count - written))
            guard count > 0 else { break }
            withUnsafeBytes(of: &chunk.cells) { src in
                buffer.withUnsafeMutableBufferPointer { dst in
                    guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                    UnsafeMutableRawPointer(dstBase.advanced(by: written))
                        .copyMemory(from: srcBase, byteCount: count * MemoryLayout<vmm_vt_cell_t>.stride)
                }
            }
            written += count
            startCol += count
            if startCol >= total { break }
        }
        return written
    }

    func grapheme(at absoluteIndex: Int, col: Int, raw: vmm_vt_cell_t) -> Character {
        if raw.has_extra != 0,
           let s = RustBridge.unpackOptionalShort(vmm_vt_cell_grapheme(handle, absoluteIndex, col)),
           let ch = s.first {
            return ch
        }
        return UnicodeScalar(raw.codepoint).map(Character.init) ?? " "
    }

    func line(at absoluteIndex: Int) -> [TermCell]? {
        let st = rawState
        let total = Int(st.scrollback_len + st.rows)
        guard absoluteIndex >= 0, absoluteIndex < total else { return nil }
        var raw: [vmm_vt_cell_t] = []
        let count = copyRawLine(at: absoluteIndex, into: &raw)
        return (0..<count).map { idx in
            let r = raw[idx]
            let fg: TermColor = switch r.fg_tag {
            case 1: .defaultBG
            case 2: .ansi(r.fg_r)
            case 3: .rgb(r.fg_r, r.fg_g, r.fg_b)
            default: .defaultFG
            }
            let bg: TermColor = switch r.bg_tag {
            case 0: .defaultFG
            case 2: .ansi(r.bg_r)
            case 3: .rgb(r.bg_r, r.bg_g, r.bg_b)
            default: .defaultBG
            }
            return TermCell(
                ch: grapheme(at: absoluteIndex, col: idx, raw: r),
                fg: fg,
                bg: bg,
                style: TermStyle(rawValue: r.style),
                isContinuation: r.continuation != 0
            )
        }
    }

    func plainText() -> String {
        RustBridge.unpackOutput(vmm_vt_plain_text(handle))
    }

    func text(from start: GridPos, to end: GridPos) -> String {
        RustBridge.unpackOutput(vmm_vt_text_range(handle, start.line, start.col, end.line, end.col))
    }

    func clearScrollbackAndScreen() { vmm_vt_clear(handle) }
    func reset() { vmm_vt_reset(handle) }
    func prepareForNewSession() { vmm_vt_prepare_new_session(handle) }

    func resize(cols newCols: Int, rows newRows: Int) {
        vmm_vt_resize(handle, UInt32(max(10, newCols)), UInt32(max(2, newRows)))
    }

    func feed(_ text: String) {
        guard !text.isEmpty else { return }
        let (_, replies) = RustBridge.unpackOptionalOutput(vmm_vt_feed(handle, RustBridge.packInput(text)))
        if let replies, let onReply {
            for reply in replies.split(separator: "\u{1f}", omittingEmptySubsequences: false) {
                onReply(String(reply))
            }
        }
    }

    func formatPaste(_ text: String) -> String {
        RustBridge.unpackOutput(vmm_vt_format_paste(handle, RustBridge.packInput(text)))
    }

    func encodeKey(event: NSEvent) -> String {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if flags.contains(.shift)   { mods |= 1 }
        if flags.contains(.option)  { mods |= 2 }
        if flags.contains(.control) { mods |= 4 }
        let chars = RustBridge.packShort(event.characters ?? "")
        let bare = RustBridge.packShort(event.charactersIgnoringModifiers ?? "")
        return RustBridge.unpackShort(vmm_vt_encode_key(handle, event.keyCode, mods, chars, bare))
    }
}

// MARK: - Persistent Per-Machine SSH Shell Session

final class ShellSession: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var exitedRemotely = false
    @Published private(set) var ip: String?
    @Published private(set) var sshReady = false
    @Published private(set) var remoteTitle = ""
    @Published private(set) var shellName = ""
    @Published private(set) var revision: UInt64 = 0
    @Published var error: String?

    let terminal = TerminalBuffer(cols: 100, rows: 28)

    private var diskPath: String
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var readerTask: Task<Void, Never>?
    private var streamContinuation: AsyncStream<Data>.Continuation?
    private var lineBuffer = Data()
    private var sessionEpoch = 0
    private enum GuestLifecycleNotice { case none, paused, stopped }
    private var ipProbeInFlight = false
    private var guestNotice: GuestLifecycleNotice = .none
    private var lastSentSize: (cols: Int, rows: Int) = (100, 28)

    init(disk: String = "") {
        self.diskPath = disk
        self.terminal.onReply = { [weak self] reply in
            guard let self, self.connected else { return }
            self.sendJSON(["op": "input", "data": reply])
        }
    }

    deinit {
        stdoutHandle?.readabilityHandler = nil
        Self.terminateProcess(process)
    }

    private static func terminateProcess(_ proc: Process?) {
        guard let proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        if pid > 0 { _ = Darwin.kill(-pid, SIGTERM) }
        if proc.isRunning { proc.terminate() }
    }

    var cols: Int { terminal.cols }
    var rows: Int { terminal.rows }

    func retarget(_ nextDisk: String) {
        if diskPath != nextDisk { diskPath = nextDisk }
    }

    func syncMachineAddress(disk: String, ip nextIP: String?, sshReady ready: Bool, autoConnect: Bool) {
        retarget(disk)
        let cleaned = nextIP?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedIP = (cleaned?.isEmpty == false) ? cleaned : nil
        if let normalizedIP {
            if ip != normalizedIP { ip = normalizedIP }
        } else if !connected && !connecting && ip != nil {
            ip = nil
        }
        if sshReady != ready { sshReady = ready }
        if ready, error != nil { error = nil }
        if autoConnect, ready, !connected, !connecting, !exitedRemotely, error == nil {
            connect(disk: disk, ip: normalizedIP ?? ip)
        }
    }

    func refreshIP(running: Bool, autoConnect: Bool) {
        guard running, !diskPath.isEmpty, !ipProbeInFlight else { return }
        ipProbeInFlight = true
        let path = diskPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let resolved = GuestSSH.ip(beside: URL(fileURLWithPath: path))
            DispatchQueue.main.async {
                guard let self else { return }
                self.ipProbeInFlight = false
                guard self.diskPath == path else { return }
                self.syncMachineAddress(disk: path, ip: resolved.ip, sshReady: resolved.sshReady, autoConnect: autoConnect)
            }
        }
    }

    func connect(disk: String? = nil, ip knownIP: String? = nil) {
        let targetDisk = disk ?? diskPath
        guard !targetDisk.isEmpty else { return }
        diskPath = targetDisk
        disconnect(resetExitFlag: true)

        guard let worker = WorkerPath.url() else {
            error = "The worker is not built. Run cargo build --release, then try again."
            return
        }

        sessionEpoch += 1
        let epoch = sessionEpoch
        connecting = true
        connected = false
        exitedRemotely = false
        error = nil
        lineBuffer.removeAll(keepingCapacity: true)
        let activeIP = knownIP ?? ip
        if let activeIP, !activeIP.isEmpty { ip = activeIP }

        let initialSize = (terminal.cols, terminal.rows)
        lastSentSize = initialSize

        let proc = Process()
        proc.executableURL = worker
        var args = ["shell", "--disk", targetDisk, "--cols", "\(initialSize.0)", "--rows", "\(initialSize.1)"]
        if let activeIP, !activeIP.isEmpty { args.append(contentsOf: ["--ip", activeIP]) }
        proc.arguments = args

        let inPipe = Pipe()
        let outPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        streamContinuation = continuation

        let outHandle = outPipe.fileHandleForReading
        outHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(chunk)
            }
        }

        proc.terminationHandler = { _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                outHandle.readabilityHandler = nil
                let rest = (try? outHandle.readToEnd()) ?? Data()
                if !rest.isEmpty { continuation.yield(rest) }
                continuation.finish()
            }
        }

        readerTask = Task { @MainActor [weak self] in
            for await chunk in stream {
                guard let self, self.sessionEpoch == epoch else { return }
                self.consume(chunk)
            }
            guard let self, self.sessionEpoch == epoch else { return }
            self.flushLineBuffer()
            self.handleExit()
        }

        do {
            try proc.run()
            process = proc
            stdinHandle = inPipe.fileHandleForWriting
            stdoutHandle = outHandle
        } catch {
            outHandle.readabilityHandler = nil
            continuation.finish()
            connecting = false
            self.error = "Could not start shell: \(error.localizedDescription)"
        }
    }

    func sendInput(_ data: String) {
        guard !data.isEmpty else { return }
        if !connected, !connecting, exitedRemotely || error != nil {
            if data == "\r" || data == "\n" || data == " " { connect() }
            return
        }
        guard connected else { return }
        sendJSON(["op": "input", "data": data])
    }

    func sendPaste(_ text: String) {
        guard !text.isEmpty, connected else { return }
        sendJSON(["op": "input", "data": terminal.formatPaste(text)])
    }

    func resize(cols: Int, rows: Int) {
        let c = max(10, cols)
        let r = max(2, rows)
        let before = (terminal.cols, terminal.rows)
        terminal.resize(cols: c, rows: r)
        if before != (terminal.cols, terminal.rows) {
            revision = terminal.renderRevision
        }
        guard connected || connecting, lastSentSize != (c, r) else { return }
        lastSentSize = (c, r)
        sendJSON(["op": "resize", "cols": c, "rows": r])
    }

    func sendCtrlC() {
        guard connected else { return }
        sendJSON(["op": "ctrl_c"])
    }

    func clearScrollback() {
        terminal.clearScrollbackAndScreen()
        revision = terminal.renderRevision
        if connected { sendJSON(["op": "input", "data": "\u{0c}"]) }
    }

    func stopForGuestHalt(paused: Bool = false) {
        disconnect(resetExitFlag: true)
        sshReady = false
        ip = nil
        remoteTitle = ""
        shellName = ""
        error = nil
        if paused { notePausedIfNeeded() } else { noteStoppedIfNeeded() }
    }

    private func writeLifecycleBanner(_ next: GuestLifecycleNotice, text: String) {
        guestNotice = next
        terminal.prepareForNewSession()
        terminal.feed("\u{1b}[2m[\(text)]\u{1b}[0m\r\n")
        revision = terminal.renderRevision
    }

    func notePausedIfNeeded() {
        guard guestNotice != .paused else { return }
        writeLifecycleBanner(.paused, text: "Virtual machine paused")
    }

    func noteStoppedIfNeeded() {
        guard guestNotice != .stopped else { return }
        writeLifecycleBanner(.stopped, text: "Virtual machine stopped")
    }

    func noteRunningIfNeeded() {
        switch guestNotice {
        case .none: return
        case .paused: writeLifecycleBanner(.none, text: "Virtual machine resumed")
        case .stopped: writeLifecycleBanner(.none, text: "Virtual machine started")
        }
    }

    func disconnect(resetExitFlag: Bool = true) {
        sessionEpoch += 1
        sendJSON(["op": "close"])
        stdoutHandle?.readabilityHandler = nil
        _ = try? stdinHandle?.close()
        _ = try? stdoutHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        streamContinuation?.finish()
        streamContinuation = nil
        readerTask?.cancel()
        readerTask = nil
        Self.terminateProcess(process)
        process = nil
        connecting = false
        connected = false
        shellName = ""
        if resetExitFlag { exitedRemotely = false }
    }

    private func sendJSON(_ payload: [String: Any]) {
        guard let handle = stdinHandle,
              var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(10)
        _ = try? handle.write(contentsOf: data)
    }

    private func consume(_ chunk: Data) {
        lineBuffer.append(chunk)
        while let newline = lineBuffer.firstIndex(of: 10) {
            let line = Data(lineBuffer.prefix(upTo: newline))
            lineBuffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let event = try? JSONDecoder().decode(WorkerEvent.self, from: line) else { continue }
            apply(event)
        }
    }

    private func apply(_ event: WorkerEvent) {
        switch event.event {
        case "shell":
            switch event.state {
            case "ready":
                connecting = false
                connected = true
                exitedRemotely = false
                sshReady = true
                error = nil
                if let resolved = event.ip, !resolved.isEmpty { ip = resolved }
                noteRunningIfNeeded()
                terminal.prepareForNewSession()
                revision = terminal.renderRevision
                let size = (terminal.cols, terminal.rows)
                sendJSON(["op": "resize", "cols": size.0, "rows": size.1])
                lastSentSize = size
            case "ip":
                if let resolved = event.ip, !resolved.isEmpty { ip = resolved }
            case "data":
                if let text = event.detail, !text.isEmpty {
                    terminal.feed(text)
                    let title = terminal.windowTitle
                    if title != remoteTitle { remoteTitle = title }
                    let name = terminal.shellName
                    if name != shellName { shellName = name }
                    revision = terminal.renderRevision
                }
            case "done":
                let wasConnected = connected
                connecting = false
                connected = false
                shellName = ""
                if wasConnected {
                    exitedRemotely = true
                    terminal.feed("\r\n\u{1b}[2m[Session ended — press Return to reconnect]\u{1b}[0m\r\n")
                    revision = terminal.renderRevision
                }
            default:
                break
            }
        case "error":
            connecting = false
            connected = false
            shellName = ""
            error = event.detail ?? "SSH connection failed."
        default:
            break
        }
    }

    private func flushLineBuffer() {
        guard !lineBuffer.isEmpty else { return }
        let tail = lineBuffer
        lineBuffer.removeAll(keepingCapacity: false)
        if let event = try? JSONDecoder().decode(WorkerEvent.self, from: tail) {
            apply(event)
        }
    }

    private func handleExit() {
        stdoutHandle?.readabilityHandler = nil
        _ = try? stdinHandle?.close()
        _ = try? stdoutHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        process = nil
        connecting = false
        connected = false
        shellName = ""
    }
}

// MARK: - Native AppKit Terminal Renderer & Input View

enum TerminalPalette {
    static let background = NSColor(srgbRed: 0.067, green: 0.071, blue: 0.086, alpha: 1.0)
    static let cursor     = NSColor(srgbRed: 0.820, green: 0.855, blue: 0.945, alpha: 0.92)
    static let selection  = NSColor(srgbRed: 0.255, green: 0.445, blue: 0.785, alpha: 0.38)
}

final class TerminalCanvasView: NSView {
    weak var session: ShellSession? {
        didSet {
            if session !== oldValue {
                scrollOffset = 0
                selectionAnchor = nil
                selectionEnd = nil
                syncGridMetrics()
                needsDisplay = true
            }
        }
    }
    var diskPath: String = ""
    var wantsAutoFocus = false

    private let regularFont: NSFont
    private let boldFont: NSFont
    private let italicFont: NSFont
    private let cellWidth: CGFloat
    private let cellHeight: CGFloat
    private let regularKern: CGFloat = 0
    private let boldKern: CGFloat
    private let italicKern: CGFloat
    private let textYOffset: CGFloat
    private let insetX: CGFloat = 14
    private let insetY: CGFloat = 10

    private var scrollOffset = 0
    private var scrollCarry: CGFloat = 0
    private var selectionAnchor: GridPos?
    private var selectionEnd: GridPos?
    private var lastObservedRevision: UInt64 = 0
    private var rowScratch: [vmm_vt_cell_t] = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        let size: CGFloat = 13
        let reg = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let bld = NSFont.monospacedSystemFont(ofSize: size, weight: .semibold)
        let itl = NSFontManager.shared.convert(reg, toHaveTrait: .italicFontMask)
        self.regularFont = reg
        self.boldFont = bld
        self.italicFont = itl
        let regSample = ("M" as NSString).size(withAttributes: [.font: reg])
        let bldSample = ("M" as NSString).size(withAttributes: [.font: bld])
        let itlSample = ("M" as NSString).size(withAttributes: [.font: itl])
        let cw = max(7, regSample.width)
        self.cellWidth = cw
        self.boldKern = cw - bldSample.width
        self.italicKern = cw - itlSample.width
        self.cellHeight = max(17, ceil(regSample.height + 2))
        self.textYOffset = floor((self.cellHeight - regSample.height) / 2)
        super.init(frame: frameRect)
        clipsToBounds = true
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = TerminalPalette.background.cgColor
    }

    required init?(coder: NSCoder) { nil }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        needsDisplay = true
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        needsDisplay = true
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        syncGridMetrics()
        focusIfRequested()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncGridMetrics()
    }

    func focusIfRequested() {
        guard wantsAutoFocus, let window, window.firstResponder !== self else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsAutoFocus, let win = self.window, win.firstResponder !== self else { return }
            win.makeFirstResponder(self)
        }
    }

    func notifyRevisionChanged(_ rev: UInt64) {
        guard rev != lastObservedRevision else { return }
        lastObservedRevision = rev
        if let buf = session?.terminal {
            let maxOff = buf.inAltScreen ? 0 : buf.scrollbackCount
            if scrollOffset > maxOff { scrollOffset = maxOff }
        }
        needsDisplay = true
    }

    private func syncGridMetrics() {
        guard bounds.width > 40, bounds.height > 30, let session else { return }
        let usableW = max(cellWidth * 10, bounds.width - insetX * 2)
        let usableH = max(cellHeight * 2, bounds.height - insetY * 2)
        let cols = max(20, Int(floor(usableW / cellWidth)))
        let rows = max(4, Int(floor(usableH / cellHeight)))
        DispatchQueue.main.async { [weak session] in
            session?.resize(cols: cols, rows: rows)
        }
    }

    private var hasSelection: Bool {
        guard let a = selectionAnchor, let b = selectionEnd else { return false }
        return a != b
    }

    private func selectedString() -> String {
        guard let buf = session?.terminal, let a = selectionAnchor, let b = selectionEnd, a != b else { return "" }
        return buf.text(from: a, to: b)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let clipRect = dirtyRect.intersection(bounds)
        guard !clipRect.isEmpty else { return }
        TerminalPalette.background.setFill()
        clipRect.fill()

        guard let session else { return }
        let buf = session.terminal
        let rows = buf.rows
        let cols = buf.cols
        let sbCount = buf.scrollbackCount
        let maxScroll = buf.inAltScreen ? 0 : sbCount
        let clampedOffset = min(max(0, scrollOffset), maxScroll)
        let topAbsLine = sbCount - clampedOffset

        let selRange: (GridPos, GridPos)? = {
            guard let a = selectionAnchor, let b = selectionEnd, a != b else { return nil }
            return (min(a, b), max(a, b))
        }()

        for visRow in 0..<rows {
            let rowY = insetY + CGFloat(visRow) * cellHeight
            let rowRect = NSRect(x: 0, y: rowY, width: bounds.width, height: cellHeight)
            if !rowRect.intersects(clipRect) { continue }

            let absLine = topAbsLine + visRow
            let count = min(cols, buf.copyRawLine(at: absLine, into: &rowScratch))
            guard count > 0 else { continue }

            // 1. Non-default cell backgrounds (pre-resolved by Rust)
            var c = 0
            while c < count {
                let bgRGBA = rowScratch[c].resolved_bg
                if bgRGBA != 0 {
                    var end = c + 1
                    while end < count, rowScratch[end].resolved_bg == bgRGBA { end += 1 }
                    RustBridge.colorFromRGBA(bgRGBA).setFill()
                    NSRect(
                        x: insetX + CGFloat(c) * cellWidth,
                        y: rowY,
                        width: CGFloat(end - c) * cellWidth,
                        height: cellHeight
                    ).fill()
                    c = end
                } else {
                    c += 1
                }
            }

            // 2. Selection highlight
            if let (selLo, selHi) = selRange, absLine >= selLo.line, absLine <= selHi.line {
                let s0 = absLine == selLo.line ? max(0, min(selLo.col, cols)) : 0
                let s1 = absLine == selHi.line ? max(0, min(selHi.col, cols)) : cols
                if s1 > s0 {
                    TerminalPalette.selection.setFill()
                    NSRect(
                        x: insetX + CGFloat(s0) * cellWidth,
                        y: rowY,
                        width: CGFloat(s1 - s0) * cellWidth,
                        height: cellHeight
                    ).fill()
                }
            }

            // 3. Foreground glyphs
            var idx = 0
            while idx < count {
                let cell = rowScratch[idx]
                let hidden = cell.style & 32 != 0
                let underline = cell.style & 8 != 0
                if cell.continuation != 0 || (cell.codepoint == 0x20 && cell.has_extra == 0) || hidden {
                    if cell.continuation == 0 && underline {
                        drawUnderline(colStart: idx, colCount: 1, rowY: rowY, rgba: cell.resolved_fg)
                    }
                    idx += 1
                    continue
                }
                let attrs = textAttributes(style: cell.style, fgRGBA: cell.resolved_fg)
                let font = (attrs[.font] as? NSFont) ?? regularFont
                let dy = textYOffset + (regularFont.ascender - font.ascender)
                if cell.has_extra == 0, cell.codepoint >= 0x20, cell.codepoint <= 0x7E {
                    var runEnd = idx + 1
                    var bytes = [UInt8(cell.codepoint)]
                    while runEnd < count {
                        let next = rowScratch[runEnd]
                        if next.continuation == 0,
                           next.has_extra == 0,
                           next.style == cell.style,
                           next.resolved_fg == cell.resolved_fg,
                           next.codepoint >= 0x20, next.codepoint <= 0x7E {
                            bytes.append(UInt8(next.codepoint))
                            runEnd += 1
                        } else {
                            break
                        }
                    }
                    let runStr = String(decoding: bytes, as: UTF8.self)
                    (runStr as NSString).draw(at: NSPoint(x: insetX + CGFloat(idx) * cellWidth, y: rowY + dy), withAttributes: attrs)
                    if underline {
                        drawUnderline(colStart: idx, colCount: runEnd - idx, rowY: rowY, rgba: cell.resolved_fg)
                    }
                    idx = runEnd
                } else {
                    let span = (idx + 1 < count && rowScratch[idx + 1].continuation != 0) ? 2 : 1
                    let ch = buf.grapheme(at: absLine, col: idx, raw: cell)
                    (String(ch) as NSString).draw(at: NSPoint(x: insetX + CGFloat(idx) * cellWidth, y: rowY + dy), withAttributes: attrs)
                    if underline {
                        drawUnderline(colStart: idx, colCount: span, rowY: rowY, rgba: cell.resolved_fg)
                    }
                    idx += span
                }
            }
        }

        // 4. Cursor
        if clampedOffset == 0, session.connected, buf.cursorVisible {
            let curRow = buf.cursorRow
            let curCol = buf.cursorCol
            let cursorAbs = sbCount + curRow
            let rowLen = buf.copyRawLine(at: cursorAbs, into: &rowScratch)
            let span: Int = (curCol + 1 < rowLen && rowScratch[curCol + 1].continuation != 0) ? 2 : 1
            let cx = insetX + CGFloat(curCol) * cellWidth
            let cy = insetY + CGFloat(curRow) * cellHeight
            let cursorRect = NSRect(x: cx, y: cy + 1, width: cellWidth * CGFloat(span), height: cellHeight - 2)
            let isFocused = (window?.firstResponder === self) && (window?.isKeyWindow ?? false)
            if isFocused {
                TerminalPalette.cursor.setFill()
                cursorRect.fill()
                if curCol < rowLen {
                    let under = rowScratch[curCol]
                    if (under.codepoint != 0x20 || under.has_extra != 0) && (under.style & 32 == 0) {
                        let cFont = (under.style & 1 != 0) ? boldFont : ((under.style & 4 != 0) ? italicFont : regularFont)
                        let dy = textYOffset + (regularFont.ascender - cFont.ascender)
                        let ch = buf.grapheme(at: cursorAbs, col: curCol, raw: under)
                        (String(ch) as NSString).draw(at: NSPoint(x: cx, y: cy + dy), withAttributes: [
                            .font: cFont,
                            .foregroundColor: TerminalPalette.background,
                        ])
                    }
                }
            } else {
                TerminalPalette.cursor.setStroke()
                let path = NSBezierPath(rect: cursorRect.insetBy(dx: 0.5, dy: 0.5))
                path.lineWidth = 1.0
                path.stroke()
            }
        }

        // 5. Scrollback indicator pill
        if clampedOffset > 0, maxScroll > 0 {
            let trackH = bounds.height - 16
            let knobH = max(24, trackH * (CGFloat(rows) / CGFloat(maxScroll + rows)))
            let knobY = 8 + (trackH - knobH) * (1.0 - CGFloat(clampedOffset) / CGFloat(maxScroll))
            NSColor.white.withAlphaComponent(0.24).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: bounds.width - 7, y: knobY, width: 4, height: knobH),
                xRadius: 2,
                yRadius: 2
            ).fill()
        }
    }

    private func textAttributes(style: UInt8, fgRGBA: UInt32) -> [NSAttributedString.Key: Any] {
        let bold = style & 1 != 0
        let italic = style & 4 != 0
        let font: NSFont = bold ? boldFont : (italic ? italicFont : regularFont)
        let kern: CGFloat = bold ? boldKern : (italic ? italicKern : regularKern)
        return [
            .font: font,
            .foregroundColor: RustBridge.colorFromRGBA(fgRGBA),
            .kern: kern,
        ]
    }

    private func drawUnderline(colStart: Int, colCount: Int, rowY: CGFloat, rgba: UInt32) {
        RustBridge.colorFromRGBA(rgba).setFill()
        NSRect(
            x: insetX + CGFloat(colStart) * cellWidth,
            y: rowY + cellHeight - 2,
            width: CGFloat(colCount) * cellWidth,
            height: 1
        ).fill()
    }

    // MARK: Keyboard & Shortcuts

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command,
              window?.firstResponder === self,
              let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        switch chars {
        case "c":
            guard hasSelection else { return false }
            copySelection()
            return true
        case "v":
            pasteClipboard()
            return true
        case "k":
            clearTerminal()
            return true
        case "a":
            selectAllTerminal()
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let session else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }
        if scrollOffset != 0 {
            scrollOffset = 0
            needsDisplay = true
        }
        if selectionAnchor != nil {
            selectionAnchor = nil
            selectionEnd = nil
            needsDisplay = true
        }
        let seq = session.terminal.encodeKey(event: event)
        if !seq.isEmpty {
            session.sendInput(seq)
        }
    }

    // MARK: Mouse Selection, Scrollback, Context Menu

    private func gridPosition(for event: NSEvent) -> GridPos {
        let local = convert(event.locationInWindow, from: nil)
        let buf = session?.terminal
        let cols = buf?.cols ?? 80
        let rows = buf?.rows ?? 24
        let sbCount = buf?.scrollbackCount ?? 0
        let clampedOffset = min(max(0, scrollOffset), (buf?.inAltScreen == true) ? 0 : sbCount)
        let topAbs = sbCount - clampedOffset
        let visRow = max(0, min(rows - 1, Int(floor((local.y - insetY) / cellHeight))))
        let col = max(0, min(cols, Int(round((local.x - insetX) / cellWidth))))
        return GridPos(line: topAbs + visRow, col: col)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pos = gridPosition(for: event)
        if event.clickCount == 3, let buf = session?.terminal {
            selectionAnchor = GridPos(line: pos.line, col: 0)
            selectionEnd = GridPos(line: pos.line, col: buf.cols)
        } else if event.clickCount == 2, let cells = session?.terminal.line(at: pos.line), !cells.isEmpty {
            let c = min(max(0, pos.col), cells.count - 1)
            var left = c
            var right = c + 1
            let isWord = { (ch: Character) -> Bool in !ch.isWhitespace }
            if isWord(cells[c].ch) {
                while left > 0, isWord(cells[left - 1].ch) { left -= 1 }
                while right < cells.count, isWord(cells[right].ch) { right += 1 }
            }
            selectionAnchor = GridPos(line: pos.line, col: left)
            selectionEnd = GridPos(line: pos.line, col: right)
        } else {
            selectionAnchor = pos
            selectionEnd = pos
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        selectionEnd = gridPosition(for: event)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard let session else { return }
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
        scrollCarry += dy
        let step: CGFloat = 18
        let lines = Int(scrollCarry / step)
        guard lines != 0 else { return }
        scrollCarry -= CGFloat(lines) * step

        if session.terminal.inAltScreen {
            let key = lines > 0
                ? (session.terminal.applicationCursorKeys ? "\u{1b}OA" : "\u{1b}[A")
                : (session.terminal.applicationCursorKeys ? "\u{1b}OB" : "\u{1b}[B")
            session.sendInput(String(repeating: key, count: min(abs(lines), 5)))
        } else {
            let maxOff = session.terminal.scrollbackCount
            let next = min(max(0, scrollOffset + lines), maxOff)
            if next != scrollOffset {
                scrollOffset = next
                needsDisplay = true
            } else {
                nextResponder?.scrollWheel(with: event)
            }
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let add = { (title: String, action: Selector, key: String, enabled: Bool) in
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add("Copy", #selector(copySelection), "c", hasSelection)
        add("Paste", #selector(pasteClipboard), "v", session?.connected == true)
        add("Select All", #selector(selectAllTerminal), "a", true)
        menu.addItem(.separator())
        add("Clear Scrollback", #selector(clearTerminal), "k", true)
        if let ip = session?.ip, !ip.isEmpty, !diskPath.isEmpty {
            menu.addItem(.separator())
            add("Copy SSH Command", #selector(copySSHCommand), "", true)
        }
        return menu
    }

    @objc private func copySelection() {
        let text = selectedString()
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func pasteClipboard() {
        guard let session, let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
        scrollOffset = 0
        session.sendPaste(str)
    }

    @objc private func selectAllTerminal() {
        guard let buf = session?.terminal else { return }
        selectionAnchor = GridPos(line: 0, col: 0)
        selectionEnd = GridPos(line: buf.totalLines - 1, col: buf.cols)
        needsDisplay = true
    }

    @objc private func clearTerminal() {
        guard let session else { return }
        scrollOffset = 0
        selectionAnchor = nil
        selectionEnd = nil
        session.clearScrollback()
    }

    @objc private func copySSHCommand() {
        guard let ip = session?.ip, !ip.isEmpty, !diskPath.isEmpty else { return }
        let cmd = GuestSSH.commandString(beside: URL(fileURLWithPath: diskPath), ip: ip)
        guard !cmd.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }
}

struct TerminalSurface: NSViewRepresentable {
    @ObservedObject var slot: ShellSlot
    var disk: String
    var active: Bool
    var revision: UInt64

    func makeNSView(context: Context) -> TerminalCanvasView {
        let view = TerminalCanvasView()
        view.session = slot.session
        view.diskPath = disk
        view.wantsAutoFocus = active
        view.notifyRevisionChanged(revision)
        return view
    }

    func updateNSView(_ nsView: TerminalCanvasView, context: Context) {
        nsView.session = slot.session
        nsView.diskPath = disk
        nsView.wantsAutoFocus = active
        nsView.notifyRevisionChanged(revision)
        if active { nsView.focusIfRequested() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalCanvasView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let height = proposal.height, height.isFinite, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
}

// MARK: - Right-Side Panel Interactive SSH Shell Pane

struct MachineShellPane: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var ip: String? = nil
    var sshReady: Bool = false
    var active: Bool = true
    @ObservedObject var slot: ShellSlot

    private var shell: ShellSession { slot.session }
    private var activeIP: String? { GuestSSH.activeIP(running: running, paused: paused, primary: ip, fallback: shell.ip) }
    private var canSSH: Bool { running && !paused && (shell.connected || sshReady || shell.sshReady) }

    var body: some View {
        ZStack {
            Color(nsColor: TerminalPalette.background)

            TerminalSurface(
                slot: slot,
                disk: disk,
                active: running && active && (shell.connected || shell.exitedRemotely),
                revision: shell.revision
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if running && !shell.connected && !shell.exitedRemotely && shell.terminal.plainText().isEmpty {
                connectingOverlay
            } else if running, let err = shell.error, !shell.connected {
                errorBanner(err)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onAppear { syncForDisk(disk) }
        .onChange(of: disk) { _, next in syncForDisk(next) }
        .onChange(of: running) { _, isRunning in
            if isRunning {
                shell.noteRunningIfNeeded()
                shell.syncMachineAddress(disk: disk, ip: ip, sshReady: sshReady, autoConnect: active)
            } else {
                shell.stopForGuestHalt(paused: paused)
            }
        }
        .onChange(of: paused) { _, isPaused in
            if !running { shell.stopForGuestHalt(paused: isPaused) }
        }
        .onChange(of: ip) { _, nextIP in
            if running { shell.syncMachineAddress(disk: disk, ip: nextIP, sshReady: sshReady, autoConnect: active) }
        }
        .onChange(of: sshReady) { _, ready in
            if running { shell.syncMachineAddress(disk: disk, ip: ip, sshReady: ready, autoConnect: active) }
        }
        .onChange(of: active) { _, isActive in
            guard isActive, running else { return }
            if canSSH, !shell.connected, !shell.connecting, !shell.exitedRemotely {
                shell.connect(disk: disk, ip: activeIP)
            } else if !shell.connected, !shell.connecting {
                shell.refreshIP(running: true, autoConnect: true)
            }
        }
    }

    private func syncForDisk(_ targetDisk: String) {
        if !running {
            if paused { shell.notePausedIfNeeded() } else { shell.noteStoppedIfNeeded() }
        }
        shell.syncMachineAddress(disk: targetDisk, ip: ip, sshReady: sshReady, autoConnect: active && running)
    }

    private var connectingOverlay: some View {
        VStack(spacing: 10) {
            if let err = shell.error {
                Text(err)
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button("Reconnect") { shell.connect(disk: disk, ip: nil) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .colorScheme(.dark)
                Text(shell.connecting ? "Connecting over SSH…" : "Waiting for SSH…")
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.65))
            }
        }
        .padding(20)
    }

    private func errorBanner(_ message: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(2)
                Spacer()
                Button("Reconnect") { shell.connect(disk: disk, ip: nil) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .environment(\.colorScheme, .dark)
            .padding(10)
        }
    }
}
