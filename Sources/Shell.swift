import SwiftUI
import Combine
import AppKit
import Darwin

// MARK: - VT100 / ANSI Terminal Screen Buffer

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
    var line: Int // Absolute line index into (scrollback + grid)
    var col: Int

    static func < (lhs: GridPos, rhs: GridPos) -> Bool {
        if lhs.line != rhs.line { return lhs.line < rhs.line }
        return lhs.col < rhs.col
    }
}

/// Pure, deterministic VT100 / xterm-256color / TrueColor terminal state machine.
/// Supports colors, cursor positioning, scroll regions (`DECSTBM`), DEC box-drawing graphics,
/// alternate screen (`vim`, `htop`, `nano`, `less`), bracketed paste, and 3,000-line scrollback.
final class TerminalBuffer {
    static let maxScrollback = 3_000

    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var grid: [[TermCell]]
    private(set) var scrollback: [[TermCell]] = []

    private(set) var cursorRow = 0
    private(set) var cursorCol = 0
    private(set) var cursorVisible = true
    private(set) var applicationCursorKeys = false
    private(set) var bracketedPaste = false
    private(set) var inAltScreen = false
    private(set) var windowTitle = ""
    private(set) var renderRevision: UInt64 = 0
    var onReply: ((String) -> Void)?

    private var autoWrap = true
    private var originMode = false
    private var wrapPending = false
    private var scrollTop = 0
    private var scrollBottom: Int
    private var curFG: TermColor = .defaultFG
    private var curBG: TermColor = .defaultBG
    private var curStyle: TermStyle = []
    private var g0Graphics = false
    private var g1Graphics = false
    private var useG1 = false

    private struct SavedCursor {
        var row = 0
        var col = 0
        var fg: TermColor = .defaultFG
        var bg: TermColor = .defaultBG
        var style: TermStyle = []
        var g0Graphics = false
        var g1Graphics = false
        var useG1 = false
        var wrapPending = false
    }

    private var savedPrimary = SavedCursor()
    private var savedAlt = SavedCursor()
    private var primaryBackup: [[TermCell]]?

    private enum ParseState {
        case ground
        case escape
        case charsetG0
        case charsetG1
        case csi
        case osc
        case oscEscape
    }

    private var state: ParseState = .ground
    private var csiPrivate: Character?
    private var csiParams = ""
    private var oscBuffer = ""

    init(cols: Int = 100, rows: Int = 28) {
        let c = max(10, cols)
        let r = max(2, rows)
        self.cols = c
        self.rows = r
        self.scrollBottom = r - 1
        self.grid = Array(repeating: Array(repeating: .blank, count: c), count: r)
    }

    var totalLines: Int { scrollback.count + rows }

    func line(at absoluteIndex: Int) -> [TermCell]? {
        if absoluteIndex < 0 { return nil }
        if absoluteIndex < scrollback.count {
            return scrollback[absoluteIndex]
        }
        let r = absoluteIndex - scrollback.count
        guard r >= 0, r < rows else { return nil }
        return grid[r]
    }

