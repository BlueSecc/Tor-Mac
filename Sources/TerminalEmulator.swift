import Foundation

/// One character cell of the terminal grid.
/// Colors: 0 = default, 0x01_0000NN = palette index NN, 0x02_RRGGBB = 24-bit color.
struct TermCell: Equatable {
    var scalar: UInt32 = 0x20
    var fg: UInt32 = 0
    var bg: UInt32 = 0
    var flags: UInt8 = 0

    static let bold: UInt8 = 1 << 0
    static let faint: UInt8 = 1 << 1
    static let italic: UInt8 = 1 << 2
    static let underline: UInt8 = 1 << 3
    static let inverse: UInt8 = 1 << 4
    static let hidden: UInt8 = 1 << 5
    static let strike: UInt8 = 1 << 6
    static let wideTail: UInt8 = 1 << 7      // right half of a double-width character
}

enum TermColor {
    static func indexed(_ i: Int) -> UInt32 { 0x0100_0000 | UInt32(max(0, min(255, i))) }
    static func rgb(_ r: Int, _ g: Int, _ b: Int) -> UInt32 {
        0x0200_0000 | UInt32(max(0, min(255, r))) << 16 | UInt32(max(0, min(255, g))) << 8 | UInt32(max(0, min(255, b)))
    }
}

/// A compact xterm-compatible terminal: screen grid, scrollback and escape-sequence parser.
/// Covers what shells and common CLI / full-screen tools use: cursor movement, erase,
/// scroll regions, SGR colors (16 / 256 / true color), alternate screen, bracketed paste,
/// cursor-position and device-attribute replies, DEC line drawing.
final class TerminalScreen {
    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var lines: [[TermCell]]
    private(set) var scrollback: [[TermCell]] = []
    let maxScrollback = 5000

    private(set) var cursorX = 0
    private(set) var cursorY = 0
    private(set) var cursorVisible = true
    private(set) var usingAltScreen = false
    private(set) var appCursorKeys = false
    private(set) var bracketedPaste = false

    /// Bytes the terminal must send back to the program (cursor position reports, device attributes).
    var onResponse: (([UInt8]) -> Void)?
    /// Text of each OSC sequence (ESC ] … BEL / ESC \\) the program printed.
    var onOSC: ((String) -> Void)?

    private struct SavedCursor {
        var x = 0, y = 0
        var pen = TermCell()
        var origin = false
        var lineDrawing = false
    }

    private var pen = TermCell()
    private var pendingWrap = false
    private var autowrap = true
    private var insertMode = false
    private var originMode = false
    private var scrollTop = 0
    private var scrollBottom: Int
    private var saved = SavedCursor()
    private var mainBackup: [[TermCell]]?
    private var g0LineDrawing = false
    private var lastPrinted: UInt32 = 0x20

    // parser state
    private enum State { case ground, escape, escapeSkipOne, charset, csi, string }
    private var state = State.ground
    private var params: [Int] = []
    private var param: Int?
    private var csiPrivate: UInt8 = 0
    private var csiIntermediate: UInt8 = 0
    private var charsetTarget: UInt8 = 0
    private var stringEsc = false
    private var stringIsOSC = false
    private var oscScalars: [UInt32] = []
    private static let oscLimit = 16_384
    private var utf8Left = 0
    private var utf8Acc: UInt32 = 0

    init(cols: Int, rows: Int) {
        self.cols = max(2, cols)
        self.rows = max(2, rows)
        scrollBottom = self.rows - 1
        lines = Array(repeating: Array(repeating: TermCell(), count: self.cols), count: self.rows)
    }

    // MARK: reading

    /// Lines that can be scrolled back to (none while a full-screen program uses the alternate screen).
    var historyCount: Int { usingAltScreen ? 0 : scrollback.count }

    /// A line in absolute coordinates: history first, then the visible screen.
    func line(at absolute: Int) -> [TermCell]? {
        let history = historyCount
        if absolute < 0 { return nil }
        if absolute < history { return scrollback[absolute] }
        let i = absolute - history
        return i < lines.count ? lines[i] : nil
    }

