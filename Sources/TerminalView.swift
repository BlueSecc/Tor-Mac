import AppKit
import SwiftUI

/// Draws the Tor shell's screen and turns keyboard / mouse input into terminal bytes.
final class TerminalNSView: NSView, TerminalDisplay {
    private let session = TorShellSession.shared
    private let fontSize: CGFloat = 12.5
    private var fonts: [UInt8: NSFont] = [:]
    private var colors: [UInt64: NSColor] = [:]
    private var cellW: CGFloat = 7.5
    private var cellH: CGFloat = 16
    private var textY: CGFloat = 0
    var pad = CGSize(width: 2, height: 2) {           // inner margin around the cell grid
        didSet { if pad != oldValue { updateGrid() } }
    }

    private var scrollTop: Int?               // absolute first visible line while scrolled back; nil = live
    private var wheelRemainder: CGFloat = 0
    private var selAnchor: Caret?
    private var selHead: Caret?
    private var dragging = false
    private var focused = false
    private var wantsFocus = false

    struct Caret: Comparable {
        var line: Int
        var col: Int
        static func < (a: Caret, b: Caret) -> Bool { a.line != b.line ? a.line < b.line : a.col < b.col }
    }

    // palette tuned for the navy HUD (ANSI 0–15)
    private static let palette16: [UInt32] = [
        0x1E293B, 0xF87171, 0x4ADE80, 0xFACC15, 0x60A5FA, 0xC084FC, 0x22D3EE, 0xCBD5E1,
        0x64748B, 0xFCA5A5, 0x86EFAC, 0xFDE68A, 0x93C5FD, 0xD8B4FE, 0x67E8F9, 0xF8FAFC,
    ]
    private static let cubeLevels: [UInt32] = [0, 95, 135, 175, 215, 255]
    private static let defaultFG: UInt32 = 0xE2E8F0
    private static let defaultBG: UInt32 = 0x020817
    private static let neon: UInt32 = 0x38BDF8

    override init(frame: NSRect) {
        super.init(frame: frame)
        measure()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        session.display = self
        updateGrid()
        if wantsFocus { DispatchQueue.main.async { [weak self] in self?.takeFocus() } }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGrid()
    }

    func requestFocus() {
        wantsFocus = true
        if window != nil { DispatchQueue.main.async { [weak self] in self?.takeFocus() } }
    }

    func detach() {
        if session.display === self { session.display = nil }
    }

    private func takeFocus() {
        guard let window else { return }
        wantsFocus = false
        window.makeFirstResponder(self)
    }

    override func becomeFirstResponder() -> Bool {
        focused = true
        needsDisplay = true
        DispatchQueue.main.async { CodeEditorStore.shared.bringToFront(.shell) }    // clicked: shell in front
        return true
    }

    override func resignFirstResponder() -> Bool {
        focused = false
        needsDisplay = true
        return true
    }

    func terminalDidChange() {
        if let top = scrollTop, top >= session.screen.historyCount { scrollTop = nil }
        needsDisplay = true
    }

    private func updateGrid() {
        guard window != nil, bounds.width > 80, bounds.height > 40 else { return }
        let cols = max(20, Int((bounds.width - 2 * pad.width) / cellW))
        let rows = max(4, Int((bounds.height - 2 * pad.height) / cellH))
        session.resize(cols: cols, rows: rows)
        session.startIfNeeded()
        needsDisplay = true
    }

    // MARK: metrics, fonts, colors