    func plainText() -> String {
        var lines: [String] = []
        lines.reserveCapacity(scrollback.count + rows)
        for row in scrollback {
            lines.append(Self.trimmedLine(row))
        }
        for row in grid {
            lines.append(Self.trimmedLine(row))
        }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    func text(from start: GridPos, to end: GridPos) -> String {
        let lo = min(start, end)
        let hi = max(start, end)
        guard lo.line <= hi.line else { return "" }
        var pieces: [String] = []
        for lineIdx in lo.line...hi.line {
            guard let cells = line(at: lineIdx) else { continue }
            let c0 = lineIdx == lo.line ? max(0, min(lo.col, cells.count)) : 0
            let c1 = lineIdx == hi.line ? max(0, min(hi.col, cells.count)) : cells.count
            if c0 <= c1, c0 < cells.count {
                let slice = String(cells[c0..<min(c1, cells.count)].compactMap { $0.isContinuation ? nil : $0.ch })
                pieces.append(lineIdx == hi.line ? slice : slice.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
            } else {
                pieces.append("")
            }
        }
        return pieces.joined(separator: "\n")
    }

    private static func trimmedLine(_ cells: [TermCell]) -> String {
        var end = cells.count
        while end > 0, cells[end - 1].ch == " " && !cells[end - 1].isContinuation {
            end -= 1
        }
        return end == 0 ? "" : String(cells[0..<end].compactMap { $0.isContinuation ? nil : $0.ch })
    }

    func clearScrollbackAndScreen() {
        scrollback.removeAll()
        for r in 0..<rows {
            grid[r] = Array(repeating: blankCell(), count: cols)
        }
        cursorRow = 0
        cursorCol = 0
        wrapPending = false
        bump()
    }

    func reset() {
        scrollback.removeAll()
        primaryBackup = nil
        inAltScreen = false
        cursorRow = 0
        cursorCol = 0
        cursorVisible = true
        applicationCursorKeys = false
        bracketedPaste = false
        autoWrap = true
        originMode = false
        wrapPending = false
        scrollTop = 0
        scrollBottom = rows - 1
        curFG = .defaultFG
        curBG = .defaultBG
        curStyle = []
        g0Graphics = false
        g1Graphics = false
        useG1 = false
        windowTitle = ""
        state = .ground
        csiPrivate = nil
        csiParams = ""
        oscBuffer = ""
        grid = Array(repeating: Array(repeating: .blank, count: cols), count: rows)
        bump()
    }

    func resize(cols newCols: Int, rows newRows: Int) {
        let c = max(10, newCols)
        let r = max(2, newRows)
        guard c != cols || r != rows else { return }

        if !inAltScreen, r < rows, cursorRow >= r {
            let shift = min(cursorRow - (r - 1), rows - r)
            for i in 0..<shift {
                appendScrollback(grid[i])
            }
            grid.removeFirst(shift)
            cursorRow -= shift
        }

        var resized: [[TermCell]] = []
        resized.reserveCapacity(r)
        for rowIdx in 0..<r {
            if rowIdx < grid.count {
                var row = grid[rowIdx]
                if row.count < c {
                    row.append(contentsOf: repeatElement(.blank, count: c - row.count))
                } else if row.count > c {
                    row = Array(row.prefix(c))
                }
                resized.append(row)
            } else {
                resized.append(Array(repeating: .blank, count: c))
            }
        }

        if let backup = primaryBackup {
            var resizedBackup: [[TermCell]] = []
            for rowIdx in 0..<r {
                if rowIdx < backup.count {
                    var row = backup[rowIdx]
                    if row.count < c {
                        row.append(contentsOf: repeatElement(.blank, count: c - row.count))
                    } else if row.count > c {
                        row = Array(row.prefix(c))
                    }
                    resizedBackup.append(row)
                } else {
                    resizedBackup.append(Array(repeating: .blank, count: c))
                }
            }
            primaryBackup = resizedBackup
        }

        cols = c
        rows = r
        grid = resized
        scrollTop = 0
        scrollBottom = r - 1
        cursorRow = min(max(0, cursorRow), r - 1)
        cursorCol = min(max(0, cursorCol), c - 1)
        wrapPending = false
        bump()
    }

    func feed(_ text: String) {
        guard !text.isEmpty else { return }
        for scalar in text.unicodeScalars {
            process(scalar)
        }
        bump()
    }

    private func bump() {
        renderRevision &+= 1
    }

    private func blankCell() -> TermCell {
        TermCell(ch: " ", fg: curFG, bg: curBG, style: [])
    }

    private func appendScrollback(_ row: [TermCell]) {
        guard !inAltScreen else { return }
        scrollback.append(row)
        if scrollback.count > Self.maxScrollback {
            scrollback.removeFirst(scrollback.count - Self.maxScrollback)
        }
    }

    private func process(_ scalar: UnicodeScalar) {
        let v = scalar.value
        // C0 controls are processed even mid-CSI in standard VT100 (except inside OSC).
        if state != .osc && state != .oscEscape {
            switch v {
            case 0x00, 0x07: // NUL, BEL
                return
            case 0x08: // BS
                wrapPending = false
                cursorCol = max(0, cursorCol - 1)
                return
            case 0x09: // HT
                wrapPending = false
                let next = ((cursorCol / 8) + 1) * 8
                cursorCol = min(cols - 1, next)
                return
            case 0x0A, 0x0B, 0x0C: // LF, VT, FF
                wrapPending = false
                lineFeed()
                return
            case 0x0D: // CR
                wrapPending = false
                cursorCol = 0
                return
            case 0x0E: // SO (shift out -> G1)
                useG1 = true
                return
            case 0x0F: // SI (shift in -> G0)
                useG1 = false
                return
            case 0x1B: // ESC
                state = .escape
                csiPrivate = nil
                csiParams.removeAll(keepingCapacity: true)
                return
            default:
                break
            }
        }

        switch state {
        case .ground:
            if v == 0x7F {
                return
            }
            if v >= 0x20 {
                putScalar(scalar)
            }
        case .escape:
            switch scalar {
            case "[":
                state = .csi
                csiPrivate = nil
                csiParams.removeAll(keepingCapacity: true)
            case "]":
                state = .osc
                oscBuffer.removeAll(keepingCapacity: true)
            case "(":
                state = .charsetG0
            case ")":
                state = .charsetG1
            case "7":
                saveCursor()
                state = .ground
            case "8":
                restoreCursor()
                state = .ground
            case "D":
                wrapPending = false
                lineFeed()
                state = .ground
            case "E":
                wrapPending = false
                cursorCol = 0
                lineFeed()
                state = .ground
            case "M":
                wrapPending = false
                reverseIndex()
                state = .ground
            case "c":
                reset()
                state = .ground
            case "=", ">":
                state = .ground
            default:
                state = .ground
            }
        case .charsetG0:
            g0Graphics = (scalar == "0")
            state = .ground
        case .charsetG1:
            g1Graphics = (scalar == "0")
            state = .ground
        case .csi:
            if csiParams.isEmpty && csiPrivate == nil && (scalar == "?" || scalar == ">" || scalar == "!") {
                csiPrivate = Character(scalar)
            } else if v >= 0x30 && v <= 0x3F {
                if csiParams.count < 64 {
                    csiParams.unicodeScalars.append(scalar)
                }
            } else if v >= 0x20 && v <= 0x2F {
                // Intermediate bytes (space..slash)
                if csiParams.count < 64 {
                    csiParams.unicodeScalars.append(scalar)
                }
            } else if v >= 0x40 && v <= 0x7E {
                dispatchCSI(final: Character(scalar))
                state = .ground
            } else {
                state = .ground
            }
        case .osc:
            if v == 0x07 {
                finishOSC()
                state = .ground
            } else if v == 0x1B {
                state = .oscEscape
            } else if oscBuffer.count < 512 {
                oscBuffer.unicodeScalars.append(scalar)
            }
        case .oscEscape:
            if scalar == "\\" {
                finishOSC()
            }
            state = .ground
        }
    }

    private func clearDamagedWideCell(row: Int, col: Int) {
        guard row >= 0, row < rows, col >= 0, col < cols else { return }
        if grid[row][col].isContinuation {
            grid[row][col] = blankCell()
            if col > 0 {
                grid[row][col - 1] = blankCell()
            }
        } else if col + 1 < cols, grid[row][col + 1].isContinuation {
            grid[row][col + 1] = blankCell()
        }
    }

    private func putScalar(_ scalar: UnicodeScalar) {
        let graphicsActive = useG1 ? g1Graphics : g0Graphics
        if !graphicsActive && Self.isZeroWidth(scalar) {
            let targetCol: Int? = wrapPending
                ? (cols > 0 ? cols - 1 : nil)
                : (cursorCol > 0 ? cursorCol - 1 : nil)
            if var col = targetCol, col >= 0, col < cols {
                if grid[cursorRow][col].isContinuation, col > 0 {
                    col -= 1
                }
                var combined = String(grid[cursorRow][col].ch)
                combined.unicodeScalars.append(scalar)
                if let ch = combined.first {
                    grid[cursorRow][col].ch = ch
                }
            }
            return
        }

        let raw = Character(scalar)
        let mapped = graphicsActive ? Self.decGraphics(raw) : raw
        let wide = !graphicsActive && Self.isWide(scalar) && cols >= 2

        if wrapPending {
            wrapPending = false
            cursorCol = 0
            lineFeed()
        }
        if wide && cursorCol + 1 >= cols {
            clearDamagedWideCell(row: cursorRow, col: cursorCol)
            grid[cursorRow][cursorCol] = blankCell()
            if autoWrap {
                cursorCol = 0
                lineFeed()
            } else {
                return
            }
        }

        clearDamagedWideCell(row: cursorRow, col: cursorCol)
        grid[cursorRow][cursorCol] = TermCell(
            ch: mapped,
            fg: curFG,
            bg: curBG,
            style: curStyle
        )
        if wide {
            clearDamagedWideCell(row: cursorRow, col: cursorCol + 1)
            grid[cursorRow][cursorCol + 1] = TermCell(
                ch: " ",
                fg: curFG,
                bg: curBG,
                style: curStyle,
                isContinuation: true
            )
            if cursorCol + 2 < cols {
                cursorCol += 2
            } else if autoWrap {
                cursorCol = cols - 1
                wrapPending = true
            }
        } else if cursorCol + 1 < cols {
            cursorCol += 1
        } else if autoWrap {
            wrapPending = true
        }
    }

    private static func isZeroWidth(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x0300...0x036F).contains(v)
            || (0x1AB0...0x1AFF).contains(v)
            || (0x1DC0...0x1DFF).contains(v)
            || (0x20D0...0x20FF).contains(v)
            || v == 0x200B || v == 0x200C || v == 0x200D
            || (0xFE00...0xFE0F).contains(v)
            || (0xFE20...0xFE2F).contains(v)
            || (0xE0100...0xE01EF).contains(v)
    }

    private static func isWide(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x1100...0x115F).contains(v)
            || (0x2E80...0x303E).contains(v)
            || (0x3041...0x33BF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE19).contains(v)
            || (0xFE30...0xFE6F).contains(v)
            || (0xFF01...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F300...0x1FAFF).contains(v)
            || (0x20000...0x3FFFD).contains(v)
    }