    func text(from a: (line: Int, col: Int), to b: (line: Int, col: Int)) -> String {
        let (s, e) = (a.line, a.col) <= (b.line, b.col) ? (a, b) : (b, a)
        var out: [String] = []
        for index in s.line...e.line {
            guard let cells = line(at: index) else { continue }
            let from = index == s.line ? s.col : 0
            let to = index == e.line ? min(e.col, cells.count - 1) : cells.count - 1
            var str = ""
            if from <= to {
                for x in from...to where cells[x].flags & TermCell.wideTail == 0 {
                    str.unicodeScalars.append(Unicode.Scalar(cells[x].scalar) ?? " ")
                }
            }
            while str.hasSuffix(" ") { str.removeLast() }
            out.append(str)
        }
        return out.joined(separator: "\n")
    }

    func clearScrollback() { scrollback.removeAll() }

    // MARK: input from the program

    func feed(_ data: Data) {
        data.withUnsafeBytes { raw in
            for byte in raw { consume(byte) }
        }
    }

    private func consume(_ b: UInt8) {
        if utf8Left > 0 {
            if b & 0xC0 == 0x80 {
                utf8Acc = utf8Acc << 6 | UInt32(b & 0x3F)
                utf8Left -= 1
                if utf8Left == 0 { handle(utf8Acc) }
                return
            }
            utf8Left = 0
            handle(0xFFFD)                       // truncated sequence; this byte is handled below
        }
        switch b {
        case 0..<0x80: handle(UInt32(b))
        case 0xC2...0xDF: utf8Acc = UInt32(b & 0x1F); utf8Left = 1
        case 0xE0...0xEF: utf8Acc = UInt32(b & 0x0F); utf8Left = 2
        case 0xF0...0xF4: utf8Acc = UInt32(b & 0x07); utf8Left = 3
        default: handle(0xFFFD)
        }
    }

    private func handle(_ u: UInt32) {
        switch state {
        case .ground:
            if u < 0x20 || u == 0x7F { control(u) } else { printChar(u) }
        case .escape:
            escape(u)
        case .escapeSkipOne:
            state = .ground
        case .charset:
            if charsetTarget == UInt8(ascii: "(") { g0LineDrawing = (u == 0x30) }   // ESC ( 0 = DEC graphics
            state = .ground
        case .csi:
            csi(u)
        case .string:                                    // OSC / DCS / APC / PM / SOS: until ST or BEL
            if stringEsc {
                stringEsc = false
                state = .ground
                if u == 0x5C { finishOSC() } else { stringIsOSC = false; state = .escape; escape(u) }
                return
            }
            if u == 0x1B {
                stringEsc = true
            } else if u == 0x07 {
                state = .ground
                finishOSC()
            } else if stringIsOSC {                      // OSC text is passed on; the rest is ignored
                if oscScalars.count < Self.oscLimit { oscScalars.append(u) } else { stringIsOSC = false }
            }
        }
    }

    private func finishOSC() {
        guard stringIsOSC else { return }
        stringIsOSC = false
        var text = String.UnicodeScalarView()
        for u in oscScalars { if let scalar = Unicode.Scalar(u) { text.append(scalar) } }
        oscScalars.removeAll(keepingCapacity: true)
        onOSC?(String(text))
    }

    private func control(_ u: UInt32) {
        switch u {
        case 0x08: if cursorX > 0 { cursorX -= 1 }; pendingWrap = false
        case 0x09: tab(1)
        case 0x0A, 0x0B, 0x0C: lineFeed()
        case 0x0D: cursorX = 0; pendingWrap = false
        case 0x1B: state = .escape
        default: break                                   // BEL, SO/SI and the rest
        }
    }