    private func font(_ flags: UInt8) -> NSFont {
        let key = flags & (TermCell.bold | TermCell.italic)
        if let f = fonts[key] { return f }
        var f = NSFont.monospacedSystemFont(ofSize: fontSize, weight: key & TermCell.bold != 0 ? .bold : .regular)
        if key & TermCell.italic != 0 { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        fonts[key] = f
        return f
    }

    private func measure() {
        let base = font(0)
        cellW = ("M" as NSString).size(withAttributes: [.font: base]).width
        let natural = ceil(base.ascender - base.descender + base.leading)
        cellH = ceil(natural * 1.2)
        textY = floor((cellH - natural) / 2)
    }

    private func color(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        let key = UInt64(rgb) | UInt64(alpha * 100) << 32
        if let c = colors[key] { return c }
        let c = NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                        blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
        colors[key] = c
        return c
    }

    private func rgb(_ packed: UInt32) -> UInt32 {
        if packed & 0x0200_0000 != 0 { return packed & 0xFF_FFFF }
        let i = Int(packed & 0xFF)
        if i < 16 { return Self.palette16[i] }
        if i < 232 {
            let n = i - 16
            return Self.cubeLevels[n / 36] << 16 | Self.cubeLevels[(n / 6) % 6] << 8 | Self.cubeLevels[n % 6]
        }
        let g = UInt32(8 + (i - 232) * 10)
        return g << 16 | g << 8 | g
    }

    /// Final foreground / background of a cell (nil background = transparent).
    private func resolve(_ cell: TermCell) -> (fg: UInt32, bg: UInt32?) {
        var fg = cell.fg == 0 ? Self.defaultFG : rgb(cell.fg)
        var bg: UInt32? = cell.bg == 0 ? nil : rgb(cell.bg)
        if cell.flags & TermCell.bold != 0, cell.fg >> 24 == 1, cell.fg & 0xFF < 8 {
            fg = Self.palette16[Int(cell.fg & 0xFF) + 8]        // bold brightens the basic 8 colors
        }
        if cell.flags & TermCell.inverse != 0 {
            let oldFG = fg
            fg = bg ?? Self.defaultBG
            bg = oldFG
        }
        return (fg, bg)
    }

    // MARK: drawing

    private var firstVisibleLine: Int {
        let history = session.screen.historyCount
        return min(scrollTop ?? history, history)
    }

    private func cellRect(_ from: Int, _ to: Int, y: CGFloat) -> NSRect {
        let x0 = (pad.width + CGFloat(from) * cellW).rounded(.down)
        let x1 = (pad.width + CGFloat(to) * cellW).rounded(.down)
        return NSRect(x: x0, y: y, width: x1 - x0, height: cellH)
    }

    override func draw(_ dirtyRect: NSRect) {
        let screen = session.screen
        let top = firstVisibleLine
        let selection = orderedSelection
        for row in 0..<screen.rows {
            let y = pad.height + CGFloat(row) * cellH
            guard NSRect(x: 0, y: y, width: bounds.width, height: cellH).intersects(dirtyRect),
                  let cells = screen.line(at: top + row) else { continue }
            drawRow(cells, line: top + row, y: y, selection: selection)
        }
        drawCursor(top: top)
    }

    private func drawRow(_ cells: [TermCell], line: Int, y: CGFloat, selection: (Caret, Caret)?) {
        let n = cells.count
        // backgrounds
        var x = 0
        while x < n {
            guard let bg = resolve(cells[x]).bg else { x += 1; continue }
            var end = x + 1
            while end < n, resolve(cells[end]).bg == bg { end += 1 }
            color(bg).setFill()
            cellRect(x, end, y: y).fill()
            x = end
        }
        // selection
        if let (s, e) = selection, line >= s.line, line <= e.line {
            let from = line == s.line ? s.col : 0
            let to = min(line == e.line ? e.col : n, n)
            if to > from {
                color(Self.neon, alpha: 0.32).setFill()
                cellRect(from, to, y: y).fill()
            }
        }
        // text: ASCII runs in one go, anything else one cell at a time so the grid stays exact
        var i = 0
        while i < n {
            let cell = cells[i]
            if cell.flags & TermCell.wideTail != 0 { i += 1; continue }
            let ascii = cell.scalar < 0x80
            if ascii, cell.scalar == 0x20, cell.flags & (TermCell.underline | TermCell.strike) == 0 { i += 1; continue }
            var end = i + 1
            if ascii {
                while end < n, cells[end].scalar < 0x80, cells[end].fg == cell.fg, cells[end].bg == cell.bg,
                      cells[end].flags == cell.flags { end += 1 }
            } else if end < n, cells[end].flags & TermCell.wideTail != 0 {
                end += 1
            }
            if ascii || !drawShapeGlyph(cell, col: i, y: y) {
                drawText(cells[i..<end], col: i, y: y, style: cell)
            }
            i = end
        }
    }

    // MARK: box drawing & block elements, drawn as shapes so lines join across cells exactly

    private struct Box { var l: UInt8 = 0, r: UInt8 = 0, u: UInt8 = 0, d: UInt8 = 0 }   // 0 none 1 light 2 heavy 3 double

    private static let boxes: [UInt32: Box] = {
        var m: [UInt32: Box] = [:]
        for u: UInt32 in [0x2500, 0x2504, 0x2508, 0x254C] { m[u] = Box(l: 1, r: 1) }
        for u: UInt32 in [0x2501, 0x2505, 0x2509, 0x254D] { m[u] = Box(l: 2, r: 2) }
        for u: UInt32 in [0x2502, 0x2506, 0x250A, 0x254E] { m[u] = Box(u: 1, d: 1) }
        for u: UInt32 in [0x2503, 0x2507, 0x250B, 0x254F] { m[u] = Box(u: 2, d: 2) }
        m[0x2550] = Box(l: 3, r: 3)
        m[0x2551] = Box(u: 3, d: 3)
        // (light, heavy, double) code points and the arms they have: left, right, up, down
        let joints: [(UInt32, UInt32, UInt32, Bool, Bool, Bool, Bool)] = [
            (0x250C, 0x250F, 0x2554, false, true, false, true),    // ┌
            (0x2510, 0x2513, 0x2557, true, false, false, true),    // ┐
            (0x2514, 0x2517, 0x255A, false, true, true, false),    // └
            (0x2518, 0x251B, 0x255D, true, false, true, false),    // ┘
            (0x251C, 0x2523, 0x2560, false, true, true, true),     // ├
            (0x2524, 0x252B, 0x2563, true, false, true, true),     // ┤
            (0x252C, 0x2533, 0x2566, true, true, false, true),     // ┬
            (0x2534, 0x253B, 0x2569, true, true, true, false),     // ┴
            (0x253C, 0x254B, 0x256C, true, true, true, true),      // ┼
        ]
        for (light, heavy, double, l, r, u, d) in joints {
            for (code, w) in [(light, UInt8(1)), (heavy, 2), (double, 3)] {
                m[code] = Box(l: l ? w : 0, r: r ? w : 0, u: u ? w : 0, d: d ? w : 0)
            }
        }
        m[0x2574] = Box(l: 1); m[0x2575] = Box(u: 1); m[0x2576] = Box(r: 1); m[0x2577] = Box(d: 1)
        m[0x2578] = Box(l: 2); m[0x2579] = Box(u: 2); m[0x257A] = Box(r: 2); m[0x257B] = Box(d: 2)
        return m
    }()

    /// Returns false when the character is not one we draw ourselves (the font draws it).
    private func drawShapeGlyph(_ cell: TermCell, col: Int, y: CGFloat) -> Bool {
        let u = cell.scalar
        guard u >= 0x2500, u <= 0x259F else { return false }
        if cell.flags & TermCell.hidden != 0 { return true }
        let r = cellRect(col, col + 1, y: y)
        let fg = color(resolve(cell).fg, alpha: cell.flags & TermCell.faint != 0 ? 0.55 : 1)
        fg.setFill()
        fg.setStroke()
        if u >= 0x2580 { return drawBlock(u, in: r) }
        let t: CGFloat = 1                                      // light line, in points
        let cx = (r.minX + r.width / 2).rounded(.down) + 0.5
        let cy = (r.minY + r.height / 2).rounded(.down) + 0.5
        if (0x256D...0x2570).contains(u) {                      // rounded corners ╭ ╮ ╯ ╰
            let rad = min(r.width, r.height) / 2
            let sx: CGFloat = (u == 0x256D || u == 0x2570) ? 1 : -1      // horizontal arm towards +x?
            let sy: CGFloat = (u == 0x256D || u == 0x256E) ? 1 : -1      // vertical arm towards +y?
            let path = NSBezierPath()
            path.move(to: NSPoint(x: sx > 0 ? r.maxX : r.minX, y: cy))
            path.line(to: NSPoint(x: cx + sx * rad, y: cy))
            path.appendArc(from: NSPoint(x: cx, y: cy), to: NSPoint(x: cx, y: cy + sy * rad), radius: rad)
            path.line(to: NSPoint(x: cx, y: sy > 0 ? r.maxY : r.minY))
            path.lineWidth = t
            path.stroke()
            return true
        }
        guard let box = Self.boxes[u] else { return false }
        let widest = CGFloat(max(box.l, box.r, box.u, box.d) == 2 ? 2 : 1) * t
        func horizontal(_ x0: CGFloat, _ x1: CGFloat, _ yc: CGFloat, _ th: CGFloat) {
            NSRect(x: min(x0, x1), y: yc - th / 2, width: abs(x1 - x0), height: th).fill()
        }
        func vertical(_ y0: CGFloat, _ y1: CGFloat, _ xc: CGFloat, _ th: CGFloat) {
            NSRect(x: xc - th / 2, y: min(y0, y1), width: th, height: abs(y1 - y0)).fill()
        }
        let g: CGFloat = 1.5                                    // half the spacing of double lines
        let arms = [box.l, box.r, box.u, box.d].filter { $0 > 0 }.count
        let doubleCorner = arms == 2 && box.l + box.r == 3 && box.u + box.d == 3 && max(box.l, box.r, box.u, box.d) == 3
        if doubleCorner {
            // ╔ ╗ ╚ ╝: outer and inner lines meet exactly
            let sx: CGFloat = box.r == 3 ? 1 : -1, sy: CGFloat = box.d == 3 ? 1 : -1
            let edgeX = sx > 0 ? r.maxX : r.minX, edgeY = sy > 0 ? r.maxY : r.minY
            horizontal(cx - sx * g - sx * t / 2, edgeX, cy - sy * g, t)
            horizontal(cx + sx * g - sx * t / 2, edgeX, cy + sy * g, t)
            vertical(cy - sy * g - sy * t / 2, edgeY, cx - sx * g, t)
            vertical(cy + sy * g - sy * t / 2, edgeY, cx + sx * g, t)
            return true
        }
        for (w, toward) in [(box.l, r.minX), (box.r, r.maxX)] where w > 0 {
            let from = toward < cx ? cx + widest / 2 : cx - widest / 2
            if w == 3 {
                horizontal(from, toward, cy - g, t)
                horizontal(from, toward, cy + g, t)
            } else {
                horizontal(from, toward, cy, CGFloat(w) * t)
            }
        }
        for (w, toward) in [(box.u, r.minY), (box.d, r.maxY)] where w > 0 {
            let from = toward < cy ? cy + widest / 2 : cy - widest / 2
            if w == 3 {
                vertical(from, toward, cx - g, t)
                vertical(from, toward, cx + g, t)
            } else {
                vertical(from, toward, cx, CGFloat(w) * t)
            }
        }
        return true
    }

    /// U+2580–U+259F: halves, eighths (progress bars, sparklines), shades, quadrants.
    private func drawBlock(_ u: UInt32, in r: NSRect) -> Bool {
        let w = r.width, h = r.height
        switch u {
        case 0x2580: NSRect(x: r.minX, y: r.minY, width: w, height: (h / 2).rounded()).fill()
        case 0x2581...0x2588:
            let part = (h * CGFloat(u - 0x2580) / 8).rounded()
            NSRect(x: r.minX, y: r.maxY - part, width: w, height: part).fill()
        case 0x2589...0x258F:
            NSRect(x: r.minX, y: r.minY, width: (w * CGFloat(0x2590 - u) / 8).rounded(), height: h).fill()
        case 0x2590:
            let half = (w / 2).rounded()
            NSRect(x: r.maxX - half, y: r.minY, width: half, height: h).fill()
        case 0x2591...0x2593:                                      // ░ ▒ ▓ (fill colour is already set)
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            c.setAlpha(CGFloat(u - 0x2590) * 0.25)
            NSRect(x: r.minX, y: r.minY, width: w, height: h).fill(using: .sourceOver)
            c.restoreGState()
        case 0x2594: NSRect(x: r.minX, y: r.minY, width: w, height: max(1, (h / 8).rounded())).fill()
        case 0x2595:
            let part = max(1, (w / 8).rounded())
            NSRect(x: r.maxX - part, y: r.minY, width: part, height: h).fill()
        case 0x2596...0x259F:
            let masks: [UInt8] = [4, 8, 1, 13, 9, 7, 11, 2, 6, 14]   // UL 1 · UR 2 · LL 4 · LR 8
            let m = masks[Int(u - 0x2596)]
            let hw = (w / 2).rounded(), hh = (h / 2).rounded()
            if m & 1 != 0 { NSRect(x: r.minX, y: r.minY, width: hw, height: hh).fill() }
            if m & 2 != 0 { NSRect(x: r.minX + hw, y: r.minY, width: w - hw, height: hh).fill() }
            if m & 4 != 0 { NSRect(x: r.minX, y: r.minY + hh, width: hw, height: h - hh).fill() }
            if m & 8 != 0 { NSRect(x: r.minX + hw, y: r.minY + hh, width: w - hw, height: h - hh).fill() }
        default:
            return false
        }
        return true
    }

    private func drawText(_ run: ArraySlice<TermCell>, col: Int, y: CGFloat, style: TermCell, overrideFG: UInt32? = nil) {
        if style.flags & TermCell.hidden != 0 { return }
        var scalars = String.UnicodeScalarView()
        for c in run where c.flags & TermCell.wideTail == 0 {
            scalars.append(Unicode.Scalar(c.scalar) ?? " ")
        }
        let fg = color(overrideFG ?? resolve(style).fg, alpha: style.flags & TermCell.faint != 0 ? 0.55 : 1)
        let x = pad.width + CGFloat(col) * cellW
        NSAttributedString(string: String(scalars), attributes: [
            .font: font(style.flags), .foregroundColor: fg, .ligature: 0, .kern: 0,
        ]).draw(at: NSPoint(x: x, y: y + textY))
        if style.flags & (TermCell.underline | TermCell.strike) != 0 {
            fg.setFill()
            let r = cellRect(col, col + run.count, y: y)
            if style.flags & TermCell.underline != 0 {
                NSRect(x: r.minX, y: y + cellH - textY - 2, width: r.width, height: 1).fill()
            }
            if style.flags & TermCell.strike != 0 {
                NSRect(x: r.minX, y: (y + cellH / 2).rounded(), width: r.width, height: 1).fill()
            }
        }
    }

    private func drawCursor(top: Int) {
        let screen = session.screen
        guard session.isRunning, screen.cursorVisible else { return }
        let line = screen.historyCount + screen.cursorY
        let row = line - top
        guard row >= 0, row < screen.rows, let cells = screen.line(at: line) else { return }
        let x = min(screen.cursorX, cells.count - 1)
        let wide = x + 1 < cells.count && cells[x + 1].flags & TermCell.wideTail != 0
        let y = pad.height + CGFloat(row) * cellH
        let r = cellRect(x, x + (wide ? 2 : 1), y: y)
        if focused {
            color(Self.neon, alpha: 0.9).setFill()
            r.fill()
            if cells[x].scalar != 0x20 {
                drawText(cells[x...x], col: x, y: y, style: cells[x], overrideFG: Self.defaultBG)
            }
        } else {
            color(Self.neon, alpha: 0.7).setStroke()
            let path = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            path.lineWidth = 1
            path.stroke()
        }
    }

    // MARK: keyboard

    override func keyDown(with event: NSEvent) {
        let screen = session.screen
        // PageUp / PageDown scroll the history (programs on the alternate screen get the keys)
        if !screen.usingAltScreen, event.keyCode == 116 || event.keyCode == 121,
           !event.modifierFlags.contains(.shift) {
            scroll(by: (event.keyCode == 116 ? 1 : -1) * max(1, screen.rows - 1))
            return
        }
        guard let bytes = Self.encode(event, appCursor: screen.appCursorKeys) else { return }
        clearSelection()
        scrollTop = nil
        NSCursor.setHiddenUntilMouseMoves(true)
        session.send(bytes)
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad])
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        switch event.keyCode {
        case 123: sendKey([0x01]); return true             // ⌘← beginning of line (^A)
        case 124: sendKey([0x05]); return true             // ⌘→ end of line (^E)
        case 51: sendKey([0x15]); return true              // ⌘⌫ delete line (^U)
        case 40:                                           // ⌘K clear
            clearSelection()
            scrollTop = nil
            session.clear()
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    private func sendKey(_ bytes: [UInt8]) {
        clearSelection()
        scrollTop = nil
        session.send(bytes)
        needsDisplay = true
    }

    /// xterm key encoding. Option works as Meta unless the layout needs it to type a character.
    static func encode(_ e: NSEvent, appCursor: Bool) -> [UInt8]? {
        let f = e.modifierFlags
        let shift = f.contains(.shift), opt = f.contains(.option), ctrl = f.contains(.control)
        let mod = 1 + (shift ? 1 : 0) + (opt ? 2 : 0) + (ctrl ? 4 : 0)
        func csi(_ s: String) -> [UInt8] { Array("\u{1B}[\(s)".utf8) }
        func cursor(_ c: String) -> [UInt8] {
            mod > 1 ? csi("1;\(mod)\(c)") : Array((appCursor ? "\u{1B}O\(c)" : "\u{1B}[\(c)").utf8)
        }
        func tilde(_ n: Int) -> [UInt8] { mod > 1 ? csi("\(n);\(mod)~") : csi("\(n)~") }
        func ss3(_ c: String) -> [UInt8] { mod > 1 ? csi("1;\(mod)\(c)") : Array("\u{1B}O\(c)".utf8) }

        switch e.keyCode {
        case 36, 76: return opt ? [0x1B, 0x0D] : [0x0D]                       // Return, keypad Enter
        case 48: return shift ? csi("Z") : [0x09]                              // Tab / Shift-Tab
        case 51: return opt ? [0x1B, 0x7F] : (ctrl ? [0x08] : [0x7F])          // Backspace (⌥ = word)
        case 117: return tilde(3)                                              // Forward delete
        case 53: return [0x1B]                                                 // Escape
        case 126: return cursor("A")
        case 125: return cursor("B")
        case 124: return opt && !shift && !ctrl ? Array("\u{1B}f".utf8) : cursor("C")   // ⌥→ word right
        case 123: return opt && !shift && !ctrl ? Array("\u{1B}b".utf8) : cursor("D")   // ⌥← word left
        case 115: return cursor("H")                                           // Home
        case 119: return cursor("F")                                           // End
        case 116: return tilde(5)                                              // Page Up
        case 121: return tilde(6)                                              // Page Down
        case 114: return tilde(2)                                              // Insert / Help
        case 122: return ss3("P")
        case 120: return ss3("Q")
        case 99: return ss3("R")
        case 118: return ss3("S")
        case 96: return tilde(15)
        case 97: return tilde(17)
        case 98: return tilde(18)
        case 100: return tilde(19)
        case 101: return tilde(20)
        case 109: return tilde(21)
        case 103: return tilde(23)
        case 111: return tilde(24)
        default: break
        }

        if ctrl, let base = e.charactersIgnoringModifiers?.unicodeScalars.first {
            var byte: UInt8?
            switch base.value {
            case 0x61...0x7A: byte = UInt8(base.value - 0x60)                 // a–z
            case 0x41...0x5A: byte = UInt8(base.value - 0x40)                 // A–Z
            case 0x40, 0x20, 0x32: byte = 0x00                                 // @ space 2
            case 0x5B, 0x33: byte = 0x1B                                       // [ 3
            case 0x5C, 0x34: byte = 0x1C                                       // \ 4
            case 0x5D, 0x35: byte = 0x1D                                       // ] 5
            case 0x5E, 0x36: byte = 0x1E                                       // ^ 6
            case 0x5F, 0x2D, 0x37, 0x2F: byte = 0x1F                           // _ - 7 /
            case 0x3F, 0x38: byte = 0x7F                                       // ? 8
            default: break
            }
            if let byte { return opt ? [0x1B, byte] : [byte] }
        }

        let chars = e.characters ?? ""
        if opt, !ctrl {
            if let produced = chars.unicodeScalars.first, produced.isASCII, produced.value >= 0x20 {
                return Array(chars.utf8)                                       // layout needs ⌥ for this
            }
            if let base = e.charactersIgnoringModifiers, let s = base.unicodeScalars.first,
               s.isASCII, s.value >= 0x20 {
                return [0x1B] + Array(base.utf8)                               // Meta
            }
        }
        guard let first = chars.unicodeScalars.first, !(0xF700...0xF8FF).contains(first.value) else { return nil }
        return Array(chars.utf8)
    }

    // MARK: copy / paste

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string), !raw.isEmpty else { return }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if session.screen.bracketedPaste {
            text = "\u{1B}[200~" + text.replacingOccurrences(of: "\u{1B}[201~", with: "") + "\u{1B}[201~"
        }
        sendKey(Array(text.utf8))
    }

    override func selectAll(_ sender: Any?) {
        let screen = session.screen
        selAnchor = Caret(line: 0, col: 0)
        selHead = Caret(line: screen.historyCount + screen.rows - 1, col: screen.cols)
        needsDisplay = true
    }

    // MARK: mouse: selection and scrolling

    private var orderedSelection: (Caret, Caret)? {
        guard let a = selAnchor, let b = selHead, a != b else { return nil }
        return a < b ? (a, b) : (b, a)
    }

    private func clearSelection() {
        if selAnchor != nil || selHead != nil {
            selAnchor = nil
            selHead = nil
            needsDisplay = true
        }
    }

    private func caret(at p: NSPoint) -> Caret {
        let screen = session.screen
        let row = max(0, min(screen.rows - 1, Int(floor((p.y - pad.height) / cellH))))
        let col = Int(((p.x - pad.width) / cellW).rounded())
        return Caret(line: firstVisibleLine + row, col: max(0, min(screen.cols, col)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        switch event.clickCount {
        case 2:
            selectWord(at: p)
        case 3...:
            let c = caret(at: p)
            selAnchor = Caret(line: c.line, col: 0)
            selHead = Caret(line: c.line, col: session.screen.cols)
        default:
            selAnchor = caret(at: p)
            selHead = selAnchor
            dragging = true
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let p = convert(event.locationInWindow, from: nil)
        if p.y < 0 { scroll(by: 1) } else if p.y > bounds.height { scroll(by: -1) }
        selHead = caret(at: p)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
    }

    private func selectWord(at p: NSPoint) {
        let line = caret(at: p).line
        let col = Int(floor((p.x - pad.width) / cellW))
        guard let cells = session.screen.line(at: line), col >= 0, col < cells.count else { return }
        let breakers = Set("()[]{}<>'\"`|;,".unicodeScalars.map(\.value))
        func isWord(_ i: Int) -> Bool {
            let s = cells[i].scalar
            return s > 0x20 && !breakers.contains(s)
        }
        guard isWord(col) else { return }
        var a = col, b = col
        while a > 0, isWord(a - 1) || cells[a - 1].flags & TermCell.wideTail != 0 { a -= 1 }
        while b + 1 < cells.count, isWord(b + 1) || cells[b + 1].flags & TermCell.wideTail != 0 { b += 1 }
        selAnchor = Caret(line: line, col: a)
        selHead = Caret(line: line, col: b + 1)
    }

    private func selectedText() -> String? {
        guard let (s, e) = orderedSelection else { return nil }
        var out: [String] = []
        for line in s.line...e.line {
            guard let cells = session.screen.line(at: line) else { continue }
            let from = min(line == s.line ? s.col : 0, cells.count)
            let to = min(line == e.line ? e.col : cells.count, cells.count)
            var scalars = String.UnicodeScalarView()
            if from < to {
                for c in cells[from..<to] where c.flags & TermCell.wideTail == 0 {
                    scalars.append(Unicode.Scalar(c.scalar) ?? " ")
                }
            }
            var text = String(scalars)
            while text.hasSuffix(" ") { text.removeLast() }
            out.append(text)
        }
        return out.joined(separator: "\n")
    }

    override func scrollWheel(with event: NSEvent) {
        var dy = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas { dy *= cellH }
        wheelRemainder += dy
        let lines = Int(wheelRemainder / cellH)
        guard lines != 0 else { return }
        wheelRemainder -= CGFloat(lines) * cellH
        let screen = session.screen
        if screen.usingAltScreen {
            // full-screen programs (less, man, vim): the wheel sends arrow keys
            let arrow = lines > 0 ? "A" : "B"
            let one = Array((screen.appCursorKeys ? "\u{1B}O\(arrow)" : "\u{1B}[\(arrow)").utf8)
            session.send(Array(repeating: one, count: min(abs(lines), 20)).flatMap { $0 })
        } else {
            scroll(by: lines)
        }
    }

    /// Positive = towards older lines.
    private func scroll(by lines: Int) {
        let history = session.screen.historyCount
        guard history > 0 else { return }
        let top = firstVisibleLine - lines
        scrollTop = top >= history ? nil : max(0, top)
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    // MARK: accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? { "Tor shell" }
    override func accessibilityValue() -> Any? {
        let screen = session.screen
        let top = firstVisibleLine
        return (0..<screen.rows).compactMap { row -> String? in
            guard let cells = screen.line(at: top + row) else { return nil }
            var scalars = String.UnicodeScalarView()
            for c in cells where c.flags & TermCell.wideTail == 0 { scalars.append(Unicode.Scalar(c.scalar) ?? " ") }
            return String(scalars).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }
}

/// SwiftUI wrapper; bump `focusToken` to put keyboard focus into the terminal.
struct TorTerminal: NSViewRepresentable {
    var focusToken: Int
    var inset = CGSize(width: 2, height: 2)

    final class Coordinator {
        var token: Int
        init(token: Int) { self.token = token }
    }

    func makeCoordinator() -> Coordinator { Coordinator(token: focusToken) }

    func makeNSView(context: Context) -> TerminalNSView {
        let view = TerminalNSView(frame: .zero)
        view.pad = inset
        view.requestFocus()
        return view
    }

    func updateNSView(_ view: TerminalNSView, context: Context) {
        view.pad = inset
        if context.coordinator.token != focusToken {
            context.coordinator.token = focusToken
            view.requestFocus()
        }
    }

    static func dismantleNSView(_ view: TerminalNSView, coordinator: Coordinator) {
        view.detach()
    }
}