    private static func decGraphics(_ ch: Character) -> Character {
        switch ch {
        case "j": return "┘"
        case "k": return "┐"
        case "l": return "┌"
        case "m": return "└"
        case "n": return "┼"
        case "q": return "─"
        case "t": return "├"
        case "u": return "┤"
        case "v": return "┴"
        case "w": return "┬"
        case "x": return "│"
        case "a": return "▒"
        case "`": return "◆"
        case "f": return "°"
        case "g": return "±"
        case "~": return "·"
        default:  return ch
        }
    }

    private func lineFeed() {
        if cursorRow == scrollBottom {
            scrollUpRegion(lines: 1, captureScrollback: scrollTop == 0)
        } else if cursorRow + 1 < rows {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        if cursorRow == scrollTop {
            scrollDownRegion(lines: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUpRegion(lines count: Int, captureScrollback: Bool) {
        let top = max(0, min(scrollTop, rows - 1))
        let bot = max(top, min(scrollBottom, rows - 1))
        let span = bot - top + 1
        let n = max(1, min(count, span))
        for _ in 0..<n {
            let removed = grid.remove(at: top)
            if captureScrollback {
                appendScrollback(removed)
            }
            grid.insert(Array(repeating: blankCell(), count: cols), at: bot)
        }
    }

    private func scrollDownRegion(lines count: Int) {
        let top = max(0, min(scrollTop, rows - 1))
        let bot = max(top, min(scrollBottom, rows - 1))
        let span = bot - top + 1
        let n = max(1, min(count, span))
        for _ in 0..<n {
            grid.remove(at: bot)
            grid.insert(Array(repeating: blankCell(), count: cols), at: top)
        }
    }

    private func saveCursor() {
        let snap = SavedCursor(
            row: cursorRow,
            col: cursorCol,
            fg: curFG,
            bg: curBG,
            style: curStyle,
            g0Graphics: g0Graphics,
            g1Graphics: g1Graphics,
            useG1: useG1,
            wrapPending: wrapPending
        )
        if inAltScreen { savedAlt = snap } else { savedPrimary = snap }
    }

    private func restoreCursor() {
        let snap = inAltScreen ? savedAlt : savedPrimary
        cursorRow = min(max(0, snap.row), rows - 1)
        cursorCol = min(max(0, snap.col), cols - 1)
        curFG = snap.fg
        curBG = snap.bg
        curStyle = snap.style
        g0Graphics = snap.g0Graphics
        g1Graphics = snap.g1Graphics
        useG1 = snap.useG1
        wrapPending = snap.wrapPending
    }

    private func enterAltScreen(clear: Bool) {
        guard !inAltScreen else { return }
        saveCursor()
        primaryBackup = grid
        inAltScreen = true
        originMode = false
        scrollTop = 0
        scrollBottom = rows - 1
        if clear {
            grid = Array(repeating: Array(repeating: .blank, count: cols), count: rows)
            cursorRow = 0
            cursorCol = 0
            wrapPending = false
        }
    }

    private func leaveAltScreen() {
        guard inAltScreen else { return }
        if let backup = primaryBackup {
            grid = backup
            primaryBackup = nil
        }
        inAltScreen = false
        originMode = false
        scrollTop = 0
        scrollBottom = rows - 1
        restoreCursor()
    }

    private func finishOSC() {
        guard let semi = oscBuffer.firstIndex(of: ";") else { return }
        let code = oscBuffer[..<semi]
        let payload = String(oscBuffer[oscBuffer.index(after: semi)...])
        if code == "0" || code == "2" {
            windowTitle = payload
        }
    }

    private func parseNums() -> [Int] {
        if csiParams.isEmpty { return [] }
        return csiParams.split(separator: ";", omittingEmptySubsequences: false).map { part in
            let head = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            return Int(head) ?? 0
        }
    }

    private func parseSGRGroups() -> [[Int]] {
        if csiParams.isEmpty { return [[0]] }
        return csiParams.split(separator: ";", omittingEmptySubsequences: false).map { group in
            group.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        }
    }

    private func dispatchCSI(final: Character) {
        let nums = parseNums()
        let p0 = nums.first ?? 0

        if csiPrivate == ">" {
            if final == "c" && (nums.isEmpty || p0 == 0) {
                onReply?("\u{1b}[>0;10;1c")
            }
            return
        }

        if csiPrivate == "?" {
            let enable = (final == "h")
            guard final == "h" || final == "l" else { return }
            for mode in nums {
                switch mode {
                case 1:
                    applicationCursorKeys = enable
                case 6:
                    originMode = enable
                    wrapPending = false
                    cursorRow = originMode ? scrollTop : 0
                    cursorCol = 0
                case 7:
                    autoWrap = enable
                case 25:
                    cursorVisible = enable
                case 47, 1047, 1049:
                    if enable { enterAltScreen(clear: true) } else { leaveAltScreen() }
                case 2004:
                    bracketedPaste = enable
                default:
                    break
                }
            }
            return
        }
        guard csiPrivate == nil else { return }

        switch final {
        case "A": // CUU
            wrapPending = false
            let n = max(1, p0)
            let floor = cursorRow >= scrollTop ? scrollTop : 0
            cursorRow = max(floor, cursorRow - n)
        case "B": // CUD
            wrapPending = false
            let n = max(1, p0)
            let ceil = cursorRow <= scrollBottom ? scrollBottom : rows - 1
            cursorRow = min(ceil, cursorRow + n)
        case "C": // CUF
            wrapPending = false
            cursorCol = min(cols - 1, cursorCol + max(1, p0))
        case "D": // CUB
            wrapPending = false
            cursorCol = max(0, cursorCol - max(1, p0))
        case "E": // CNL
            wrapPending = false
            cursorCol = 0
            cursorRow = min(rows - 1, cursorRow + max(1, p0))
        case "F": // CPL
            wrapPending = false
            cursorCol = 0
            cursorRow = max(0, cursorRow - max(1, p0))
        case "G", "`": // CHA
            wrapPending = false
            cursorCol = min(cols - 1, max(0, max(1, p0) - 1))
        case "d": // VPA
            wrapPending = false
            cursorRow = min(rows - 1, max(0, max(1, p0) - 1))
        case "H", "f": // CUP
            wrapPending = false
            let rRel = max(1, nums.count >= 1 ? nums[0] : 1) - 1
            let c = max(1, nums.count >= 2 ? nums[1] : 1) - 1
            let rBase = originMode ? scrollTop : 0
            let rLimit = originMode ? scrollBottom : rows - 1
            cursorRow = min(rLimit, max(rBase, rBase + rRel))
            cursorCol = min(cols - 1, max(0, c))
        case "J": // ED
            wrapPending = false
            let blank = blankCell()
            switch p0 {
            case 0:
                for c in cursorCol..<cols { grid[cursorRow][c] = blank }
                if cursorRow + 1 < rows {
                    for r in (cursorRow + 1)..<rows {
                        grid[r] = Array(repeating: blank, count: cols)
                    }
                }
            case 1:
                if cursorRow > 0 {
                    for r in 0..<cursorRow {
                        grid[r] = Array(repeating: blank, count: cols)
                    }
                }
                for c in 0...cursorCol { grid[cursorRow][c] = blank }
            case 2:
                for r in 0..<rows {
                    grid[r] = Array(repeating: blank, count: cols)
                }
            case 3:
                scrollback.removeAll()
                for r in 0..<rows {
                    grid[r] = Array(repeating: blank, count: cols)
                }
            default:
                break
            }
        case "K": // EL
            wrapPending = false
            let blank = blankCell()
            switch p0 {
            case 0:
                for c in cursorCol..<cols { grid[cursorRow][c] = blank }
            case 1:
                for c in 0...cursorCol { grid[cursorRow][c] = blank }
            case 2:
                grid[cursorRow] = Array(repeating: blank, count: cols)
            default:
                break
            }
        case "L": // IL
            guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
            wrapPending = false
            let n = min(max(1, p0), scrollBottom - cursorRow + 1)
            for _ in 0..<n {
                grid.remove(at: scrollBottom)
                grid.insert(Array(repeating: blankCell(), count: cols), at: cursorRow)
            }
        case "M": // DL
            guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
            wrapPending = false
            let n = min(max(1, p0), scrollBottom - cursorRow + 1)
            for _ in 0..<n {
                grid.remove(at: cursorRow)
                grid.insert(Array(repeating: blankCell(), count: cols), at: scrollBottom)
            }
        case "@": // ICH
            wrapPending = false
            let n = min(max(1, p0), cols - cursorCol)
            let blank = blankCell()
            grid[cursorRow].insert(contentsOf: repeatElement(blank, count: n), at: cursorCol)
            grid[cursorRow].removeLast(n)
        case "P": // DCH
            wrapPending = false
            let n = min(max(1, p0), cols - cursorCol)
            grid[cursorRow].removeSubrange(cursorCol..<(cursorCol + n))
            grid[cursorRow].append(contentsOf: repeatElement(blankCell(), count: n))
        case "X": // ECH
            wrapPending = false
            let end = min(cols, cursorCol + max(1, p0))
            let blank = blankCell()
            for c in cursorCol..<end {
                grid[cursorRow][c] = blank
            }
        case "S": // SU
            scrollUpRegion(lines: max(1, p0), captureScrollback: false)
        case "T": // SD
            scrollDownRegion(lines: max(1, p0))
        case "r": // DECSTBM
            wrapPending = false
            let top = max(1, nums.count >= 1 ? nums[0] : 1) - 1
            let bot = (nums.count >= 2 && nums[1] > 0 ? nums[1] : rows) - 1
            if top < bot && bot < rows {
                scrollTop = top
                scrollBottom = bot
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = originMode ? scrollTop : 0
            cursorCol = 0
        case "c": // DA1
            if nums.isEmpty || p0 == 0 {
                onReply?("\u{1b}[?62;22c")
            }
        case "n": // DSR
            if p0 == 5 {
                onReply?("\u{1b}[0n")
            } else if p0 == 6 {
                let repRow = (originMode ? max(0, cursorRow - scrollTop) : cursorRow) + 1
                onReply?("\u{1b}[\(repRow);\(cursorCol + 1)R")
            }
        case "s":
            saveCursor()
        case "u":
            restoreCursor()
        case "m": // SGR
            applySGR(parseSGRGroups())
        default:
            break
        }
    }

    private func applySGR(_ groups: [[Int]]) {
        var i = 0
        while i < groups.count {
            let group = groups[i]
            let code = group.first ?? 0
            switch code {
            case 0:
                curFG = .defaultFG
                curBG = .defaultBG
                curStyle = []
            case 1:
                curStyle.insert(.bold)
                curStyle.remove(.dim)
            case 2:
                curStyle.insert(.dim)
                curStyle.remove(.bold)
            case 3:
                curStyle.insert(.italic)
            case 4:
                if group.count >= 2 && group[1] == 0 {
                    curStyle.remove(.underline)
                } else {
                    curStyle.insert(.underline)
                }
            case 7:
                curStyle.insert(.inverse)
            case 8:
                curStyle.insert(.hidden)
            case 22:
                curStyle.remove([.bold, .dim])
            case 23:
                curStyle.remove(.italic)
            case 24:
                curStyle.remove(.underline)
            case 27:
                curStyle.remove(.inverse)
            case 28:
                curStyle.remove(.hidden)
            case 30...37:
                curFG = .ansi(UInt8(code - 30))
            case 39:
                curFG = .defaultFG
            case 40...47:
                curBG = .ansi(UInt8(code - 40))
            case 49:
                curBG = .defaultBG
            case 90...97:
                curFG = .ansi(UInt8(code - 90 + 8))
            case 100...107:
                curBG = .ansi(UInt8(code - 100 + 8))
            case 38, 48:
                let isFG = (code == 38)
                if group.count >= 3, group[1] == 5 {
                    let idx = UInt8(clamping: group[2])
                    if isFG { curFG = .ansi(idx) } else { curBG = .ansi(idx) }
                } else if group.count == 5, group[1] == 2 {
                    let color = TermColor.rgb(UInt8(clamping: group[2]), UInt8(clamping: group[3]), UInt8(clamping: group[4]))
                    if isFG { curFG = color } else { curBG = color }
                } else if group.count >= 6, group[1] == 2 {
                    let color = TermColor.rgb(UInt8(clamping: group[3]), UInt8(clamping: group[4]), UInt8(clamping: group[5]))
                    if isFG { curFG = color } else { curBG = color }
                } else if i + 2 < groups.count, groups[i + 1].first == 5 {
                    let idx = UInt8(clamping: groups[i + 2].first ?? 0)
                    if isFG { curFG = .ansi(idx) } else { curBG = .ansi(idx) }
                    i += 2
                } else if i + 4 < groups.count, groups[i + 1].first == 2 {
                    let r = UInt8(clamping: groups[i + 2].first ?? 0)
                    let g = UInt8(clamping: groups[i + 3].first ?? 0)
                    let b = UInt8(clamping: groups[i + 4].first ?? 0)
                    if isFG { curFG = .rgb(r, g, b) } else { curBG = .rgb(r, g, b) }
                    i += 4
                }
            default:
                break
            }
            i += 1
        }
    }
}

// MARK: - Persistent Per-Machine SSH Shell Session

/// Persistent channel-driven interactive SSH PTY session backed by `virtual-machine-worker shell`.
final class ShellSession: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var exitedRemotely = false
    @Published private(set) var ip: String?
    @Published private(set) var sshReady = false
    @Published private(set) var remoteTitle = ""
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
    private var ipProbeInFlight = false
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
        if let proc = process {
            let pid = proc.processIdentifier
            if pid > 0 { _ = Darwin.kill(-pid, SIGTERM) }
            if proc.isRunning { proc.terminate() }
        }
    }

    var cols: Int { terminal.cols }
    var rows: Int { terminal.rows }

    func retarget(_ nextDisk: String) {
        if diskPath != nextDisk {
            diskPath = nextDisk
        }
    }

    func syncMachineAddress(disk: String, ip nextIP: String?, sshReady ready: Bool, autoConnect: Bool) {
        retarget(disk)
        let cleaned = nextIP?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedIP = (cleaned?.isEmpty == false) ? cleaned : nil
        if let normalizedIP {
            if ip != normalizedIP {
                ip = normalizedIP
            }
        } else if !connected && !connecting && ip != nil {
            ip = nil
        }
        if sshReady != ready {
            sshReady = ready
        }
        if ready, error != nil {
            error = nil
        }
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
                let cleaned = resolved.ip?.trimmingCharacters(in: .whitespacesAndNewlines)
                let foundIP = (cleaned?.isEmpty == false) ? cleaned : nil
                if let foundIP {
                    self.ip = foundIP
                } else if !self.connected && !self.connecting {
                    self.ip = nil
                }
                self.sshReady = resolved.sshReady
                if resolved.sshReady, self.error != nil {
                    self.error = nil
                }
                if autoConnect, resolved.sshReady, !self.connected, !self.connecting, !self.exitedRemotely, self.error == nil {
                    self.connect(disk: path, ip: foundIP)
                }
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
        if let activeIP, !activeIP.isEmpty {
            ip = activeIP
        }

        let initialCols = terminal.cols
        let initialRows = terminal.rows
        lastSentSize = (initialCols, initialRows)

        let proc = Process()
        proc.executableURL = worker
        var args = [
            "shell",
            "--disk", targetDisk,
            "--cols", "\(initialCols)",
            "--rows", "\(initialRows)",
        ]
        if let activeIP, !activeIP.isEmpty {
            args.append(contentsOf: ["--ip", activeIP])
        }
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

        // Wait for EOF on `outHandle` (`chunk.isEmpty`) rather than finishing `continuation`
        // inside `terminationHandler`; otherwise final `done` / `error` JSON lines buffered
        // in the pipe at process exit are truncated before `readerTask` can decode them.
        // As a safety net if a grandchild inherits stdout without closing it, drain after a short grace.
        proc.terminationHandler = { _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                outHandle.readabilityHandler = nil
                let rest = (try? outHandle.readToEnd()) ?? Data()
                if !rest.isEmpty {
                    continuation.yield(rest)
                }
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
            if data == "\r" || data == "\n" || data == " " {
                connect()
            }
            return
        }
        guard connected else { return }
        sendJSON(["op": "input", "data": data])
    }

    func sendPaste(_ text: String) {
        guard !text.isEmpty, connected else { return }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if terminal.bracketedPaste {
            sendJSON(["op": "input", "data": "\u{1b}[200~\(normalized)\u{1b}[201~"])
        } else {
            sendJSON(["op": "input", "data": normalized])
        }
    }

    func resize(cols: Int, rows: Int) {
        let c = max(10, cols)
        let r = max(2, rows)
        let before = (terminal.cols, terminal.rows)
        terminal.resize(cols: c, rows: r)
        if before != (terminal.cols, terminal.rows) {
            revision = terminal.renderRevision
        }
        guard connected || connecting else { return }
        guard lastSentSize != (c, r) else { return }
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
        if connected {
            sendJSON(["op": "input", "data": "\u{0c}"])
        }
    }

    func stopForGuestHalt() {
        disconnect(resetExitFlag: true)
        sshReady = false
        ip = nil
        remoteTitle = ""
        error = nil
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
        if let proc = process {
            let pid = proc.processIdentifier
            if pid > 0 { _ = Darwin.kill(-pid, SIGTERM) }
            if proc.isRunning { proc.terminate() }
        }
        process = nil
        connecting = false
        connected = false
        if resetExitFlag {
            exitedRemotely = false
        }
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
                if let resolved = event.ip, !resolved.isEmpty {
                    ip = resolved
                }
                // Sync current canvas dimensions immediately upon attach.
                let size = (terminal.cols, terminal.rows)
                sendJSON(["op": "resize", "cols": size.0, "rows": size.1])
                lastSentSize = size
            case "ip":
                if let resolved = event.ip, !resolved.isEmpty {
                    ip = resolved
                }
            case "data":
                if let text = event.detail, !text.isEmpty {
                    terminal.feed(text)
                    if terminal.windowTitle != remoteTitle {
                        remoteTitle = terminal.windowTitle
                    }
                    revision = terminal.renderRevision
                }
            case "done":
                let wasConnected = connected
                connecting = false
                connected = false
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
    }
}

// MARK: - Native AppKit Terminal Renderer & Input View

enum TerminalPalette {
    static let background = NSColor(srgbRed: 0.067, green: 0.071, blue: 0.086, alpha: 1.0) // #111216
    static let headerBG   = NSColor(srgbRed: 0.094, green: 0.098, blue: 0.118, alpha: 1.0) // #18191E
    static let foreground = NSColor(srgbRed: 0.906, green: 0.918, blue: 0.941, alpha: 1.0) // #E7EAF0
    static let cursor     = NSColor(srgbRed: 0.820, green: 0.855, blue: 0.945, alpha: 0.92)
    static let selection  = NSColor(srgbRed: 0.255, green: 0.445, blue: 0.785, alpha: 0.38)

    private static let ansi16: [NSColor] = [
        NSColor(srgbRed: 0.16, green: 0.17, blue: 0.20, alpha: 1), // 0 black
        NSColor(srgbRed: 0.93, green: 0.37, blue: 0.39, alpha: 1), // 1 red
        NSColor(srgbRed: 0.40, green: 0.82, blue: 0.52, alpha: 1), // 2 green
        NSColor(srgbRed: 0.92, green: 0.76, blue: 0.36, alpha: 1), // 3 yellow
        NSColor(srgbRed: 0.42, green: 0.64, blue: 0.97, alpha: 1), // 4 blue
        NSColor(srgbRed: 0.78, green: 0.52, blue: 0.95, alpha: 1), // 5 magenta
        NSColor(srgbRed: 0.35, green: 0.82, blue: 0.86, alpha: 1), // 6 cyan
        NSColor(srgbRed: 0.82, green: 0.84, blue: 0.88, alpha: 1), // 7 white
        NSColor(srgbRed: 0.43, green: 0.46, blue: 0.52, alpha: 1), // 8 bright black
        NSColor(srgbRed: 0.98, green: 0.51, blue: 0.53, alpha: 1), // 9 bright red
        NSColor(srgbRed: 0.52, green: 0.90, blue: 0.63, alpha: 1), // 10 bright green
        NSColor(srgbRed: 0.97, green: 0.84, blue: 0.48, alpha: 1), // 11 bright yellow
        NSColor(srgbRed: 0.56, green: 0.75, blue: 0.99, alpha: 1), // 12 bright blue
        NSColor(srgbRed: 0.85, green: 0.64, blue: 0.98, alpha: 1), // 13 bright magenta
        NSColor(srgbRed: 0.49, green: 0.90, blue: 0.93, alpha: 1), // 14 bright cyan
        NSColor(srgbRed: 0.97, green: 0.98, blue: 0.99, alpha: 1), // 15 bright white
    ]

    static func resolve(_ color: TermColor, isForeground: Bool, bold: Bool, dim: Bool) -> NSColor {
        var resolved: NSColor
        switch color {
        case .defaultFG:
            resolved = foreground
        case .defaultBG:
            resolved = background
        case .ansi(let idx):
            if idx < 8 && bold && isForeground {
                resolved = ansi16[Int(idx) + 8]
            } else if idx < 16 {
                resolved = ansi16[Int(idx)]
            } else if idx < 232 {
                let v = Int(idx) - 16
                let r = v / 36
                let g = (v / 6) % 6
                let b = v % 6
                let comp = { (n: Int) -> CGFloat in n == 0 ? 0 : CGFloat(55 + n * 40) / 255.0 }
                resolved = NSColor(srgbRed: comp(r), green: comp(g), blue: comp(b), alpha: 1)
            } else {
                let gray = CGFloat(8 + (Int(idx) - 232) * 10) / 255.0
                resolved = NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
            }
        case .rgb(let r, let g, let b):
            resolved = NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1
            )
        }
        if dim && isForeground {
            resolved = resolved.withAlphaComponent(0.62)
        }
        return resolved
    }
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
    private let regularKern: CGFloat
    private let boldKern: CGFloat
    private let italicKern: CGFloat
    private let textYOffset: CGFloat
    private let insetX: CGFloat = 14
    private let insetY: CGFloat = 10

    private var scrollOffset = 0 // 0 = pinned to live bottom; >0 = lines scrolled up into scrollback
    private var scrollCarry: CGFloat = 0
    private var selectionAnchor: GridPos?
    private var selectionEnd: GridPos?
    private var lastObservedRevision: UInt64 = 0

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
        self.regularKern = 0
        self.boldKern = cw - bldSample.width
        self.italicKern = cw - itlSample.width
        let lineH = ceil(regSample.height + 2)
        self.cellHeight = max(17, lineH)
        self.textYOffset = floor((self.cellHeight - regSample.height) / 2)
        super.init(frame: frameRect)
        wantsLayer = true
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
            guard let self, self.wantsAutoFocus, let win = self.window else { return }
            if win.firstResponder !== self {
                win.makeFirstResponder(self)
            }
        }
    }