    private func escape(_ u: UInt32) {
        state = .ground
        switch u {
        case 0x5B:                                       // [  CSI
            state = .csi
            params.removeAll(keepingCapacity: true)
            param = nil; csiPrivate = 0; csiIntermediate = 0
        case 0x5D, 0x50, 0x58, 0x5E, 0x5F:               // ] P X ^ _  OSC DCS SOS PM APC
            state = .string; stringEsc = false
            stringIsOSC = (u == 0x5D)
            oscScalars.removeAll(keepingCapacity: true)
        case 0x28, 0x29, 0x2A, 0x2B:                     // ( ) * +  charset designation
            charsetTarget = UInt8(u); state = .charset
        case 0x23, 0x25, 0x20:                           // # % SP: one more byte follows
            state = .escapeSkipOne
        case 0x37: saveCursor()                          // 7
        case 0x38: restoreCursor()                       // 8
        case 0x44: lineFeed()                            // D  IND
        case 0x45: cursorX = 0; lineFeed()               // E  NEL
        case 0x4D: reverseIndex()                        // M  RI
        case 0x63: fullReset()                           // c  RIS
        case 0x1B: state = .escape
        default: break                                   // = > \ and others
        }
    }

    private func csi(_ u: UInt32) {
        switch u {
        case 0x30...0x39:
            param = min((param ?? 0) * 10 + Int(u - 0x30), 65_535)
        case 0x3A, 0x3B:
            params.append(param ?? -1); param = nil
        case 0x3C...0x3F:
            if params.isEmpty && param == nil { csiPrivate = UInt8(u) }
        case 0x20...0x2F:
            csiIntermediate = UInt8(u)
        case 0x40...0x7E:
            params.append(param ?? -1)
            state = .ground
            dispatchCSI(UInt8(u))
        case 0x1B:
            state = .escape
        case 0..<0x20:
            control(u)                                   // C0 controls run inside a sequence
        default:
            state = .ground
        }
    }

    /// Parameter i; missing or 0 means `def`.
    private func arg(_ i: Int, _ def: Int) -> Int { i < params.count && params[i] > 0 ? params[i] : def }
    /// Parameter i; only missing means `def`.
    private func raw(_ i: Int, _ def: Int) -> Int { i < params.count && params[i] >= 0 ? params[i] : def }

    private func dispatchCSI(_ f: UInt8) {
        let priv = csiPrivate
        if csiIntermediate != 0 {
            if f == UInt8(ascii: "p") && csiIntermediate == UInt8(ascii: "!") { softReset() }
            return                                       // cursor style etc.: not needed
        }
        switch f {
        case UInt8(ascii: "@"): insertBlanks(arg(0, 1))
        case UInt8(ascii: "A"): moveCursorY(-arg(0, 1))
        case UInt8(ascii: "B"), UInt8(ascii: "e"): moveCursorY(arg(0, 1))
        case UInt8(ascii: "C"), UInt8(ascii: "a"): setX(cursorX + arg(0, 1))
        case UInt8(ascii: "D"): setX(cursorX - arg(0, 1))
        case UInt8(ascii: "E"): moveCursorY(arg(0, 1)); cursorX = 0
        case UInt8(ascii: "F"): moveCursorY(-arg(0, 1)); cursorX = 0
        case UInt8(ascii: "G"), UInt8(ascii: "`"): setX(arg(0, 1) - 1)
        case UInt8(ascii: "H"), UInt8(ascii: "f"): setPosition(row: arg(0, 1) - 1, col: arg(1, 1) - 1)
        case UInt8(ascii: "I"): tab(arg(0, 1))
        case UInt8(ascii: "J"): eraseDisplay(raw(0, 0))
        case UInt8(ascii: "K"): eraseLine(raw(0, 0))
        case UInt8(ascii: "L"): insertLines(arg(0, 1))
        case UInt8(ascii: "M"): deleteLines(arg(0, 1))
        case UInt8(ascii: "P"): deleteChars(arg(0, 1))
        case UInt8(ascii: "S"): if priv == 0 { scrollUp(arg(0, 1)) }
        case UInt8(ascii: "T"): if priv == 0 && params.count == 1 { scrollDown(arg(0, 1)) }
        case UInt8(ascii: "X"): eraseChars(arg(0, 1))
        case UInt8(ascii: "Z"): backTab(arg(0, 1))
        case UInt8(ascii: "b"): for _ in 0..<min(arg(0, 1), cols * rows) { printChar(lastPrinted) }
        case UInt8(ascii: "c"): deviceAttributes(priv)
        case UInt8(ascii: "d"): setPosition(row: arg(0, 1) - 1, col: cursorX)
        case UInt8(ascii: "h"): setModes(priv, true)
        case UInt8(ascii: "l"): setModes(priv, false)
        case UInt8(ascii: "m"): if priv == 0 { selectGraphicRendition() }
        case UInt8(ascii: "n"): if priv == 0 { deviceStatus(raw(0, 0)) }
        case UInt8(ascii: "r"): if priv == 0 { setScrollRegion(arg(0, 1) - 1, arg(1, rows) - 1) }
        case UInt8(ascii: "s"): if priv == 0 { saveCursor() }
        case UInt8(ascii: "u"): if priv == 0 { restoreCursor() }
        default: break
        }
    }

