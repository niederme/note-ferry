import AppKit
import QuartzCore

// Live Markdown editor checks (S15), from spike 3: behaviour, VoiceOver and timing of the summary
// editor on a ~400 KB note. Run by scripts/test-editor.sh. Builds the editor in a transparent,
// click-through window so AppKit really draws, asserts, prints a results table, writes
// .build/editor/screenshot.png, then closes the window and exits.
//
// Behaviour and accessibility checks always fail the run. Timings are reported, and fail the run
// only with NF_EDITOR_TIMING=strict, because they depend on the Mac and its load: run strict on a
// quiet M1-class Air before a release (the plan's 16 ms per keystroke and 60 fps budget).

setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 820, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
window.appearance = NSAppearance(named: .aqua)
window.isReleasedWhenClosed = false
let ed = LiveMarkdownEditor.make(frame: window.contentView!.bounds)
window.contentView!.addSubview(ed.scrollView)
// AppKit skips drawing for a window that is entirely off screen, so the window sits on screen
// but fully transparent and click-through while the checks run (about 20 s), then closes.
let onScreen = ProcessInfo.processInfo.environment["NF_EDITOR_OFFSCREEN"] == nil
if onScreen, let screen = NSScreen.main {
    window.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY))
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.hasShadow = false
} else {
    window.setFrameOrigin(NSPoint(x: -6000, y: -6000))
}
window.orderFrontRegardless()
window.makeFirstResponder(ed.textView)

let tv = ed.textView, lm = ed.layoutManager, ts = tv.textStorage!, tc = tv.textContainer!
let clip = ed.scrollView.contentView
let undo = tv.undoManager!
undo.groupsByEvent = false
/// The checks' clock is main-thread time: it excludes the time spent blocked in forceDraw() waiting
/// for the asynchronously drawn text tile layer (see forceDraw), but includes the draw(_:) work itself.
var renderWait = 0.0
func now() -> Double { LiveMarkdownController.nowMS() - renderWait }
let debug = ProcessInfo.processInfo.environment["NF_EDITOR_DEBUG"] != nil

// MARK: helpers

struct Row { let name: String; let result: String; let pass: Bool? }
var rows: [Row] = []
var failures: [String] = []
func record(_ name: String, _ result: String, _ pass: Bool?) {
    rows.append(Row(name: name, result: result, pass: pass))
    if pass == false { failures.append(name) }
    print(String(format: "%@ %@: %@", pass == nil ? "  ·" : (pass! ? "PASS" : "FAIL"), name, result))
}
let strictTiming = ProcessInfo.processInfo.environment["NF_EDITOR_TIMING"] == "strict"
/// A timing against its budget: a failure only with NF_EDITOR_TIMING=strict, otherwise a note.
func timing(_ name: String, _ result: String, _ withinBudget: Bool) {
    record(name, withinBudget ? result : result + " (over budget)", strictTiming ? withinBudget : nil)
}
func check(_ name: String, _ cond: Bool, _ detail: String = "") { record(name, detail.isEmpty ? (cond ? "ok" : "failed") : detail, cond) }

func pct(_ a: [Double], _ p: Double) -> Double {
    guard !a.isEmpty else { return 0 }
    let s = a.sorted(); return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}
func summary(_ a: [Double]) -> String {
    String(format: "median %.2f ms, p95 %.2f ms, max %.2f ms (n=%d)", pct(a, 0.5), pct(a, 0.95), a.max() ?? 0, a.count)
}
/// Lets the controller's asynchronous restyle chunks run; returns wall time and chunk stats.
func drain() -> (ms: Double, chunks: Int, maxChunk: Double) {
    let c0 = ed.controller.chunksRun
    ed.controller.maxChunkMS = 0
    let t = now()
    while !ed.controller.pending.isEmpty { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
    return (now() - t, ed.controller.chunksRun - c0, ed.controller.maxChunkMS)
}
func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
/// Layout for the visible rect, then display. Layer-backed views draw their layer contents when the
/// Core Animation transaction commits, so force that drawing synchronously to make draw(_:) happen
/// inside the measurement. NSTextView's tile layer has drawsAsynchronously = true, and forcing
/// displayIfNeeded on it blocks this thread for 50 to 110 ms waiting on the render queue, a wait the
/// real display cycle never pays on the main thread. forceDraw() keeps the draw(_:) time on the
/// clock and takes that wait off it (it is reported separately as renderWait).
func forceDraw() {
    func walk(_ layer: CALayer?) {
        guard let layer else { return }
        layer.displayIfNeeded()
        layer.sublayers?.forEach(walk)
    }
    let t = LiveMarkdownController.nowMS(), d0 = MarkdownTextView.drawMS
    walk(window.contentView?.layer)
    let wall = LiveMarkdownController.nowMS() - t
    renderWait += max(0, wall - (MarkdownTextView.drawMS - d0))
}
func display() {
    lm.ensureLayout(forBoundingRect: tv.visibleRect, in: tc)
    window.displayIfNeeded()
    forceDraw()
}
var source: NSString { ts.mutableString }
func find(_ s: String, from: Int = 0) -> Int {
    let r = source.range(of: s, options: [], range: NSRange(location: from, length: source.length - from))
    precondition(r.location != NSNotFound, "missing \(s)")
    return r.location
}
func paragraph(at loc: Int) -> NSRange { source.paragraphRange(for: NSRange(location: loc, length: 0)) }
func text(of r: NSRange) -> String { source.substring(with: r) }
func glyphHidden(_ ci: Int) -> Bool {
    let g = lm.glyphIndexForCharacter(at: ci)
    return lm.propertyForGlyph(at: g) == .null
}
func anyHiddenAttr(_ r: NSRange) -> Bool {
    var found = false
    ts.enumerateAttribute(.mdHidden, in: r) { v, _, stop in if v != nil { found = true; stop.pointee = true } }
    return found
}
func anyHiddenSyntax(_ i: Int) -> Bool { i < ts.length && ts.attribute(.mdSyntax, at: i, effectiveRange: nil) != nil }
func kind(_ loc: Int) -> String { ts.attribute(.mdKind, at: loc, effectiveRange: nil) as? String ?? "?" }
func font(_ loc: Int) -> NSFont { ts.attribute(.font, at: loc, effectiveRange: nil) as! NSFont }
func select(_ r: NSRange) { tv.setSelectedRange(r) }
func caret() -> Int { tv.selectedRange().location }
func grouped(_ body: () -> Void) { undo.beginUndoGrouping(); body(); undo.endUndoGrouping() }
func key(_ chars: String, _ flags: NSEvent.ModifierFlags = [], keyCode: UInt16 = 0) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                     windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                     isARepeat: false, keyCode: keyCode)!
}