    func notifyRevisionChanged(_ rev: UInt64) {
        guard rev != lastObservedRevision else { return }
        lastObservedRevision = rev
        if let buf = session?.terminal {
            let maxOff = buf.inAltScreen ? 0 : buf.scrollback.count
            if scrollOffset > maxOff {
                scrollOffset = maxOff
            }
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
        guard let buf = session?.terminal, let a = selectionAnchor, let b = selectionEnd, a != b else {
            return ""
        }
        return buf.text(from: a, to: b)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        TerminalPalette.background.setFill()
        dirtyRect.fill()

        guard let session else { return }
        let buf = session.terminal
        let rows = buf.rows
        let cols = buf.cols
        let maxScroll = buf.inAltScreen ? 0 : buf.scrollback.count
        let clampedOffset = min(max(0, scrollOffset), maxScroll)
        let topAbsLine = buf.scrollback.count - clampedOffset

        let selRange: (GridPos, GridPos)? = {
            guard let a = selectionAnchor, let b = selectionEnd, a != b else { return nil }
            return (min(a, b), max(a, b))
        }()

        for visRow in 0..<rows {
            let rowY = insetY + CGFloat(visRow) * cellHeight
            let rowRect = NSRect(x: 0, y: rowY, width: bounds.width, height: cellHeight)
            if !rowRect.intersects(dirtyRect) { continue }

            let absLine = topAbsLine + visRow
            guard let cells = buf.line(at: absLine) else { continue }
            let count = min(cols, cells.count)

            // 1. Non-default cell backgrounds
            var c = 0
            while c < count {
                let cell = cells[c]
                let inv = cell.style.contains(.inverse)
                let bg = inv
                    ? TerminalPalette.resolve(cell.fg, isForeground: true, bold: cell.style.contains(.bold), dim: false)
                    : (cell.bg == .defaultBG ? nil : TerminalPalette.resolve(cell.bg, isForeground: false, bold: false, dim: false))
                if let bg {
                    var end = c + 1
                    while end < count {
                        let next = cells[end]
                        if next.fg == cell.fg && next.bg == cell.bg && next.style.contains(.inverse) == inv && next.style.contains(.bold) == cell.style.contains(.bold) {
                            end += 1
                        } else {
                            break
                        }
                    }
                    bg.setFill()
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

            // 3. Foreground glyphs (coalesce contiguous ASCII runs sharing style; pin non-ASCII per cell)
            var idx = 0
            while idx < count {
                let cell = cells[idx]
                if cell.isContinuation || cell.ch == " " || cell.style.contains(.hidden) {
                    if !cell.isContinuation && cell.style.contains(.underline) {
                        drawUnderline(colStart: idx, colCount: 1, rowY: rowY, cell: cell)
                    }
                    idx += 1
                    continue
                }
                let attrs = textAttributes(for: cell)
                if Self.isPlainASCII(cell.ch) {
                    var runEnd = idx + 1
                    var runChars = String(cell.ch)
                    while runEnd < count {
                        let next = cells[runEnd]
                        if !next.isContinuation,
                           !next.style.contains(.hidden),
                           next.fg == cell.fg,
                           next.bg == cell.bg,
                           next.style == cell.style,
                           Self.isPlainASCII(next.ch) {
                            runChars.append(next.ch)
                            runEnd += 1
                        } else {
                            break
                        }
                    }
                    let font = (attrs[.font] as? NSFont) ?? regularFont
                    let dy = textYOffset + (regularFont.ascender - font.ascender)
                    let pt = NSPoint(x: insetX + CGFloat(idx) * cellWidth, y: rowY + dy)
                    (runChars as NSString).draw(at: pt, withAttributes: attrs)
                    if cell.style.contains(.underline) {
                        drawUnderline(colStart: idx, colCount: runEnd - idx, rowY: rowY, cell: cell)
                    }
                    idx = runEnd
                } else {
                    let span = (idx + 1 < count && cells[idx + 1].isContinuation) ? 2 : 1
                    let font = (attrs[.font] as? NSFont) ?? regularFont
                    let dy = textYOffset + (regularFont.ascender - font.ascender)
                    let pt = NSPoint(x: insetX + CGFloat(idx) * cellWidth, y: rowY + dy)
                    (String(cell.ch) as NSString).draw(at: pt, withAttributes: attrs)
                    if cell.style.contains(.underline) {
                        drawUnderline(colStart: idx, colCount: span, rowY: rowY, cell: cell)
                    }
                    idx += span
                }
            }
        }

        // 4. Cursor (when viewing live screen & cursor is visible & connected)
        if clampedOffset == 0, session.connected, buf.cursorVisible {
            let cx = insetX + CGFloat(buf.cursorCol) * cellWidth
            let cy = insetY + CGFloat(buf.cursorRow) * cellHeight
            let cursorRect = NSRect(x: cx, y: cy + 1, width: cellWidth, height: cellHeight - 2)
            let isFocused = (window?.firstResponder === self) && (window?.isKeyWindow ?? false)
            if isFocused {
                TerminalPalette.cursor.setFill()
                cursorRect.fill()
                if buf.cursorRow < buf.grid.count, buf.cursorCol < buf.grid[buf.cursorRow].count {
                    let under = buf.grid[buf.cursorRow][buf.cursorCol]
                    if under.ch != " " && !under.style.contains(.hidden) {
                        let cFont = under.style.contains(.bold) ? boldFont : regularFont
                        let dy = textYOffset + (regularFont.ascender - cFont.ascender)
                        let pt = NSPoint(x: cx, y: cy + dy)
                        (String(under.ch) as NSString).draw(at: pt, withAttributes: [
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

        // 5. Subtle scrollback indicator pill when scrolled up
        if clampedOffset > 0, maxScroll > 0 {
            let trackH = bounds.height - 16
            let visibleRatio = CGFloat(rows) / CGFloat(maxScroll + rows)
            let knobH = max(24, trackH * visibleRatio)
            let progress = 1.0 - (CGFloat(clampedOffset) / CGFloat(maxScroll))
            let knobY = 8 + (trackH - knobH) * progress
            NSColor.white.withAlphaComponent(0.24).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: bounds.width - 7, y: knobY, width: 4, height: knobH),
                xRadius: 2,
                yRadius: 2
            ).fill()
        }
    }

    private static func isPlainASCII(_ ch: Character) -> Bool {
        guard ch.unicodeScalars.count == 1, let s = ch.unicodeScalars.first else { return false }
        return s.value >= 0x20 && s.value <= 0x7E
    }

    private func textAttributes(for cell: TermCell) -> [NSAttributedString.Key: Any] {
        let bold = cell.style.contains(.bold)
        let dim = cell.style.contains(.dim)
        let inv = cell.style.contains(.inverse)
        let italic = cell.style.contains(.italic)
        let fg = inv
            ? TerminalPalette.resolve(cell.bg, isForeground: false, bold: false, dim: false)
            : TerminalPalette.resolve(cell.fg, isForeground: true, bold: bold, dim: dim)
        let font: NSFont = bold ? boldFont : (italic ? italicFont : regularFont)
        let kern: CGFloat = bold ? boldKern : (italic ? italicKern : regularKern)
        return [
            .font: font,
            .foregroundColor: fg,
            .kern: kern,
        ]
    }

    private func drawUnderline(colStart: Int, colCount: Int, rowY: CGFloat, cell: TermCell) {
        let inv = cell.style.contains(.inverse)
        let color = inv
            ? TerminalPalette.resolve(cell.bg, isForeground: false, bold: false, dim: false)
            : TerminalPalette.resolve(cell.fg, isForeground: true, bold: cell.style.contains(.bold), dim: cell.style.contains(.dim))
        color.setFill()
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
        guard flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        switch chars {
        case "c":
            if hasSelection {
                copySelection()
                return true
            }
            return false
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

        // Snap back to live bottom on keypress and clear selection.
        if scrollOffset != 0 {
            scrollOffset = 0
            needsDisplay = true
        }
        if selectionAnchor != nil {
            selectionAnchor = nil
            selectionEnd = nil
            needsDisplay = true
        }

        if let mapped = translateSpecialKey(event, appCursor: session.terminal.applicationCursorKeys) {
            session.sendInput(mapped)
            return
        }

        if flags.contains(.control), let raw = event.charactersIgnoringModifiers, let scalar = raw.unicodeScalars.first {
            let v = scalar.value
            if v >= 0x61 && v <= 0x7A { // Ctrl+a .. Ctrl+z
                let ctrl = String(UnicodeScalar(v - 0x60) ?? scalar)
                session.sendInput(ctrl)
                return
            } else if v >= 0x41 && v <= 0x5A {
                let ctrl = String(UnicodeScalar(v - 0x40) ?? scalar)
                session.sendInput(ctrl)
                return
            } else if raw == " " || raw == "@" {
                session.sendInput("\u{00}")
                return
            } else if raw == "[" {
                session.sendInput("\u{1b}")
                return
            } else if raw == "\\" {
                session.sendInput("\u{1c}")
                return
            } else if raw == "]" {
                session.sendInput("\u{1d}")
                return
            } else if raw == "^" || raw == "6" {
                session.sendInput("\u{1e}")
                return
            } else if raw == "_" || raw == "-" || raw == "/" {
                session.sendInput("\u{1f}")
                return
            }
        }

        guard let rawChars = event.characters, !rawChars.isEmpty else { return }
        let filtered = String(rawChars.unicodeScalars.filter { !(0xF700...0xF8FF).contains($0.value) })
        guard !filtered.isEmpty else { return }
        if flags.contains(.option), let bare = event.charactersIgnoringModifiers {
            let bareClean = String(bare.unicodeScalars.filter { !(0xF700...0xF8FF).contains($0.value) })
            if !bareClean.isEmpty {
                // Option as Meta (ESC prefix) for readline word navigation (Alt+B / Alt+F / Alt+Backspace).
                session.sendInput("\u{1b}" + bareClean)
                return
            }
        }
        session.sendInput(filtered)
    }

    private func translateSpecialKey(_ event: NSEvent, appCursor: Bool) -> String? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let modCode: Int = {
            var m = 1
            if flags.contains(.shift)   { m += 1 }
            if flags.contains(.option)  { m += 2 }
            if flags.contains(.control) { m += 4 }
            return m
        }()
        func arrow(_ final: String) -> String {
            if flags == .option {
                if final == "D" { return "\u{1b}b" }
                if final == "C" { return "\u{1b}f" }
            }
            if modCode > 1 {
                return "\u{1b}[1;\(modCode)\(final)"
            }
            return appCursor ? "\u{1b}O\(final)" : "\u{1b}[\(final)"
        }
        switch event.keyCode {
        case 36, 76: return "\r"                                                  // Return / Keypad Enter
        case 48:     return flags.contains(.shift) ? "\u{1b}[Z" : "\t"            // Tab / Shift-Tab
        case 51:     return flags.contains(.option) ? "\u{1b}\u{7f}" : "\u{7f}"   // Backspace
        case 53:     return "\u{1b}"                                              // Escape
        case 117:    return modCode > 1 ? "\u{1b}[3;\(modCode)~" : "\u{1b}[3~"    // Forward Delete
        case 126:    return arrow("A")                                            // Up
        case 125:    return arrow("B")                                            // Down
        case 124:    return arrow("C")                                            // Right
        case 123:    return arrow("D")                                            // Left
        case 115:    return modCode > 1 ? "\u{1b}[1;\(modCode)H" : (appCursor ? "\u{1b}OH" : "\u{1b}[H") // Home
        case 119:    return modCode > 1 ? "\u{1b}[1;\(modCode)F" : (appCursor ? "\u{1b}OF" : "\u{1b}[F") // End
        case 116:    return "\u{1b}[5~"                                           // Page Up
        case 121:    return "\u{1b}[6~"                                           // Page Down
        case 122:    return "\u{1b}OP"                                            // F1
        case 120:    return "\u{1b}OQ"                                            // F2
        case 99:     return "\u{1b}OR"                                            // F3
        case 118:    return "\u{1b}OS"                                            // F4
        case 96:     return "\u{1b}[15~"                                          // F5
        case 97:     return "\u{1b}[17~"                                          // F6
        case 98:     return "\u{1b}[18~"                                          // F7
        case 100:    return "\u{1b}[19~"                                          // F8
        case 101:    return "\u{1b}[20~"                                          // F9
        case 109:    return "\u{1b}[21~"                                          // F10
        case 103:    return "\u{1b}[23~"                                          // F11
        case 111:    return "\u{1b}[24~"                                          // F12
        default:     return nil
        }
    }

    // MARK: Mouse Selection, Scrollback, Context Menu

    private func gridPosition(for event: NSEvent) -> GridPos {
        let local = convert(event.locationInWindow, from: nil)
        let buf = session?.terminal
        let cols = buf?.cols ?? 80
        let rows = buf?.rows ?? 24
        let sbCount = buf?.scrollback.count ?? 0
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
            let isWord = { (ch: Character) -> Bool in ch != " " && !ch.isWhitespace }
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
            // In TUI apps (`less`, `vim`, `htop`), translate scroll wheel to arrow keys.
            let key = lines > 0
                ? (session.terminal.applicationCursorKeys ? "\u{1b}OA" : "\u{1b}[A")
                : (session.terminal.applicationCursorKeys ? "\u{1b}OB" : "\u{1b}[B")
            let count = min(abs(lines), 5)
            let seq = String(repeating: key, count: count)
            session.sendInput(seq)
        } else {
            let maxOff = session.terminal.scrollback.count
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
        let copyItem = NSMenuItem(title: "Copy", action: #selector(copySelection), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "Paste", action: #selector(pasteClipboard), keyEquivalent: "v")
        pasteItem.target = self
        pasteItem.isEnabled = (session?.connected == true)
        menu.addItem(pasteItem)

        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(selectAllTerminal), keyEquivalent: "a")
        selectAllItem.target = self
        menu.addItem(selectAllItem)

        menu.addItem(.separator())

        let clearItem = NSMenuItem(title: "Clear Scrollback", action: #selector(clearTerminal), keyEquivalent: "k")
        clearItem.target = self
        menu.addItem(clearItem)

        if let ip = session?.ip, !ip.isEmpty, !diskPath.isEmpty {
            menu.addItem(.separator())
            let sshCmdItem = NSMenuItem(title: "Copy SSH Command", action: #selector(copySSHCommand), keyEquivalent: "")
            sshCmdItem.target = self
            menu.addItem(sshCmdItem)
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
        if active {
            nsView.focusIfRequested()
        }
    }
}

// MARK: - Below-VM Collapsible Interactive SSH Shell Section

struct MachineShellView: View {
    let disk: String
    var running: Bool
    var paused: Bool
    var ip: String? = nil
    var sshReady: Bool = false
    @Binding var expanded: Bool
    @ObservedObject var slot: ShellSlot
    var onExpand: (() -> Void)? = nil
    @State private var copiedSSH = false

    private var shell: ShellSession { slot.session }

    /// Machine IPv4 address is shown as soon as resolved, independent of whether SSH is available.
    private var activeIP: String? {
        guard running && !paused else { return nil }
        if let ip, !ip.isEmpty { return ip }
        if let shellIP = shell.ip, !shellIP.isEmpty { return shellIP }
        return nil
    }

    private var canSSH: Bool {
        running && !paused && (shell.connected || sshReady || shell.sshReady)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            if expanded {
                terminalCard
            }
        }
        .padding(.horizontal, WindowMetrics.pagePad)
        .padding(.vertical, expanded ? 14 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background)
        .onAppear {
            shell.syncMachineAddress(disk: disk, ip: ip, sshReady: sshReady, autoConnect: expanded && running)
        }
        .onChange(of: disk) { _, next in
            copiedSSH = false
            shell.syncMachineAddress(disk: next, ip: ip, sshReady: sshReady, autoConnect: expanded && running)
        }
        .onChange(of: running) { _, isRunning in
            if isRunning {
                shell.syncMachineAddress(disk: disk, ip: ip, sshReady: sshReady, autoConnect: expanded)
            } else {
                copiedSSH = false
                shell.stopForGuestHalt()
            }
        }
        .onChange(of: ip) { _, nextIP in
            if running {
                shell.syncMachineAddress(disk: disk, ip: nextIP, sshReady: sshReady, autoConnect: expanded)
            }
        }
        .onChange(of: sshReady) { _, ready in
            if running {
                shell.syncMachineAddress(disk: disk, ip: ip, sshReady: ready, autoConnect: expanded)
            }
        }
        .onChange(of: expanded) { _, isOpen in
            guard isOpen, running else { return }
            if canSSH, !shell.connected, !shell.connecting, !shell.exitedRemotely {
                shell.connect(disk: disk, ip: activeIP)
            } else if !shell.connected, !shell.connecting {
                shell.refreshIP(running: true, autoConnect: true)
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            Button {
                let willExpand = !expanded
                expanded = willExpand
                if willExpand {
                    onExpand?()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text("Shell")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 8) {
                Button {
                    guard let ip = activeIP else { return }
                    copySSHCommand(ip: ip)
                } label: {
                    Label(copiedSSH ? "Copied" : "Copy SSH", systemImage: copiedSSH ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(activeIP == nil)
                .help("Copy SSH command")

                Button {
                    guard let ip = activeIP else { return }
                    openInExternalTerminal(ip: ip)
                } label: {
                    Label("Open Terminal", systemImage: "apple.terminal")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(activeIP == nil)
                .help("Open SSH session in Terminal.app")
            }
        }
        .frame(minHeight: 24)
    }

    private var terminalCard: some View {
        ZStack {
            Color(nsColor: TerminalPalette.background)

            if running {
                TerminalSurface(
                    slot: slot,
                    disk: disk,
                    active: expanded && (shell.connected || shell.exitedRemotely),
                    revision: shell.revision
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !shell.connected && !shell.exitedRemotely && shell.terminal.plainText().isEmpty {
                    connectingOverlay
                } else if let err = shell.error, !shell.connected {
                    errorBanner(err)
                }
            } else {
                Text(paused ? "Resume this virtual machine to reconnect over SSH." : "Start this virtual machine to open an interactive SSH shell.")
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.6))
                    .padding(20)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 260)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var connectingOverlay: some View {
        VStack(spacing: 10) {
            if let err = shell.error {
                Text(err)
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Reconnect") {
                    shell.connect(disk: disk, ip: nil)
                }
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
                Button("Reconnect") {
                    shell.connect(disk: disk, ip: nil)
                }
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

    private func copySSHCommand(ip: String) {
        let cmd = GuestSSH.commandString(beside: URL(fileURLWithPath: disk), ip: ip)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        copiedSSH = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedSSH = false
        }
    }

    private func openInExternalTerminal(ip: String) {
        GuestSSH.openTerminal(beside: URL(fileURLWithPath: disk), ip: ip)
    }
}