    // MARK: printing

    private func printChar(_ raw: UInt32) {
        var u = raw
        if g0LineDrawing, u >= 0x60, u <= 0x7E { u = Self.decGraphics[Int(u - 0x60)] }
        let width = Self.width(of: u)
        if width == 0 { return }                         // combining marks: dropped
        if pendingWrap {
            pendingWrap = false
            if autowrap { cursorX = 0; lineFeed() }
        }
        if width == 2 && cursorX == cols - 1 {
            guard autowrap else { return }
            lines[cursorY][cursorX] = blank
            cursorX = 0
            lineFeed()
        }
        if insertMode { insertBlanks(width) }
        // never leave half of a wide character behind
        if lines[cursorY][cursorX].flags & TermCell.wideTail != 0, cursorX > 0 { lines[cursorY][cursorX - 1] = blank }
        if cursorX + width < cols, lines[cursorY][cursorX + width].flags & TermCell.wideTail != 0 {
            lines[cursorY][cursorX + width] = blank
        }
        var cell = pen
        cell.scalar = u
        lines[cursorY][cursorX] = cell
        if width == 2 {
            var tail = pen
            tail.scalar = 0x20
            tail.flags |= TermCell.wideTail
            lines[cursorY][cursorX + 1] = tail
        }
        lastPrinted = u
        if cursorX + width >= cols {
            cursorX = cols - 1
            pendingWrap = autowrap                       // xterm-style deferred wrap
        } else {
            cursorX += width
        }
    }

    private var blank: TermCell { TermCell(scalar: 0x20, fg: 0, bg: pen.bg, flags: 0) }   // erase keeps the bg (bce)
    private func blankLine() -> [TermCell] { Array(repeating: blank, count: cols) }

    // MARK: cursor

    private func moveCursorY(_ dy: Int) {
        let top = cursorY >= scrollTop ? scrollTop : 0
        let bottom = cursorY <= scrollBottom ? scrollBottom : rows - 1
        cursorY = max(top, min(bottom, cursorY + dy))
        pendingWrap = false
    }

    private func setX(_ x: Int) {
        cursorX = max(0, min(cols - 1, x))
        pendingWrap = false
    }

    private func setPosition(row: Int, col: Int) {
        if originMode {
            cursorY = max(scrollTop, min(scrollBottom, row + scrollTop))
        } else {
            cursorY = max(0, min(rows - 1, row))
        }
        cursorX = max(0, min(cols - 1, col))
        pendingWrap = false
    }

    private func tab(_ n: Int) {
        for _ in 0..<n { cursorX = min(cols - 1, (cursorX / 8 + 1) * 8) }
        pendingWrap = false
    }

    private func backTab(_ n: Int) {
        for _ in 0..<n { cursorX = cursorX == 0 ? 0 : ((cursorX - 1) / 8) * 8 }
        pendingWrap = false
    }

    private func lineFeed() {
        if cursorY == scrollBottom {
            scrollUp(1)
        } else if cursorY < rows - 1 {
            cursorY += 1
        }
        pendingWrap = false
    }

    private func reverseIndex() {
        if cursorY == scrollTop {
            scrollDown(1)
        } else if cursorY > 0 {
            cursorY -= 1
        }
        pendingWrap = false
    }