print("Mac: \(ProcessInfo.processInfo.hostName.isEmpty ? "" : "")\(Sysctl.model) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

// MARK: 0. Load

let sample = SampleDocument.make()
var t0 = now()
ed.load(sample)
let loadStyle = now() - t0
t0 = now(); display(); let firstDisplay = now() - t0
let loadDrain = drain()
settle()
record("Sample note", "\(sample.utf8.count / 1000) KB UTF-8, \(source.length) UTF-16 units, \(sample.components(separatedBy: "\n").count) lines", nil)
timing("Open note", String(format: "%.1f ms to first styled screen + %.1f ms first display; rest styled in %d background chunks over %.0f ms (largest chunk %.1f ms, %d paragraphs total)", loadStyle, firstDisplay, loadDrain.chunks, loadDrain.ms, loadDrain.maxChunk, ed.controller.styler.paragraphsStyled), loadStyle + firstDisplay < 100 && loadDrain.maxChunk < 16)
check("Storage holds the Markdown source unchanged", ts.string == sample)
do {
    // Right after opening (before any other restyle), fallback-font glyphs must render, not be .null.
    let probes = ["東京オフィス", "تمت", "🧭", "東京で会議", "🚢"]
    let ok = probes.allSatisfy { p in
        let g = lm.glyphIndexForCharacter(at: find(p))
        return lm.propertyForGlyph(at: g) != .null && lm.cgGlyph(at: g) != 0
    }
    check("CJK, Arabic and emoji render right after opening", ok, "attributes set in didProcessEditing need invalidateAttributes(in:) or font fallback is lost")
}
check("AppKit draws in the off-screen window", MarkdownTextView.drawCount > 0, "draw(_:) calls: \(MarkdownTextView.drawCount)")
check("Text view is TextKit 1", tv.layoutManager === lm && tv.textLayoutManager == nil)

// MARK: 1. Typing latency

var keyPath = "keyDown(with:) → interpretKeyEvents → insertText"
func typeKey(_ ch: String) {
    let before = source.length
    tv.keyDown(with: key(ch))
    if source.length == before {
        keyPath = "insertText(_:replacementRange:) (keyDown did not insert off screen)"
        tv.insertText(ch, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
}
var allTyping: [Double] = []
func typingScenario(_ name: String, at loc: Int, count: Int = 200) {
    select(NSRange(location: loc, length: 0))
    tv.scrollRangeToVisible(NSRange(location: loc, length: 0))
    display(); settle()
    var total: [Double] = [], restyle: [Double] = []
    var keyPart: [Double] = [], layoutPart: [Double] = [], dispPart: [Double] = [], layerPart: [Double] = []
    let startLen = source.length
    let draws0 = MarkdownTextView.drawCount
    MarkdownTextView.drawMS = 0
    grouped {
        for k in 0..<count {
            let ch = k % 8 == 7 ? " " : "a"
            let t = now()
            if debug { print("  key", k, NSStringFromRange(tv.selectedRange())) }
            typeKey(ch)
            let tKey = now()
            if debug { print("  typed", k) }
            lm.ensureLayout(forBoundingRect: tv.visibleRect, in: tc)
            let tLayout = now()
            window.displayIfNeeded()
            let tDisp = now()
            let d0 = MarkdownTextView.drawMS
            forceDraw()
            let drawPart = MarkdownTextView.drawMS - d0
            total.append(now() - t)
            keyPart.append(tKey - t); layoutPart.append(tLayout - tKey); dispPart.append(tDisp - tLayout); layerPart.append(drawPart)
            restyle.append(ed.controller.lastRestyleMS)
        }
    }
    allTyping += total
    record("  breakdown", String(format: "keyDown+restyle %.2f, layout %.2f, window display %.2f, draw(_:) %.2f ms (medians)", pct(keyPart, 0.5), pct(layoutPart, 0.5), pct(dispPart, 0.5), pct(layerPart, 0.5)), nil)
    let ok = source.length == startLen + count
    timing("Typing: \(name)", summary(total) + String(format: "; restyle share median %.3f ms; %d draws, mean draw(_:) %.2f ms, last dirty rect %@", pct(restyle, 0.5), MarkdownTextView.drawCount - draws0, MarkdownTextView.drawMS / Double(max(1, MarkdownTextView.drawCount - draws0)), NSStringFromRect(MarkdownTextView.lastDirty)), ok && pct(total, 0.95) < 16)
    undo.undo()  // put the document back
}
typingScenario("start of document", at: find("before expanding."))
let mid = source.length / 2
typingScenario("middle paragraph", at: find("\n\n", from: find("### Details", from: mid)) + 2 + 10)
typingScenario("end of document", at: source.length)
typingScenario("inside nested list item", at: find("Item two of section", from: mid) + 8)
typingScenario("inside code fence", at: find("func render()", from: mid) + 4)
let tableMid = find("| Row 200 |")
typingScenario("table row (re-measures columns)", at: tableMid + 6)
check("Typing undo restores source", ts.string == sample)
timing("Typing: all scenarios", summary(allTyping) + "; path: \(keyPath)", pct(allTyping, 0.95) < 16)

// Worst cases.
do {
    // A backtick fence typed above other fences re-pairs them and converges at the next closing fence.
    let at = find("\n\n", from: find("## Section 150:")) + 1
    select(NSRange(location: at, length: 0)); tv.scrollRangeToVisible(NSRange(location: at, length: 0)); display()
    var times: [Double] = []
    grouped {
        typeKey("\n")
        for _ in 0..<3 { let t = now(); typeKey("`"); display(); times.append(now() - t) }
    }
    timing("Fence edit: typing the third ` above existing fences", String(format: "%.1f ms keystroke, %d paragraphs restyled (stops where fence state re-converges)", times.last!, ed.controller.lastRestyleParagraphs), times.last! < 16)
    undo.undo(); display()
    // A ~~~ fence with no closer below turns the rest of the note into code: restyle to the end.
    let laterHeading = find("## Section", from: source.length * 9 / 10)
    times = []
    grouped {
        typeKey("\n")
        for _ in 0..<3 { let t = now(); typeKey("~"); display(); times.append(now() - t) }
    }
    let fenceDrain = drain()
    let laterAfterFence = find("## Section", from: source.length * 9 / 10)
    let flipped = kind(laterAfterFence) == "code"
    timing("Worst case: typing the third ~ of an unclosed fence", String(format: "%.1f ms keystroke (%d paragraphs now), rest of the note restyled in %d chunks over %.0f ms, largest chunk %.1f ms", times.last!, ed.controller.lastRestyleParagraphs, fenceDrain.chunks, fenceDrain.ms, fenceDrain.maxChunk), times.last! < 16 && fenceDrain.maxChunk < 16)
    check("Fence invalidation restyles every later paragraph as code", flipped, "a heading 90% down the note is now \(kind(laterAfterFence))")
    t0 = now(); undo.undo(); display()
    let undoMS = now() - t0
    _ = drain()
    check("Undo of fence restores later styling", kind(laterHeading) == "h2" && ts.string == sample, String(format: "heading kind %@, undo %.1f ms", kind(laterHeading), undoMS))
}
do {
    select(NSRange(location: 0, length: 0)); display()
    t0 = now(); tv.selectAll(nil); let revealAll = now() - t0
    t0 = now(); display(); let revealDisplay = now() - t0
    let d1 = drain()
    t0 = now(); select(NSRange(location: 10, length: 0)); let hideAll = now() - t0
    let d2 = drain()
    record("Worst case: Select All reveals every line", String(format: "%.1f ms on screen + %.1f ms display, rest in %d chunks (largest %.1f ms, %.0f ms total); collapsing back %.1f ms + %d chunks (largest %.1f ms)", revealAll, revealDisplay, d1.chunks, d1.maxChunk, d1.ms, hideAll, d2.chunks, d2.maxChunk), nil)
}

// MARK: 2. Scrolling

func scrollPass(step: CGFloat) -> [Double] {
    clip.scroll(to: .zero); ed.scrollView.reflectScrolledClipView(clip); display(); settle()
    var frames: [Double] = []
    var y: CGFloat = 0
    while y < tv.frame.height - clip.bounds.height, frames.count < 20000 {
        y += step
        let t = now()
        clip.scroll(to: NSPoint(x: 0, y: y))
        let t1 = now()
        ed.scrollView.reflectScrolledClipView(clip)
        let t2 = now()
        lm.ensureLayout(forBoundingRect: tv.visibleRect, in: tc)
        let t3 = now()
        window.displayIfNeeded()
        let t4 = now(), d0 = MarkdownTextView.drawMS
        forceDraw()
        frames.append(now() - t)
        if debug && frames.count % 50 == 0 { print(String(format: "  frame scroll %.2f reflect %.2f layout %.2f winDisplay %.2f draw %.2f forced(main) %.2f", t1 - t, t2 - t1, t3 - t2, t4 - t3, MarkdownTextView.drawMS - d0, now() - t4)) }
    }
    return frames
}
var drawMark = MarkdownTextView.drawCount
func framesSummary(_ f: [Double]) -> String {
    let over = f.filter { $0 > 16.67 }.count
    let draws = MarkdownTextView.drawCount - drawMark
    drawMark = MarkdownTextView.drawCount
    return summary(f) + String(format: "; %d of %d frames over 16.7 ms; %d draw(_:) calls", over, f.count, draws)
}
select(NSRange(location: 0, length: 0))
drawMark = MarkdownTextView.drawCount
let cold = scrollPass(step: 120)
timing("Scrolling, first pass (layout on demand), 120 pt steps", framesSummary(cold), pct(cold, 0.95) < 16.7)
let warm = scrollPass(step: 120)
timing("Scrolling, second pass, 120 pt steps", framesSummary(warm), pct(warm, 0.95) < 16.7)
let fast = scrollPass(step: 600)
timing("Scrolling, fast flick, 600 pt steps", framesSummary(fast), pct(fast, 0.95) < 16.7)
do {
    var jumps: [Double] = []
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<30 {
        let y = CGFloat.random(in: 0...(max(1, tv.frame.height - clip.bounds.height)), using: &rng)
        let t = now(); clip.scroll(to: NSPoint(x: 0, y: y)); ed.scrollView.reflectScrolledClipView(clip); display(); jumps.append(now() - t)
    }
    timing("Scroller drag: random jumps", framesSummary(jumps), pct(jumps, 0.95) < 16.7)
}
record("Render wait excluded so far", String(format: "%.0f ms of blocking in forced tile display (not main-thread work in a real display cycle)", renderWait), nil)
record("Document height after layout", String(format: "%.0f pt", tv.frame.height), nil)

// MARK: 3. Cursor, selection, copy

do {
    // Arrow right across a line with hidden syntax: one source character per press, and the caret
    // paragraph is always revealed, so it never sits among invisible glyphs.
    let start = find("The team agreed")
    let para = paragraph(at: start)
    select(NSRange(location: para.location, length: 0))
    var ok = true, hiddenOnCaretLine = false
    for _ in 0..<(para.length - 1) {
        let before = caret()
        tv.moveRight(nil)
        if caret() != before + 1 { ok = false }
        if anyHiddenAttr(paragraph(at: caret())) { hiddenOnCaretLine = true }
    }
    check("Right arrow steps one source character at a time over syntax", ok && !hiddenOnCaretLine)

    // Down arrow through the first 400 visual lines: monotonic, never lands on a hidden glyph.
    select(NSRange(location: 0, length: 0)); display()
    var mono = true, landedHidden = 0, steps = 0, sameParagraphSteps = 0
    var last = 0
    for _ in 0..<400 {
        tv.moveDown(nil); steps += 1
        let c = caret()
        if c < last { mono = false }
        if c < source.length, glyphHidden(c), anyHiddenAttr(paragraph(at: c)) { landedHidden += 1 }
        if paragraph(at: c).location == paragraph(at: last).location, c != last { sameParagraphSteps += 1 }
        last = c
    }
    check("Down arrow moves monotonically and never lands in hidden syntax", mono && landedHidden == 0,
          "\(steps) presses, \(sameParagraphSteps) moved within a wrapped paragraph, \(landedHidden) hidden landings")
    check("Down arrow walks visual (wrapped) lines inside one paragraph", sameParagraphSteps > 0)

    // End of line on an item followed by a nested item (whose hidden marker is attached to this line fragment).
    let clear = find("Clear ownership")
    select(NSRange(location: clear, length: 0)); display()
    tv.moveToEndOfLine(nil)
    let p = paragraph(at: clear)
    let endOK = caret() == NSMaxRange(p) - 1
    check("End of line stays on the source line before a hidden-marker line", endOK, "caret \(caret()) vs line end \(NSMaxRange(p) - 1) ('\(text(of: NSRange(location: caret(), length: 6)).replacingOccurrences(of: "\n", with: "⏎"))')")
    select(NSRange(location: find("Nested item with"), length: 0))
    tv.moveToBeginningOfLine(nil)
    check("Start of line lands on the source line start (marker revealed)", caret() == paragraph(at: find("Nested item with")).location, "caret \(caret()) vs \(paragraph(at: find("Nested item with")).location)")

    // Shift-select over hidden syntax then copy: Markdown source, exact.
    let a = find("# Product review notes"), b = find("| Ownership |")
    select(NSRange(location: a, length: b - a))
    let pb = NSPasteboard(name: NSPasteboard.Name("NoteFerrySpike3"))
    pb.clearContents()
    let types = tv.writablePasteboardTypes
    _ = tv.writeSelection(to: pb, types: types)
    let copied = pb.string(forType: .string) ?? ""
    check("Copy writes the Markdown source of the selection", copied == text(of: NSRange(location: a, length: b - a)),
          "pasteboard types offered: \(types.map(\.rawValue).joined(separator: ", "))")
    pb.releaseGlobally()
}

// MARK: 4. IME, undo/redo, keyboard commands

do {
    let target = find("Collect feedback.")
    let para0 = paragraph(at: target)
    let original = text(of: para0)
    select(NSRange(location: target + 8, length: 0))
    grouped {
        tv.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let marked1 = tv.hasMarkedText() && tv.markedRange().length == 2
        tv.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let mr = tv.markedRange()
        // Stock TextKit 1 draws the marked-text highlight at display time (not stored in the text storage),
        // so check the pixels: render the caret line and look for the yellow composition highlight.
        tv.scrollRangeToVisible(mr); display()
        let rect = tv.firstRect(forCharacterRange: mr, actualRange: nil)
        let local = tv.convert(window.convertFromScreen(rect), from: nil)
        let rep = tv.bitmapImageRepForCachingDisplay(in: local.insetBy(dx: 1, dy: 1))!
        tv.cacheDisplay(in: local.insetBy(dx: 1, dy: 1), to: rep)
        var underline = false
        for x in stride(from: 0, to: rep.pixelsWide, by: 2) { for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.redComponent > 0.9, c.greenComponent > 0.85, c.blueComponent < 0.8 { underline = true }
        } }
        let revealedWhileComposing = !anyHiddenAttr(paragraph(at: mr.location))
        tv.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        check("IME marked text composes and commits", marked1 && !tv.hasMarkedText() && text(of: paragraph(at: target)).contains("Collect 日本feedback."),
              "marked range \(NSStringFromRange(mr)), composition highlight drawn \(underline), caret line revealed while composing \(revealedWhileComposing)")
        check("IME composition highlight survives restyling", underline && revealedWhileComposing)
    }
    check("Caret after IME commit", caret() == target + 10 && kind(target) == "ol")
    select(NSRange(location: 0, length: 0))
    check("Composed line hides its syntax again after the caret leaves", glyphHidden(paragraph(at: target).location + 0) == false && kind(target) == "ol",
          "ordered list numbers stay visible by design; leading spaces would hide")
    undo.undo()
    check("Undo removes the committed IME text", text(of: paragraph(at: target)) == original)
    undo.redo()
    check("Redo restores it", text(of: paragraph(at: target)).contains("日本"))
    undo.undo()
}

do {
    let before = ts.string
    // Return continues a bullet list; Return on the empty item ends the list.
    let useful = find("provided feedback; no measured improvement was claimed.")
    let usefulEnd = NSMaxRange(paragraph(at: useful)) - 1
    select(NSRange(location: usefulEnd, length: 0))
    grouped { tv.insertNewline(nil) }
    let newItem = text(of: paragraph(at: caret()))
    check("Return continues a bullet list", newItem == "- \n", "new line: \(newItem.debugDescription)")
    grouped { tv.insertNewline(nil) }
    check("Return on an empty item ends the list", text(of: paragraph(at: caret())) == "\n")

    let publish = find("Publish when the team is ready.")
    select(NSRange(location: NSMaxRange(paragraph(at: publish)) - 1, length: 0))
    grouped { tv.insertNewline(nil) }
    check("Return continues a numbered list", text(of: paragraph(at: caret())) == "3. \n", text(of: paragraph(at: caret())).debugDescription)

    let draft = find("Draft the follow-up email")
    select(NSRange(location: NSMaxRange(paragraph(at: draft)) - 1, length: 0))
    grouped { tv.insertNewline(nil) }
    check("Return continues a task list with an empty box", text(of: paragraph(at: caret())) == "- [ ] \n", text(of: paragraph(at: caret())).debugDescription)

    let q = find("Second line of the quote.")
    select(NSRange(location: NSMaxRange(paragraph(at: q)) - 1, length: 0))
    grouped { tv.insertNewline(nil) }
    check("Return continues a block quote", text(of: paragraph(at: caret())) == "> \n")

    // Tab / Shift-Tab on a list item.
    let item = find("Item two of section 1")
    let itemPara = paragraph(at: item)
    select(NSRange(location: item + 5, length: 0))
    grouped { tv.insertTab(nil) }
    let indented = text(of: paragraph(at: caret()))
    let indentHead = (ts.attribute(.paragraphStyle, at: paragraph(at: caret()).location, effectiveRange: nil) as! NSParagraphStyle).headIndent
    check("Tab indents a list item", indented.hasPrefix("  - Item two") && caret() == item + 7, indented.debugDescription + " headIndent \(indentHead)")
    grouped { tv.insertBacktab(nil) }
    check("Shift-Tab outdents it", text(of: paragraph(at: caret())) == text(of: itemPara) || text(of: paragraph(at: caret())).hasPrefix("- Item two"))
    // Multi-line Tab.
    let firstItem = find("The quarterly review covered", from: find("## Section 1:"))
    select(NSRange(location: firstItem, length: find("Item two of section 1") - firstItem))
    grouped { tv.insertTab(nil) }
    check("Tab indents every selected list item", text(of: paragraph(at: firstItem + 2)).hasPrefix("  - The quarterly") && text(of: paragraph(at: find("Item two of section 1"))).hasPrefix("  - Item two"))

    // ⌘B ⌘I ⌘K through performKeyEquivalent.
    let maya = find("Maya will review")
    select(NSRange(location: maya, length: 4))
    grouped { _ = tv.performKeyEquivalent(with: key("b", .command, keyCode: 11)) }
    check("⌘B wraps the selection in **", text(of: NSRange(location: maya, length: 8)) == "**Maya**" && tv.selectedRange() == NSRange(location: maya + 2, length: 4))
    grouped { _ = tv.performKeyEquivalent(with: key("b", .command, keyCode: 11)) }
    check("⌘B again unwraps it", text(of: NSRange(location: maya, length: 4)) == "Maya")
    select(NSRange(location: maya, length: 4))
    grouped { _ = tv.performKeyEquivalent(with: key("i", .command, keyCode: 34)) }
    check("⌘I wraps the selection in *", text(of: NSRange(location: maya, length: 6)) == "*Maya*")
    let review = find("review the final copy")
    select(NSRange(location: review, length: 6))
    grouped { _ = tv.performKeyEquivalent(with: key("k", .command, keyCode: 40)) }
    check("⌘K makes a link and selects the URL placeholder", text(of: NSRange(location: review, length: 18)) == "[review](https://)" && text(of: tv.selectedRange()) == "https://")
    // Undo everything, then redo everything.
    let after = ts.string
    var undos = 0
    while undo.canUndo, ts.string != before, undos < 50 { undo.undo(); undos += 1 }
    check("Undo walks back every command to the original source", ts.string == before, "\(undos) undo steps")
    var redos = 0
    while undo.canRedo, redos < 50 { undo.redo(); redos += 1 }
    check("Redo replays them all", ts.string == after, "\(redos) redo steps")
    while undo.canUndo, ts.string != before { undo.undo() }
    undo.removeAllActions()
    check("Source back to the sample after behaviour tests", ts.string == sample)
}

// MARK: 5. Multiline selection, links, nesting, escaping, tables, multilingual

do {
    let a = find("Maya will review"), b = find("Collect feedback.")
    select(NSRange(location: a, length: b - a + 3))
    var hiddenInside = false
    var loc = paragraph(at: a).location
    while loc < NSMaxRange(paragraph(at: b)) { let p = paragraph(at: loc); if anyHiddenAttr(p) { hiddenInside = true }; loc = NSMaxRange(p) }
    let outside = find("## What worked")
    check("Multiline selection reveals syntax on every touched line", !hiddenInside && glyphHidden(outside), "heading outside the selection still hides '##': \(glyphHidden(outside))")

    select(NSRange(location: 0, length: 0)); display()
    let link = find("[launch checklist]")
    let linkColor = ts.attribute(.foregroundColor, at: link + 1, effectiveRange: nil) as? NSColor
    let urlStart = find("](https://example.com/checklist)")
    check("Link text styled, brackets and URL hidden", linkColor == NSColor.linkColor && glyphHidden(link) && glyphHidden(urlStart) && glyphHidden(urlStart + 10) && !glyphHidden(link + 1))

    let l0 = find("Clear ownership"), l1 = find("Nested item with"), l2 = find("Third level: ")
    let heads = [l0, l1, l2].map { (ts.attribute(.paragraphStyle, at: $0, effectiveRange: nil) as! NSParagraphStyle).headIndent }
    check("Nested lists indent per level", heads[0] < heads[1] && heads[1] < heads[2], heads.map { String(format: "%.0f", $0) }.joined(separator: " < "))

    let esc = find("\\*this is not italic\\*")
    let italic = NSFontManager.shared.traits(of: font(esc + 3)).contains(.italicFontMask)
    check("Escaped asterisks are literal, backslashes hidden", !italic && glyphHidden(esc) && !glyphHidden(esc + 1))

    let underscored = find("underscored emphasis")
    check("_underscore_ italics", NSFontManager.shared.traits(of: font(underscored + 2)).contains(.italicFontMask))

    // Arabic and CJK with bold.
    let ar = find("**الخطة**")
    check("Arabic bold: markers hidden, bold font", glyphHidden(ar) && NSFontManager.shared.traits(of: font(ar + 3)).contains(.boldFontMask))
    let jp = find("**重要**")
    check("CJK bold: markers hidden, bold font", glyphHidden(jp) && NSFontManager.shared.traits(of: font(jp + 2)).contains(.boldFontMask))
    func rendered(_ s: String, from: Int = 0) -> Bool {
        let i = find(s, from: from); let g = lm.glyphIndexForCharacter(at: i)
        return lm.propertyForGlyph(at: g) != .null && lm.cgGlyph(at: g) != 0
    }
    check("CJK, Arabic and emoji glyphs render (font fallback survives restyling)",
          rendered("東京オフィス") && rendered("تمت") && rendered("🧭") && rendered("東京で会議"),
          "fonts: " + ["東京オフィス", "تمت", "🧭"].map { font(find($0)).fontName }.joined(separator: ", "))
    let cjkPara = find("東京で会議")
    select(NSRange(location: cjkPara + 3, length: 0))
    grouped { typeKey("a"); tv.insertText("ü日本🚢", replacementRange: NSRange(location: NSNotFound, length: 0)) }
    select(NSRange(location: 0, length: 0)); display()
    check("Typing into a CJK line keeps fallback glyphs", rendered("東京でa") && rendered("ü日本🚢") && rendered("日本🚢") && rendered("🚢", from: cjkPara))
    undo.undo()

    // Table: hidden pipes become tabs; columns align across rows; typing widens the column for every row.
    let h = find("| Criterion |"), r2 = find("| Ownership |")
    func cellX(_ s: String, from: Int) -> CGFloat {
        let ci = find(s, from: from); let g = lm.glyphIndexForCharacter(at: ci)
        return lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil).minX + lm.location(forGlyphAt: g).x
    }
    display()
    let xHead = cellX("Weight", from: h), xRow = cellX("30%", from: r2)
    check("Table columns align across rows (pipes laid out as tabs)", abs(xHead - xRow) < 0.5, String(format: "Weight x=%.1f, 30%% x=%.1f", xHead, xRow))
    let stopBefore = (ts.attribute(.paragraphStyle, at: h, effectiveRange: nil) as! NSParagraphStyle).tabStops.first?.location ?? 0
    select(NSRange(location: r2 + 11, length: 0))
    grouped { for _ in 0..<20 { typeKey("x") } }
    let stopAfter = (ts.attribute(.paragraphStyle, at: h, effectiveRange: nil) as! NSParagraphStyle).tabStops.first?.location ?? 0
    check("Typing in a cell re-measures the whole table", stopAfter > stopBefore, String(format: "first tab stop %.0f → %.0f pt", stopBefore, stopAfter))
    let rowShown = !glyphHidden(r2)
    select(NSRange(location: 0, length: 0))
    check("Caret row shows raw pipes; other rows hide them", rowShown && glyphHidden(r2))
    undo.undo()

    // Emoji with surrogate pairs and ZWJ sequences typed into a styled line.
    let emojiAt = find("before expanding.")
    select(NSRange(location: emojiAt, length: 0))
    grouped { tv.insertText("👩🏽‍💻 ", replacementRange: NSRange(location: NSNotFound, length: 0)) }
    check("Emoji insert keeps the source consistent", text(of: paragraph(at: emojiAt)).contains("👩🏽‍💻 before"))
    undo.undo()
    check("Source back to the sample", ts.string == sample)
}

// MARK: 6. Accessibility

do {
    select(NSRange(location: 0, length: 0)); display()
    let value = tv.accessibilityValue() ?? ""
    let renderedLen = (value as NSString).length
    check("AX value is the note as read, not its Markdown",
          !value.contains("## What worked") && value.contains("\nWhat worked\n") && !value.contains("**keep") && value.contains("keep the launch small and review") && renderedLen == tv.accessibilityNumberOfCharacters(),
          "AXValue \(renderedLen) characters vs \(source.length) of Markdown")
    check("Source is untouched by the AX view", ts.string == sample)

    // Every source index maps to a rendered index and back without drifting.
    var drift = 0
    for i in stride(from: 0, to: source.length, by: 997) where !anyHiddenSyntax(i) && source.character(at: i) != 124 {
        if tv.axSource(tv.axRendered(i)) != i { drift += 1 }
    }
    check("Source ↔ AX index mapping round-trips", drift == 0, "\(drift) mismatches over \(source.length / 997) samples")

    func axLine(containing srcIndex: Int) -> String {
        let line = tv.accessibilityLine(for: tv.axRendered(srcIndex))
        return tv.accessibilityString(for: tv.accessibilityRange(forLine: line)) ?? ""
    }
    let heading = find("## What worked")
    let hLine = axLine(containing: heading + 3)
    check("VoiceOver line for a heading reads its text", hLine.trimmingCharacters(in: .whitespacesAndNewlines) == "What worked", hLine.debugDescription)
    let hLineFromMarker = axLine(containing: heading)
    check("Line for the heading's hidden ## is the heading line", hLineFromMarker == hLine, hLineFromMarker.debugDescription)
    let bulletLine = axLine(containing: find("Clear ownership") + 3)
    check("VoiceOver line for a bullet has no - or **", bulletLine.hasPrefix("Clear ownership. Maya"), bulletLine.debugDescription)

    // Revealing the heading (caret on it) must not change what VoiceOver reads.
    select(NSRange(location: heading + 5, length: 0)); display()
    let hRevealed = axLine(containing: heading + 3)
    check("Revealed heading still reads without ##", hRevealed == hLine && !glyphHidden(heading), hRevealed.debugDescription)
    select(NSRange(location: 0, length: 0)); display()

    let bold = find("**keep the launch small**")
    let boldAX = tv.axRendered(NSRange(location: bold, length: 26))
    let spoken = tv.accessibilityString(for: boldAX) ?? ""
    check("Bold phrase reads without **", spoken == "keep the launch small ", spoken.debugDescription)
    let link = find("[launch checklist](https://example.com/checklist)")
    let linkSpoken = tv.accessibilityString(for: tv.axRendered(NSRange(location: link, length: 49))) ?? ""
    check("Link reads its text, not brackets or URL", linkSpoken == "launch checklist", linkSpoken.debugDescription)
    let escaped = find("\\*this is not italic\\*")
    let escSpoken = tv.accessibilityString(for: tv.axRendered(NSRange(location: escaped, length: 22))) ?? ""
    check("Escaped asterisks read as asterisks", escSpoken == "*this is not italic*", escSpoken.debugDescription)
    let codeLit = find("let literal = \"**not bold**\"")
    let codeSpoken = tv.accessibilityString(for: tv.axRendered(NSRange(location: codeLit, length: 28))) ?? ""
    check("Fenced code reads literally", codeSpoken == "let literal = \"**not bold**\"", codeSpoken.debugDescription)
    let row = find("| Ownership | 30% |")
    let rowSpoken = axLine(containing: row + 3)
    check("Table row reads cells separated by tabs, no pipes", !rowSpoken.contains("|") && rowSpoken.contains("Ownership") && rowSpoken.contains("\t"), rowSpoken.debugDescription)

    // VoiceOver moves the caret by setting the AX selection; it must land on the same source text.
    let word = tv.axRendered(NSRange(location: bold + 2, length: 4))   // "keep"
    tv.setAccessibilitySelectedTextRange(word)
    check("Setting the AX selection selects the same source text", text(of: tv.selectedRange()) == "keep" && tv.accessibilitySelectedText() == "keep", text(of: tv.selectedRange()).debugDescription)
    select(NSRange(location: 0, length: 0))

    // Requests arrive through the parameterized-attribute path; make sure it reaches the overrides.
    let viaLegacy = tv.accessibilityAttributeValue(NSAccessibility.ParameterizedAttribute.stringForRange, forParameter: NSValue(range: boldAX)) as? String
    check("AX requests from VoiceOver reach the overrides", viaLegacy == spoken, (viaLegacy ?? "nil").debugDescription)
    let lineViaLegacy = tv.accessibilityAttributeValue(NSAccessibility.ParameterizedAttribute.lineForIndex, forParameter: NSNumber(value: tv.axRendered(heading + 3))) as? Int
    check("Line requests reach the overrides too", lineViaLegacy == tv.accessibilityLine(for: tv.axRendered(heading + 3)), "\(lineViaLegacy.map(String.init) ?? "nil")")

    let attr = tv.accessibilityAttributedString(for: tv.accessibilityRange(forLine: tv.accessibilityLine(for: tv.axRendered(heading + 3))))
    let custom = attr.flatMap { $0.length > 0 ? $0.attribute(.accessibilityCustomText, at: 0, effectiveRange: nil) as? [String] : nil }
    check("Heading line is marked as a heading for VoiceOver", custom == ["heading level 2"], "\(custom ?? [])")
    let rotor = tv.accessibilityCustomRotors().first
    let params = NSAccessibilityCustomRotor.SearchParameters(); params.searchDirection = .next
    let first = rotor?.itemSearchDelegate?.rotor(rotor!, resultFor: params)
    check("Headings rotor lists headings", rotor?.type == .heading && first?.customLabel == "Product review notes", (first?.customLabel ?? "nil").debugDescription)
    let lineFrame = tv.accessibilityFrame(for: tv.accessibilityRange(forLine: tv.accessibilityLine(for: tv.axRendered(heading + 3))))
    check("Heading line frame is one line tall", lineFrame.height > 10 && lineFrame.height < 60, String(format: "%.0f pt", lineFrame.height))

    // Line ranges tile the visible text with no gaps, overlaps or stray newlines.
    var gaps = 0, strays = 0, lines = 0
    let firstLine = tv.accessibilityLine(for: 0)
    var prevEnd = tv.accessibilityRange(forLine: firstLine).location
    for l in firstLine..<(firstLine + 120) {
        let r = tv.accessibilityRange(forLine: l)
        if r.location != prevEnd { gaps += 1 }
        prevEnd = NSMaxRange(r); lines += 1
        let str = tv.accessibilityString(for: r) ?? ""
        if str.dropLast().contains("\n") { strays += 1 }
    }
    check("AX lines tile the text", gaps == 0 && strays == 0, "\(lines) lines, \(gaps) gaps, \(strays) with a newline inside")

    // Cost: building the AX view of the whole note after an edit.
    grouped { tv.insertText("x", replacementRange: NSRange(location: 0, length: 0)) }
    var t = now(); _ = tv.accessibilityNumberOfCharacters(); let mapMS = now() - t
    t = now(); _ = tv.accessibilityValue(); let valueMS = now() - t
    t = now(); _ = tv.accessibilityRange(forLine: tv.accessibilityLine(for: tv.axRendered(heading + 3))); let lineMS = now() - t
    undo.undo()
    timing("AX cost after an edit", String(format: "index map %.1f ms, full value %.1f ms, one line %.2f ms", mapMS, valueMS, lineMS), mapMS < 50)
    check("Source back after AX checks", ts.string == sample)
}

// An empty editor: deleting every character, then editing and asking VoiceOver about it, must not throw
// (PR 47 review: Select All, Delete crashed with NSRangeException, and so did an empty AX range lookup).
do {
    window.makeFirstResponder(tv)
    grouped { tv.selectAll(nil); tv.deleteBackward(nil) }
    display()
    check("Select All, Delete empties the editor", ts.length == 0 && tv.string.isEmpty)
    _ = tv.accessibilityValue(); _ = tv.accessibilityNumberOfCharacters(); _ = tv.accessibilitySelectedText()
    _ = tv.accessibilitySelectedTextRange(); _ = tv.accessibilityVisibleCharacterRange(); _ = tv.accessibilityInsertionPointLineNumber()
    _ = tv.accessibilityLine(for: 0); _ = tv.accessibilityRange(forLine: 0); _ = tv.accessibilityString(for: NSRange(location: 0, length: 0))
    let emptyRange = tv.accessibilityRange(for: 0)
    _ = tv.accessibilityStyleRange(for: 0); _ = tv.accessibilityRange(for: NSPoint(x: 10, y: 10))
    _ = tv.accessibilityFrame(for: NSRange(location: 0, length: 0)); _ = tv.accessibilityAttributedString(for: NSRange(location: 0, length: 0))
    _ = tv.accessibilityAttributeValue(.value); _ = tv.accessibilityAttributeValue(.stringForRange, forParameter: NSValue(range: NSRange(location: 0, length: 0)))
    _ = tv.accessibilityAttributeValue(.lineForIndex, forParameter: NSNumber(value: 0)); _ = tv.accessibilityAttributeValue(.rangeForIndex, forParameter: NSNumber(value: 0))
    tv.setAccessibilitySelectedTextRange(NSRange(location: 0, length: 0))
    check("VoiceOver can read an empty editor", tv.accessibilityValue() == "" && emptyRange == NSRange(location: 0, length: 0) && tv.headingRanges().isEmpty)
    grouped { tv.insertNewline(nil) }
    grouped { tv.insertTab(nil) }
    grouped { tv.insertBacktab(nil) }
    grouped { tv.selectAll(nil); tv.toggleBold(nil) }
    grouped { tv.selectAll(nil); tv.insertLink(nil) }
    grouped { tv.selectAll(nil); tv.deleteBackward(nil) }
    grouped { tv.insertText("- ", replacementRange: tv.selectedRange()) }
    grouped { tv.insertNewline(nil) }
    display()
    check("Return, Tab and the Markdown commands work in an emptied editor", ts.length == 0 || ts.string == "\n" || ts.string == "", ts.string.debugDescription)
    grouped { tv.selectAll(nil); tv.deleteBackward(nil) }
    grouped { tv.insertText("# Back", replacementRange: tv.selectedRange()) }
    display()
    check("Typing into an emptied editor styles again", kind(0) == "h1" && tv.accessibilityValue() == "Back", (tv.accessibilityValue() ?? "nil").debugDescription)
    ed.load(sample)
    display()
    check("Source back after the empty-editor checks", ts.string == sample)
}

// Screenshot with the caret in the first paragraph (its syntax revealed).
do {
    clip.scroll(to: .zero); ed.scrollView.reflectScrolledClipView(clip)
    select(NSRange(location: find("The team agreed") + 20, length: 0))
    display()
    let v = ed.scrollView
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = v.bounds.size
    v.cacheDisplay(in: v.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent("screenshot.png"))
    record("Screenshot", "screenshot.png (2x, caret in first paragraph)", nil)
} catch { record("Screenshot", "failed: \(error)", false) }


// MARK: results

print("\n| Check | Result | Pass |\n| --- | --- | --- |")
for r in rows { print("| \(r.name) | \(r.result) | \(r.pass == nil ? "info" : (r.pass! ? "yes" : "NO")) |") }
print("\n\(failures.isEmpty ? "All assertions passed." : "Failures: " + failures.joined(separator: "; "))")
window.orderOut(nil)
window.close()
exit(failures.isEmpty ? 0 : 1)

enum Sysctl {
    static var model: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }
}