    private func saveCursor() {
        saved = SavedCursor(x: cursorX, y: cursorY, pen: pen, origin: originMode, lineDrawing: g0LineDrawing)
    }

    private func restoreCursor() {
        cursorX = min(saved.x, cols - 1)
        cursorY = min(saved.y, rows - 1)
        pen = saved.pen
        originMode = saved.origin
        g0LineDrawing = saved.lineDrawing
        pendingWrap = false
    }

    // MARK: scrolling and editing

    private func scrollUp(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        guard count > 0 else { return }
        for _ in 0..<count {
            let gone = lines.remove(at: scrollTop)
            if scrollTop == 0 && !usingAltScreen { scrollback.append(gone) }
            lines.insert(blankLine(), at: scrollBottom)
        }
        if scrollback.count > maxScrollback + 256 {
            scrollback.removeFirst(scrollback.count - maxScrollback)
        }
    }

    private func scrollDown(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        guard count > 0 else { return }
        for _ in 0..<count {
            lines.remove(at: scrollBottom)
            lines.insert(blankLine(), at: scrollTop)
        }
    }

    private func insertLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            lines.remove(at: scrollBottom)
            lines.insert(blankLine(), at: cursorY)
        }
        cursorX = 0
        pendingWrap = false
    }

    private func deleteLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            lines.remove(at: cursorY)
            lines.insert(blankLine(), at: scrollBottom)
        }
        cursorX = 0
        pendingWrap = false
    }

    private func insertBlanks(_ n: Int) {
        let n = min(n, cols - cursorX)
        guard n > 0 else { return }
        lines[cursorY].insert(contentsOf: Array(repeating: blank, count: n), at: cursorX)
        lines[cursorY].removeLast(n)
        pendingWrap = false
    }

    private func deleteChars(_ n: Int) {
        let n = min(n, cols - cursorX)
        guard n > 0 else { return }
        lines[cursorY].removeSubrange(cursorX..<(cursorX + n))
        lines[cursorY].append(contentsOf: Array(repeating: blank, count: n))
        pendingWrap = false
    }

    private func eraseChars(_ n: Int) {
        let end = min(cols, cursorX + n)
        for x in cursorX..<end { lines[cursorY][x] = blank }
        pendingWrap = false
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            for y in (cursorY + 1)..<rows { lines[y] = blankLine() }
        case 1:
            for y in 0..<cursorY { lines[y] = blankLine() }
            eraseLine(1)
        case 2:
            for y in 0..<rows { lines[y] = blankLine() }
        case 3:
            scrollback.removeAll()
        default:
            break
        }
    }

    private func eraseLine(_ mode: Int) {
        let range: Range<Int>
        switch mode {
        case 0: range = cursorX..<cols
        case 1: range = 0..<min(cols, cursorX + 1)
        default: range = 0..<cols
        }
        for x in range { lines[cursorY][x] = blank }
        pendingWrap = false
    }

    private func setScrollRegion(_ top: Int, _ bottom: Int) {
        let t = max(0, min(rows - 1, top))
        let b = max(0, min(rows - 1, bottom))
        guard t < b else { return }
        scrollTop = t
        scrollBottom = b
        setPosition(row: 0, col: 0)
    }

    // MARK: modes, attributes, replies

    private func setModes(_ priv: UInt8, _ on: Bool) {
        for p in params where p >= 0 {
            if priv == UInt8(ascii: "?") {
                switch p {
                case 1: appCursorKeys = on
                case 6: originMode = on; setPosition(row: 0, col: 0)
                case 7: autowrap = on
                case 25: cursorVisible = on
                case 47, 1047: switchScreen(alt: on, saveCursor: false)
                case 1049: switchScreen(alt: on, saveCursor: true)
                case 2004: bracketedPaste = on
                default: break                           // mouse, focus events, sync output: unused
                }
            } else if priv == 0, p == 4 {
                insertMode = on
            }
        }
    }

    private func switchScreen(alt: Bool, saveCursor save: Bool) {
        guard alt != usingAltScreen else { return }
        if alt {
            if save { saveCursor() }
            mainBackup = lines
            usingAltScreen = true
            lines = Array(repeating: Array(repeating: TermCell(), count: cols), count: rows)
        } else {
            lines = mainBackup ?? Array(repeating: Array(repeating: TermCell(), count: cols), count: rows)
            mainBackup = nil
            usingAltScreen = false
            if save { restoreCursor() }
        }
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
    }

    private func selectGraphicRendition() {
        var i = 0
        while i < params.count {
            let p = max(0, params[i])
            switch p {
            case 0: pen = TermCell()
            case 1: pen.flags |= TermCell.bold
            case 2: pen.flags |= TermCell.faint
            case 3: pen.flags |= TermCell.italic
            case 4, 21: pen.flags |= TermCell.underline
            case 7: pen.flags |= TermCell.inverse
            case 8: pen.flags |= TermCell.hidden
            case 9: pen.flags |= TermCell.strike
            case 22: pen.flags &= ~(TermCell.bold | TermCell.faint)
            case 23: pen.flags &= ~TermCell.italic
            case 24: pen.flags &= ~TermCell.underline
            case 27: pen.flags &= ~TermCell.inverse
            case 28: pen.flags &= ~TermCell.hidden
            case 29: pen.flags &= ~TermCell.strike
            case 30...37: pen.fg = TermColor.indexed(p - 30)
            case 39: pen.fg = 0
            case 40...47: pen.bg = TermColor.indexed(p - 40)
            case 49: pen.bg = 0
            case 90...97: pen.fg = TermColor.indexed(p - 90 + 8)
            case 100...107: pen.bg = TermColor.indexed(p - 100 + 8)
            case 38, 48:
                var color: UInt32?
                if i + 2 < params.count, params[i + 1] == 5 {
                    color = TermColor.indexed(params[i + 2])
                    i += 2
                } else if i + 1 < params.count, params[i + 1] == 2 {
                    var j = i + 2
                    if j + 3 < params.count, params[j] == -1 { j += 1 }      // 38:2::r:g:b (empty color space)
                    if j + 2 < params.count {
                        color = TermColor.rgb(params[j], params[j + 1], params[j + 2])
                        i = j + 2
                    } else {
                        i = params.count
                    }
                }
                if let color {
                    if p == 38 { pen.fg = color } else { pen.bg = color }
                }
            default:
                break
            }
            i += 1
        }
    }

    private func deviceAttributes(_ priv: UInt8) {
        if priv == 0 {
            respond("\u{1B}[?62;22c")                     // VT220 with ANSI color
        } else if priv == UInt8(ascii: ">") {
            respond("\u{1B}[>0;10;1c")
        }
    }

    private func deviceStatus(_ code: Int) {
        if code == 5 {
            respond("\u{1B}[0n")
        } else if code == 6 {
            let row = originMode ? cursorY - scrollTop : cursorY
            respond("\u{1B}[\(row + 1);\(cursorX + 1)R")
        }
    }

    private func respond(_ s: String) { onResponse?(Array(s.utf8)) }

    private func softReset() {
        pen = TermCell()
        cursorVisible = true
        insertMode = false
        originMode = false
        autowrap = true
        appCursorKeys = false
        scrollTop = 0
        scrollBottom = rows - 1
        g0LineDrawing = false
        pendingWrap = false
        saved = SavedCursor()
    }

    func fullReset() {
        if usingAltScreen { switchScreen(alt: false, saveCursor: false) }
        softReset()
        bracketedPaste = false
        state = .ground
        lines = Array(repeating: Array(repeating: TermCell(), count: cols), count: rows)
        cursorX = 0
        cursorY = 0
    }

    // MARK: resize

    func resize(cols newCols: Int, rows newRows: Int) {
        let newCols = max(2, newCols), newRows = max(2, newRows)
        guard newCols != cols || newRows != rows else { return }
        if usingAltScreen {
            lines = reshape(lines, cursorY: &cursorY, cols: newCols, rows: newRows, keepHistory: false)
            if let main = mainBackup {
                var y = saved.y
                mainBackup = reshape(main, cursorY: &y, cols: newCols, rows: newRows, keepHistory: true)
                saved.y = y
            }
        } else {
            lines = reshape(lines, cursorY: &cursorY, cols: newCols, rows: newRows, keepHistory: true)
        }
        cols = newCols
        rows = newRows
        cursorX = min(cursorX, cols - 1)
        saved.x = min(saved.x, cols - 1)
        saved.y = min(saved.y, rows - 1)
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
    }

    /// Fits a screen buffer to a new size, keeping the cursor line visible. Lines pushed off the
    /// top go to scrollback; when the screen grows, history is pulled back down (like Terminal.app).
    private func reshape(_ buffer: [[TermCell]], cursorY: inout Int, cols newCols: Int, rows newRows: Int,
                         keepHistory: Bool) -> [[TermCell]] {
        var buf = buffer.map { Self.fit($0, newCols) }
        if buf.count > newRows {
            let excess = buf.count - newRows
            let fromTop = min(excess, max(0, cursorY - (newRows - 1)))
            if fromTop > 0 {
                if keepHistory { scrollback.append(contentsOf: buf.prefix(fromTop)) }
                buf.removeFirst(fromTop)
                cursorY -= fromTop
            }
            if buf.count > newRows { buf.removeLast(buf.count - newRows) }
        } else if buf.count < newRows {
            var missing = newRows - buf.count
            if keepHistory && !scrollback.isEmpty {
                let pull = min(missing, scrollback.count)
                buf.insert(contentsOf: scrollback.suffix(pull).map { Self.fit($0, newCols) }, at: 0)
                scrollback.removeLast(pull)
                cursorY += pull
                missing -= pull
            }
            buf.append(contentsOf: Array(repeating: Array(repeating: TermCell(), count: newCols), count: missing))
        }
        cursorY = max(0, min(newRows - 1, cursorY))
        return buf
    }

    private static func fit(_ line: [TermCell], _ n: Int) -> [TermCell] {
        if line.count == n { return line }
        if line.count > n { return Array(line.prefix(n)) }
        return line + Array(repeating: TermCell(), count: n - line.count)
    }

    // MARK: tables

    /// DEC special graphics for 0x60...0x7E (box drawing used by curses programs).
    private static let decGraphics: [UInt32] = [
        0x25C6, 0x2592, 0x2409, 0x240C, 0x240D, 0x240A, 0x00B0, 0x00B1, 0x2424, 0x240B, 0x2518, 0x2510,
        0x250C, 0x2514, 0x253C, 0x23BA, 0x23BB, 0x2500, 0x23BC, 0x23BD, 0x251C, 0x2524, 0x2534, 0x252C,
        0x2502, 0x2264, 0x2265, 0x03C0, 0x2260, 0x00A3, 0x00B7,
    ]

    /// Column width of a code point (0 = combining, 2 = wide CJK / emoji), close to wcwidth().
    static func width(of u: UInt32) -> Int {
        if u < 0x0300 { return 1 }
        switch u {
        case 0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x0610...0x061A, 0x064B...0x065F,
             0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF,
             0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064, 0x20D0...0x20FF,
             0xFE00...0xFE0F, 0xFE20...0xFE2F, 0xFEFF, 0xE0100...0xE01EF:
            return 0
        case 0x1100...0x115F, 0x231A...0x231B, 0x2329...0x232A, 0x23E9...0x23EC, 0x23F0, 0x23F3,
             0x25FD...0x25FE, 0x2614...0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA...0x26AB,
             0x26BD...0x26BE, 0x26C4...0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2...0x26F3, 0x26F5, 0x26FA,
             0x26FD, 0x2705, 0x270A...0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755, 0x2757,
             0x2795...0x2797, 0x27B0, 0x27BF, 0x2B1B...0x2B1C, 0x2B50, 0x2B55,
             0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
             0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F004, 0x1F0CF, 0x1F18E, 0x1F191...0x1F19A,
             0x1F200...0x1F251, 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F7E0...0x1F7EB,
             0x1F90C...0x1F9FF, 0x1FA70...0x1FAFF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}
