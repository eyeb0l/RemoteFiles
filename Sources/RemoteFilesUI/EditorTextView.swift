#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

/// How a file's text is typed: prose gets the keyboard's help with spelling and capitals, and everything
/// else is taken exactly as typed, since a corrected word in a configuration file is a broken one.
enum EditorTextKind {
    case prose, code
    private static let proseExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "txt", "text"]
    init(filename: String) {
        let name = filename.lowercased()
        let suffix = name.contains(".") ? (name as NSString).pathExtension : ""
        self = Self.proseExtensions.contains(suffix) ? .prose : .code
    }
}

/// One file being edited. The text itself lives in the text view and nowhere else while it is typed:
/// SwiftUI is told only when the answer to "are there unsaved changes?" changes, so a keystroke costs
/// what the text view charges for it and nothing more.
@MainActor @Observable final class DocumentEditorSession {
    struct Cursor: Equatable {
        var line = 1, column = 1
        func subtitle(format: TextFileFormat) -> String {
            var text = "Line \(line) : Col \(column)"
            if format.usesCarriageReturns { text += " · CRLF" }
            if format.hasByteOrderMark { text += " · BOM" }
            return text
        }
    }
    var cursor = Cursor()
    let filename: String
    let kind: EditorTextKind
    /// The text as last saved, or as opened.
    @ObservationIgnored private(set) var saved: NSString
    @ObservationIgnored private(set) var initialText: String
    @ObservationIgnored var discarded = false
    var needsDraft: Bool { isDirty && !discarded }
    /// SwiftUI can dismantle the weakly held text view before the editor disappears.
    func detach(_ view: EditorTextView) {
        guard self.view === view else { return }
        if !discarded { initialText = view.textStorage.string }
        self.view = nil
    }
    private(set) var isDirty = false
    /// Counts edits, so work started for one text can tell that it has been overtaken.
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored weak var view: EditorTextView?
    /// Asked for by ⌘S on a hardware keyboard.
    @ObservationIgnored var save: (() -> Void)?
    /// Called after each edit, at most once a run-loop turn, for work that follows typing.
    @ObservationIgnored var edited: (() -> Void)?
    /// Where the text view starts, when the reader was somewhere other than the top.
    @ObservationIgnored var opening: EditorOpeningPosition?
    /// How much of the text, from its start and from its end, no edit has touched since it was last the
    /// saved text. Only what lies between can differ from it, so that is all that is ever compared: a
    /// keystroke costs the same in two megabytes as in two lines.
    @ObservationIgnored private var untouchedStart: Int
    @ObservationIgnored private var untouchedEnd: Int
    /// The same, counted from when the text was last read to be saved. When that save lands, only what
    /// was typed after it was read can differ from what the server then holds.
    @ObservationIgnored private var unsentStart = 0
    @ObservationIgnored private var unsentEnd = 0
    @ObservationIgnored private var sendings = 0
    /// How many characters of the text have been read to compare it with the saved one, which tests hold
    /// to what the edits call for: it counts the work, so it doesn't depend on how busy the device is.
    @ObservationIgnored private(set) var charactersCompared = 0

    /// The text as it was read for one save.
    struct Sent {
        let text: String
        fileprivate let kept: NSString
        fileprivate let sending: Int
    }

    /// `saved` is what the server holds; `text` differs from it when unsaved changes were recovered.
    init(filename: String, text: String, saved: String? = nil) {
        self.filename = filename
        kind = EditorTextKind(filename: filename)
        initialText = text
        // A string of Foundation's own, which answers its length and compares without bridging a Swift one.
        let kept = NSString(string: saved ?? text)
        self.saved = kept
        let differs = saved.map { !sameBytes($0, text) } ?? false
        (untouchedStart, untouchedEnd) = differs ? Self.agreement(of: kept, with: NSString(string: text)) : (kept.length, kept.length)
        isDirty = differs
    }

    /// How many UTF-16 units two texts share at their start, and then at their end.
    static func agreement(of first: NSString, with second: NSString) -> (start: Int, end: Int) {
        let shorter = min(first.length, second.length)
        var start = 0
        while start < shorter, first.character(at: start) == second.character(at: start) { start += 1 }
        var end = 0
        while end < shorter - start, first.character(at: first.length - end - 1) == second.character(at: second.length - end - 1) { end += 1 }
        return (start, end)
    }

    /// The text storage's own word on each change to its characters, however it was made: typing, undo,
    /// a correction, Replace All. `range` is where the new text is, in a text now `length` long.
    func charactersChanged(in range: NSRange, length: Int) {
        let after = max(0, length - NSMaxRange(range))
        untouchedStart = min(untouchedStart, range.location); untouchedEnd = min(untouchedEnd, after)
        unsentStart = min(unsentStart, range.location); unsentEnd = min(unsentEnd, after)
    }

    /// Reads the text to send it, and from here on notes what is typed while it is on its way.
    func textForSaving() -> Sent {
        sendings &+= 1
        let kept = view.map { NSString(string: $0.textStorage.string) } ?? NSString(string: initialText)
        unsentStart = kept.length; unsentEnd = kept.length
        return Sent(text: kept as String, kept: kept, sending: sendings)
    }

    /// Where in `range` the text first differs from the saved one. Read a piece at a time into a buffer
    /// on the stack: neither text is copied whole, and the reading stops at the first difference.
    private static func firstDifference(between text: NSString, and saved: NSString, in range: NSRange, read: inout Int) -> Int? {
        let piece = 4_096
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: piece * 2) { buffer -> Int? in
            guard let ours = buffer.baseAddress else { return nil }
            let theirs = ours + piece, end = NSMaxRange(range)
            var location = range.location
            while location < end {
                let count = min(piece, end - location), part = NSRange(location: location, length: count)
                text.getCharacters(ours, range: part); saved.getCharacters(theirs, range: part)
                read += count
                if memcmp(ours, theirs, count * MemoryLayout<unichar>.size) != 0 {
                    var index = 0
                    while ours[index] == theirs[index] { index += 1 }
                    return location + index
                }
                location += count
            }
            return nil
        }
    }

    /// The text as it stands. Bridges the whole document, so it is asked for when saving, not while typing.
    var text: String { view.map { $0.textStorage.string } ?? initialText }
    var length: Int { view?.textStorage.length ?? (initialText as NSString).length }

    func textChanged() {
        generation &+= 1
        updateDirty()
        edited?()
    }
    /// Lengths differ after nearly every edit, which answers without reading the text. At the same
    /// length only the stretch that edits have touched is compared with the saved text's.
    private func updateDirty() {
        guard let view else { return }
        let storage = view.textStorage, length = storage.length
        var dirty = length != saved.length
        if !dirty {
            let touched = NSRange(location: untouchedStart, length: max(0, length - untouchedStart - untouchedEnd))
            if touched.length == 0 {
                // Nothing lies between what was never touched, so the text is the saved one again.
                untouchedStart = length; untouchedEnd = length
            } else if let first = Self.firstDifference(between: storage.mutableString, and: saved, in: touched, read: &charactersCompared) {
                // Nothing before it differs, so nothing before it is read again: with edits at both ends
                // of a long file, the next keystroke starts at the difference and stops there.
                dirty = true
                untouchedStart = first
            } else {
                untouchedStart = length; untouchedEnd = length
            }
        }
        if dirty != isDirty { isDirty = dirty }
    }
    /// What was read for this save is on the server now. What has been typed since still counts as
    /// unsaved, and only that is looked at: nothing of the rest is read again, however long the file.
    func markSaved(_ sent: Sent) {
        guard sent.sending == sendings, view != nil else { return markSaved(sent.text) }
        saved = sent.kept
        untouchedStart = unsentStart; untouchedEnd = unsentEnd
        updateDirty()
    }
    /// `text` is on the server now. What has been typed since still counts as unsaved.
    func markSaved(_ text: String) {
        saved = NSString(string: text)
        // Read once, where the two part company: typing may have gone on while the save was sent.
        if let view {
            (untouchedStart, untouchedEnd) = Self.agreement(of: saved, with: view.textStorage.mutableString)
            charactersCompared += untouchedStart + untouchedEnd
        } else {
            untouchedStart = saved.length; untouchedEnd = saved.length
            isDirty = !sameBytes(initialText, text)
        }
        updateDirty()
    }
}

/// TextKit 2's `UITextView` overwrites `textContainer.size.width` to the viewport width during
/// layout even when `widthTracksTextView` is false; keep unwrapped text on an unbounded width.
private final class EditorTextContainer: NSTextContainer {
    var wrapsLines = true
    override var size: CGSize {
        get { super.size }
        set {
            let width = wrapsLines ? newValue.width : 1_000_000
            super.size = CGSize(width: width, height: newValue.height)
        }
    }
}

/// The text view an editor types into: TextKit 2, so only the lines on screen are laid out however long
/// the file is, with the reader's source font and margins so that Edit doesn't move the text.
final class EditorTextView: UITextView {
    static let readableWidth: CGFloat = 860
    weak var session: DocumentEditorSession?
    private let edits = EditObserver()
    private var lastWidth: CGFloat = -1
    private var showLines = false
    private var wraps = true
    private(set) var starts = [Int]()
    private var indexedLength = 0
    private var hasStorageEdits = false
    private var unchangedPrefix = 0, unchangedSuffix = 0
    private(set) var indexedCharacters = 0
    private var indexTask: Task<Void, Never>?
    private var labels = [UILabel]()
    let gutter = UIView()
    private let separator = UIView()
    private var cachedNumberFont: UIFont = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private var cachedDigitWidth: CGFloat = 8
    private var gutterWidth: CGFloat = 0
    private func refreshNumberFont() {
        cachedNumberFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            maximumPointSize: 22, compatibleWith: traitCollection)
        cachedDigitWidth = ("0" as NSString).size(withAttributes: [.font: cachedNumberFont]).width
        for label in labels { label.font = cachedNumberFont }
    }
    private var numberGutterWidth: CGFloat {
        let digits = max(4, String(starts.count).count)
        return ceil(cachedDigitWidth * CGFloat(digits)) + 18
    }

    func configure(numbers: Bool, wrap: Bool) {
        guard numbers != showLines || wrap != wraps else { return }
        showLines = numbers; wraps = wrap; lastWidth = -1
        gutter.isHidden = !numbers
        (textContainer as? EditorTextContainer)?.wrapsLines = wrap
        textContainer.widthTracksTextView = wrap
        textContainer.size = CGSize(width: wrap ? max(1, bounds.width) : 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        alwaysBounceHorizontal = !wrap
        if wrap { contentOffset.x = -adjustedContentInset.left }
        indexLines()
        setNeedsLayout()
    }
    // Keep the last complete gutter while typing. Only read the span touched since that
    // index, plus the neighbouring UTF-16 units where CR/LF can join or split.
    fileprivate func linesChanged(in range: NSRange, length: Int) {
        hasStorageEdits = true
        unchangedPrefix = min(unchangedPrefix, range.location)
        unchangedSuffix = min(unchangedSuffix, length - NSMaxRange(range))
        indexTask?.cancel(); indexTask = nil
        if showLines || session?.isDirty == false { indexLines() }
    }
    private func indexLines() {
        indexTask?.cancel(); indexTask = nil
        if !showLines { labels.forEach { $0.removeFromSuperview() }; labels = [] }
        indexTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            await self?.updateLines()
        }
    }
    private var indexIsCurrent: Bool { !starts.isEmpty && unchangedPrefix == textStorage.length && indexedLength == textStorage.length }

    private func updateLines() async {
        guard !indexIsCurrent else { return }
        let length = textStorage.length
        let lower = max(0, unchangedPrefix - 1)
        let end = length - unchangedSuffix, previousEnd = indexedLength - unchangedSuffix
        let storage = textStorage.mutableString
        let followedByLF = end < length && storage.character(at: end) == 10
        let piece: String
        if !hasStorageEdits, let session, session.initialText.utf16.count == length {
            piece = session.initialText
        } else {
            piece = storage.substring(with: NSRange(location: lower, length: end - lower))
        }
        indexedCharacters += end - lower
        let previous = starts
        let worker = Task.detached(priority: .userInitiated) {
            var result = previous.isEmpty ? [0] : Array(previous.prefix { $0 <= lower })
            var changed = EditorLines.starts(in: piece)
            if followedByLF && piece.utf16.last == 13 { changed.removeLast() }
            result.append(contentsOf: changed.dropFirst().map { lower + $0 })
            guard !Task.isCancelled else { return result }
            for offset in previous where offset > previousEnd { result.append(offset + end - previousEnd) }
            return result
        }
        let offsets = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        installLines(offsets, length: length)
    }
    private func installLines(_ offsets: [Int], length: Int) {
        starts = offsets; indexedLength = length
        unchangedPrefix = length; unchangedSuffix = length
        lastWidth = -1
        updateCursor()
        setNeedsLayout()
    }
    func go(to line: Int) {
        indexTask?.cancel(); indexTask = nil
        opening = nil
        if !indexIsCurrent, textStorage.length <= 4096 {
            installLines(EditorLines.starts(in: textStorage.string), length: textStorage.length)
        }
        if indexIsCurrent { selectLine(line); return }
        indexTask = Task { [weak self] in
            await self?.updateLines()
            guard !Task.isCancelled else { return }
            self?.selectLine(line)
        }
    }
    private func selectLine(_ line: Int) {
        let start = starts[min(max(line, 1), starts.count) - 1]
        selectedRange = .init(location: start, length: 0)
        becomeFirstResponder(); scrollRangeToVisible(selectedRange)
    }
    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        guard !wraps,
              let start = position(from: beginningOfDocument, offset: min(range.location, textStorage.length)) else { return }
        let rect = caretRect(for: start)
        guard rect.minX.isFinite else { return }
        let minOffsetX = -adjustedContentInset.left
        let visibleLeft = bounds.minX + adjustedContentInset.left
        if rect.minX < visibleLeft {
            contentOffset.x = max(minOffsetX, rect.minX - adjustedContentInset.left - 8)
        } else if rect.maxX > bounds.maxX {
            let usageWidth = textLayoutManager.map {
                ceil($0.usageBoundsForTextContainer.maxX + textContainerInset.left + textContainerInset.right)
            } ?? 0
            let fullWidth = max(contentSize.width, usageWidth)
            if contentSize.width < fullWidth { contentSize.width = fullWidth }
            let maxOffsetX = max(minOffsetX, fullWidth - bounds.width + adjustedContentInset.right)
            contentOffset.x = min(maxOffsetX, rect.maxX - bounds.width + 8)
        }
    }
    func updateCursor() {
        guard let session, !session.isDirty, selectedRange.location <= textStorage.length else { return }
        guard indexIsCurrent else {
            if indexTask == nil { indexLines() }
            return
        }
        let offset = selectedRange.location
        var lo = 0, hi = starts.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid }
        }
        // Count composed characters only on the current line. TextKit offsets are UTF-16.
        let prefix = textStorage.mutableString.substring(with: NSRange(location: starts[lo], length: offset - starts[lo]))
        let cursor = DocumentEditorSession.Cursor(line: lo + 1, column: prefix.count + 1)
        if session.cursor != cursor { session.cursor = cursor }
    }
    private func positionNumbers() {
        let width = gutterWidth
        let x = wraps ? max(bounds.minX, 0) : bounds.minX
        gutter.frame = CGRect(x: x, y: bounds.minY, width: width, height: bounds.height)
        let pixel = 1 / max(1, traitCollection.displayScale)
        separator.frame = CGRect(x: width - pixel, y: 0, width: pixel, height: bounds.height)
        labels.forEach { $0.isHidden = true }
        guard showLines, !starts.isEmpty, let top = closestPosition(to: CGPoint(x: bounds.minX + width + 8, y: bounds.minY)) else { return }
        let first = offset(from: beginningOfDocument, to: top)
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] < first { lo = mid + 1 } else { hi = mid }
        }
        var used = 0
        for i in max(0, lo - 1)..<starts.count {
            guard starts[i] <= textStorage.length, let pos = position(from: beginningOfDocument, offset: starts[i]) else { break }
            let rect = caretRect(for: pos)
            if rect.minY > bounds.maxY || used >= 180 { break }
            if rect.maxY < bounds.minY { continue }
            if used == labels.count {
                let label = UILabel()
                label.font = cachedNumberFont
                label.layer.zPosition = 2
                label.textColor = .secondaryLabel; label.textAlignment = .right
                label.isAccessibilityElement = false
                addSubview(label); labels.append(label)
            }
            let label = labels[used]
            label.text = String(i + 1); label.isHidden = false
            label.frame = CGRect(x: x + 4, y: rect.minY, width: width - 12, height: rect.height)
            used += 1
        }
    }
    /// Where to open, until the view has settled there or the reader has taken over.
    private var opening: EditorOpeningPosition?
    private var openingAttempts = 0, openingScheduled = false

    init(session: DocumentEditorSession) {
        // The designated initialiser builds a TextKit 1 stack unless handed a TextKit 2 container.
        let content = NSTextContentStorage(), layout = NSTextLayoutManager()
        let container = EditorTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.textContainer = container
        content.addTextLayoutManager(layout)
        super.init(frame: .zero, textContainer: container)
        self.session = session
        gutter.isUserInteractionEnabled = false
        gutter.isHidden = true; gutter.layer.zPosition = 1
        gutter.backgroundColor = .systemBackground
        separator.backgroundColor = .separator
        gutter.addSubview(separator); addSubview(gutter)
        refreshNumberFont()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: EditorTextView, _) in
            view.refreshNumberFont()
            view.lastWidth = -1; view.setNeedsLayout()
        }
        backgroundColor = .systemBackground
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = true
        isFindInteractionEnabled = true
        allowsEditingTextAttributes = false
        dataDetectorTypes = []
        // Typographic quotes and dashes change the bytes of Markdown, HTML and code alike.
        smartQuotesType = .no; smartDashesType = .no; smartInsertDeleteType = .no
        let prose = session.kind == .prose
        autocorrectionType = prose ? .default : .no
        autocapitalizationType = prose ? .sentences : .none
        spellCheckingType = prose ? .default : .no
        inlinePredictionType = prose ? .default : .no
        accessibilityIdentifier = "document-editor-text"
        accessibilityLabel = "Text of \(RemotePath.displayName(session.filename))"
        typingAttributes = Self.attributes
        attributedText = NSAttributedString(string: session.initialText, attributes: Self.attributes)
        // After the text is in: only edits made to it from here on are told to the session.
        textStorage.delegate = edits
        edits.session = session
        selectedRange = NSRange(location: 0, length: 0)
        if let opening = session.opening, opening.character > 0 { self.opening = opening }
        session.view = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static var font: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: .regular))
    }
    static var attributes: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: UIColor.label] }

    /// TextKit 2's `UITextView` resets `contentSize.width` to the viewport width even when wrapping is
    /// off; preserve the laid-out unwrapped width so horizontal scrolling stays reachable.
    override var contentSize: CGSize {
        get { super.contentSize }
        set {
            guard !wraps, let manager = textLayoutManager else {
                super.contentSize = newValue
                return
            }
            let needed = ceil(manager.usageBoundsForTextContainer.maxX + textContainerInset.left + textContainerInset.right)
            super.contentSize = CGSize(width: max(newValue.width, needed), height: newValue.height)
        }
    }

    /// Text keeps a readable measure on a wide screen, and there is room to scroll the last line well
    /// clear of the keyboard and the bottom edge.
    override func layoutSubviews() {
        var targetLeftContentInset: CGFloat?
        let wasAtLeadingEdge = contentOffset.x <= -adjustedContentInset.left + 1
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            let side = max(20, (bounds.width - Self.readableWidth) / 2)
            let leftContentInset: CGFloat
            let leftTextInset: CGFloat
            if showLines && !wraps {
                // Keep the pinned gutter in contentInset.left so UIKit's caret tracking and Find
                // scroll ranges clear of the opaque gutter rather than underneath it.
                gutterWidth = numberGutterWidth
                leftContentInset = gutterWidth
                leftTextInset = 8
            } else {
                leftContentInset = 0
                leftTextInset = showLines ? max(numberGutterWidth + 8, side) : side
                gutterWidth = showLines ? leftTextInset - 8 : 0
            }
            targetLeftContentInset = leftContentInset
            let rightTextInset: CGFloat = (showLines && !wraps) ? 20 : side
            let insets = UIEdgeInsets(top: 16, left: leftTextInset, bottom: 120, right: rightTextInset)
            if textContainerInset != insets { textContainerInset = insets }
        }
        super.layoutSubviews()
        if !wraps, let manager = textLayoutManager {
            let needed = ceil(manager.usageBoundsForTextContainer.maxX + textContainerInset.left + textContainerInset.right)
            if contentSize.width < needed { contentSize.width = needed }
        }
        // Update contentInset.left after super.layoutSubviews() and contentSize expansion,
        // so UIScrollView does not clamp horizontal scroll against a stale viewport width.
        if let leftContentInset = targetLeftContentInset, contentInset.left != leftContentInset {
            contentInset.left = leftContentInset
            horizontalScrollIndicatorInsets.left = leftContentInset
            if wasAtLeadingEdge { contentOffset.x = -adjustedContentInset.left }
        }
        if opening != nil { scheduleOpeningPosition() }
        if showLines { positionNumbers() }
    }

    /// Scrolls to where the reader was. Heights above a place far down a long file are estimates until
    /// the lines there are laid out, so it is put right again until two turns agree; touching the text
    /// ends it at once.
    private func scheduleOpeningPosition() {
        guard !openingScheduled, window != nil, bounds.width > 0 else { return }
        openingScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.openingScheduled = false
            guard let opening = self.opening, self.window != nil else { return }
            guard !self.isTracking, !self.isDecelerating, !self.isFirstResponder,
                  let position = self.position(from: self.beginningOfDocument, offset: min(opening.character, self.textStorage.length)) else {
                self.opening = nil; return
            }
            self.layoutIfNeeded()
            let rect = self.caretRect(for: position)
            guard rect.height > 0, rect.minY.isFinite else { self.opening = nil; return }
            let top = -self.adjustedContentInset.top
            let y = min(max(top, rect.minY - opening.viewportY),
                        max(top, self.contentSize.height - self.bounds.height + self.adjustedContentInset.bottom))
            let stable = abs(self.contentOffset.y - y) < 0.5
            if !stable { self.setContentOffset(CGPoint(x: self.contentOffset.x, y: y), animated: false) }
            self.openingAttempts += 1
            if (stable && self.openingAttempts > 1) || self.openingAttempts >= 30 { self.opening = nil } else { self.scheduleOpeningPosition() }
        }
    }
    var isOpeningAtReadersPlace: Bool { opening != nil }

    override var keyCommands: [UIKeyCommand]? {
        let save = UIKeyCommand(title: "Save", action: #selector(saveDocument(_:)), input: "s", modifierFlags: .command)
        save.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [save]
    }
    @objc func saveDocument(_ sender: Any?) { session?.save?() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(saveDocument(_:)) { return session?.isDirty == true }
        return super.canPerformAction(action, withSender: sender)
    }

    // MARK: Accessory bar

    private(set) var accessoryBar: EditorAccessoryBar?
    /// Above the software keyboard: the keys it keeps a page or two away, and a way to put it away.
    func installAccessoryBar() {
        let bar = EditorAccessoryBar(textView: self, kind: session?.kind ?? .code)
        accessoryBar = bar
        inputAccessoryView = bar
        // The row has Undo and Redo of its own, so the bar an iPad adds beside the keyboard for them is
        // left empty and there is one row of keys, not two.
        inputAssistantItem.leadingBarButtonGroups = []; inputAssistantItem.trailingBarButtonGroups = []
        updateUndoItems()
    }
    func updateUndoItems() {
        accessoryBar?.setUndo(undoManager?.canUndo == true, redo: undoManager?.canRedo == true)
    }
    func undoEdit() { undoManager?.undo(); updateUndoItems() }
    func redoEdit() { undoManager?.redo(); updateUndoItems() }
    @objc func showFind() { findInteraction?.presentFindNavigator(showingReplace: false) }
}

/// Tells the session where the text's characters changed. Colours laid on change no characters, and are not told.
private final class EditObserver: NSObject, NSTextStorageDelegate {
    weak var session: DocumentEditorSession?
    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorage.EditActions, range editedRange: NSRange,
                     changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            session?.charactersChanged(in: editedRange, length: textStorage.length)
            session?.view?.linesChanged(in: editedRange, length: textStorage.length)
        }
    }
}

/// The row of keys above the software keyboard. Tab, Undo and Redo come first, then the punctuation the
/// file's kind of text is written with, which the keyboard keeps on its second and third pages. The row
/// scrolls sideways inside one piece of glass, as the system's own bars float above the keyboard, and the
/// key that puts the keyboard away stays where it is.
final class EditorAccessoryBar: UIInputView, UIInputViewAudioFeedback {
    static let codeKeys = ["{", "}", "[", "]", "(", ")", "<", ">", "=", "_", "-", "/", "\\", "|", "#", "\"", "'", ":", ";",
                           "*", "+", "&", "$", "%", "@", "!", "?", "^", "~", "`"]
    static let proseKeys = ["#", "*", "_", "-", ">", "`", "[", "]", "(", ")", "!", "|", "~", "=", "+", "<", "/"]

    private weak var textView: EditorTextView?
    private let scroll = KeyScrollView()
    private var undoKey: UIButton?, redoKey: UIButton?
    /// Stays still while the keys move beneath it.
    private let viewport = FadingEdges()
    var enableInputClicksWhenVisible: Bool { true }

    init(textView: EditorTextView, kind: EditorTextKind) {
        self.textView = textView
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 56), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        backgroundColor = .clear
        let row = UIStackView()
        row.axis = .horizontal; row.spacing = 2; row.alignment = .center
        let undo = key(symbol: "arrow.uturn.backward", label: "Undo") { $0.undoEdit() }
        let redo = key(symbol: "arrow.uturn.forward", label: "Redo") { $0.redoEdit() }
        undoKey = undo; redoKey = redo
        row.addArrangedSubview(key(symbol: "arrow.right.to.line", label: "Tab") { $0.insertText("\t") })
        row.addArrangedSubview(undo); row.addArrangedSubview(redo)
        let rule = UIView()
        rule.backgroundColor = .separator
        rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
        rule.heightAnchor.constraint(equalToConstant: 22).isActive = true
        row.setCustomSpacing(8, after: redo)
        row.addArrangedSubview(rule)
        row.setCustomSpacing(8, after: rule)
        for character in kind == .prose ? Self.proseKeys : Self.codeKeys {
            row.addArrangedSubview(key(title: character, label: nil) { $0.insertText(character) })
        }

        let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        glass.cornerConfiguration = .capsule()
        glass.clipsToBounds = true
        var away = UIButton.Configuration.glass()
        away.image = UIImage(systemName: "keyboard.chevron.compact.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        away.baseForegroundColor = .label
        away.cornerStyle = .capsule
        let hide = UIButton(configuration: away, primaryAction: UIAction { [weak textView] _ in textView?.resignFirstResponder() })
        hide.accessibilityLabel = "Hide Keyboard"
        hide.showsLargeContentViewer = true
        hide.largeContentTitle = "Hide Keyboard"; hide.largeContentImage = away.image

        scroll.showsHorizontalScrollIndicator = false; scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.accessibilityIdentifier = "editor-keys"
        for view in [row, scroll, viewport, glass, hide] as [UIView] { view.translatesAutoresizingMaskIntoConstraints = false }
        scroll.addSubview(row); viewport.addSubview(scroll); glass.contentView.addSubview(viewport); addSubview(glass); addSubview(hide)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: content.topAnchor), row.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            row.heightAnchor.constraint(equalTo: frame.heightAnchor),
            scroll.leadingAnchor.constraint(equalTo: viewport.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: viewport.topAnchor), scroll.bottomAnchor.constraint(equalTo: viewport.bottomAnchor),
            viewport.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor), viewport.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            viewport.topAnchor.constraint(equalTo: glass.contentView.topAnchor), viewport.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 10),
            glass.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -8),
            glass.heightAnchor.constraint(equalToConstant: 44), glass.centerYAnchor.constraint(equalTo: centerYAnchor),
            hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -10),
            hide.widthAnchor.constraint(equalToConstant: 48), hide.heightAnchor.constraint(equalToConstant: 44),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addInteraction(UILargeContentViewerInteraction())
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setUndo(_ undo: Bool, redo: Bool) {
        undoKey?.isEnabled = undo; redoKey?.isEnabled = redo
    }

    /// A key as wide as the keyboard's own and as tall as a finger. Its letter does not grow with the text
    /// size, as the keyboard's do not; touching and holding shows it large instead.
    private func key(title: String? = nil, symbol: String? = nil, label: String?, _ press: @escaping (EditorTextView) -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
        if let title {
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.monospacedSystemFont(ofSize: 19, weight: .regular)]))
        }
        if let symbol {
            configuration.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            guard let view = self?.textView else { return }
            UIDevice.current.playInputClick()
            press(view)
        })
        button.accessibilityLabel = label
        button.showsLargeContentViewer = true
        if let title { button.largeContentTitle = title } else { button.largeContentTitle = label; button.largeContentImage = configuration.image }
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return button
    }

    /// What is inside fades out at its two ends, so a key half under an edge doesn't look cut off.
    private final class FadingEdges: UIView {
        private let fade = CAGradientLayer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
            fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
            layer.mask = fade
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            fade.frame = bounds
            let edge = bounds.width > 0 ? min(0.2, 14 / bounds.width) : 0
            fade.locations = [0, NSNumber(value: Double(edge * 0.5)), NSNumber(value: Double(1 - edge)), 1]
            CATransaction.commit()
        }
    }

    /// A row of buttons that still scrolls when the drag starts on one of them.
    private final class KeyScrollView: UIScrollView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            // A key shows it is pressed as it is touched, as the keyboard's own do, and not when the
            // finger lifts. A drag that starts on one still scrolls: see below.
            delaysContentTouches = false
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func touchesShouldCancel(in view: UIView) -> Bool { true }
    }
}

/// The editing surface in SwiftUI. Nothing is pushed into the text view after it is made: the session
/// reads from it, so an update of the screen around it never touches the text.
struct EditorTextArea: UIViewRepresentable {
    let session: DocumentEditorSession
    var numbers = false
    var wrap = true
    func makeCoordinator() -> Coordinator { Coordinator(session: session) }
    func makeUIView(context: Context) -> EditorTextView {
        let view = EditorTextView(session: session)
        view.delegate = context.coordinator
        view.installAccessoryBar()
        context.coordinator.attach(view)
        return view
    }
    func updateUIView(_ view: EditorTextView, context: Context) { view.configure(numbers: numbers, wrap: wrap) }
    static func dismantleUIView(_ view: EditorTextView, coordinator: Coordinator) {
        coordinator.session.detach(view)
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        let session: DocumentEditorSession
        private(set) var highlighter: EditorHighlighter?
        private var traitRegistration: (any UITraitChangeRegistration)?
        /// Characters Return has read to find its line's indentation, which tests hold to the line's length.
        private(set) var charactersReadForIndentation = 0
        init(session: DocumentEditorSession) { self.session = session }

        func attach(_ view: EditorTextView) {
            let highlighter = EditorHighlighter(view: view, language: SourceLanguage.forFilename(session.filename))
            self.highlighter = highlighter
            highlighter.schedule(after: .zero)
            // The colours are fixed for light or dark, so they are worked out again when that changes.
            traitRegistration = view.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak highlighter] (_: EditorTextView, _) in
                highlighter?.schedule(after: .zero)
            }
        }
        func detach() { highlighter?.cancel(); highlighter = nil }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? EditorTextView)?.updateCursor()
        }

        func textViewDidChange(_ textView: UITextView) {
            session.textChanged()
            (textView as? EditorTextView)?.updateUndoItems()
            highlighter?.schedule(after: EditorHighlighter.typingPause)
        }

        /// Return keeps the line's indentation, as an editor for code and lists is expected to.
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", textView.markedTextRange == nil else { return true }
            // Read where it is: asking the text view for its string would copy the whole document.
            let indent = Self.indentation(before: range.location, in: textView.textStorage.mutableString, read: &charactersReadForIndentation)
            guard !indent.isEmpty else { return true }
            textView.insertText("\n" + indent)
            return false
        }

        /// The spaces and tabs the line holding `location` starts with, up to `location`.
        static func indentation(before location: Int, in text: NSString) -> String {
            var read = 0
            return indentation(before: location, in: text, read: &read)
        }
        /// The same, adding the characters it read to `read`.
        static func indentation(before location: Int, in text: NSString, read: inout Int) -> String {
            guard location <= text.length else { return "" }
            var start = location
            while start > 0 {
                let previous = text.character(at: start - 1)
                read += 1
                if previous == 0x0A || previous == 0x0D { break }
                start -= 1
            }
            var end = start
            while end < location {
                let character = text.character(at: end)
                read += 1
                guard character == 0x20 || character == 0x09 else { break }
                end += 1
            }
            return text.substring(with: NSRange(location: start, length: end - start))
        }
    }
}

/// Colours the text being edited, between keystrokes and never during one. The whole document is read
/// again once typing pauses, away from the main actor; what comes back is laid over the text only where a
/// colour actually differs, so a small edit touches a few characters' attributes and not the document's.
@MainActor final class EditorHighlighter {
    static let typingPause: Duration = .milliseconds(280)
    private weak var view: EditorTextView?
    private let language: String?
    private var task: Task<Void, Never>?
    /// The reading of the text now under way. Once the tokenizer has a text it reads all of it, stopped
    /// or not, so the next pass waits for this one to end instead of queueing another behind it.
    private var reading: Task<SourceHighlightRuns?, Never>?
    /// Whether any colour has been laid on, so plain text is never walked for nothing.
    private var coloured = false
    /// How many times colours were laid on, which tests hold to what the edits call for.
    private(set) var applications = 0
    /// How many times the colours were compared with the text, changed or not.
    private(set) var passes = 0
    /// Stretches of one colour read from the text to compare with the colours wanted, and characters given
    /// a new colour, over all passes. Tests hold them to what the edits call for: they count the work, so
    /// they don't depend on how busy the device is.
    private(set) var stretchesCompared = 0
    private(set) var charactersRecoloured = 0
    /// How long the last pass took, on the main thread's CPU and by the clock. It runs on the main actor,
    /// between keystrokes, and tests hold it to a frame.
    private(set) var lastPass: (onCPU: Duration, byTheClock: Duration) = (.zero, .zero)

    init(view: EditorTextView, language: String?) { self.view = view; self.language = language }

    func cancel() { task?.cancel(); task = nil }

    func schedule(after delay: Duration) {
        task?.cancel()
        guard let language, let view else { return }
        // Too large to colour: cheaper to know from the length than from the text.
        guard view.textStorage.length <= SourceHighlighting.byteLimit else {
            if coloured { apply(nil, to: view) }
            return
        }
        task = Task { [weak self, weak view] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            // By the time an overtaken reading has ended, typing may have overtaken this pass too, and
            // then it reads nothing: at most one reading is ever wasted, however fast the typing.
            if let earlier = self?.reading { _ = await earlier.value }
            guard !Task.isCancelled, let self, let view, let session = view.session else { return }
            // Text an input method is still composing isn't recoloured under it; committing it comes back here.
            guard view.markedTextRange == nil else { return }
            let generation = session.generation, text = view.textStorage.string
            let dark = view.traitCollection.userInterfaceStyle == .dark
            // Its own task, away from the main actor, and stopped with this one: a pass that typing has
            // overtaken doesn't go on reading a text nobody will see coloured.
            let reading = Task.detached(priority: .utility) { () -> SourceHighlightRuns? in
                try? await SourceHighlighting.shared.runs(text, language: language, dark: dark)
            }
            self.reading = reading
            let runs = await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
            if self.reading == reading { self.reading = nil }
            guard !Task.isCancelled, session.generation == generation, view.markedTextRange == nil else { return }
            self.apply(runs, to: view)
        }
    }

    private func apply(_ runs: SourceHighlightRuns?, to view: EditorTextView) {
        guard runs != nil || coloured else { return }
        let started = ContinuousClock.now, cpu = threadCPUTime()
        defer { passes += 1; lastPass = (threadCPUTime() - cpu, started.duration(to: .now)) }
        let storage = view.textStorage, length = storage.length, plain = UIColor.label
        var changed = false
        func colour(_ range: NSRange, _ wanted: UIColor) {
            var location = range.location
            let end = NSMaxRange(range)
            while location < end {
                var effective = NSRange()
                let current = storage.attribute(.foregroundColor, at: location, longestEffectiveRange: &effective,
                                                in: NSRange(location: location, length: end - location)) as? UIColor
                stretchesCompared += 1
                if !Self.same(current, wanted) {
                    if !changed { changed = true; storage.beginEditing() }
                    storage.addAttribute(.foregroundColor, value: wanted, range: effective)
                    charactersRecoloured += effective.length
                }
                location = max(NSMaxRange(effective), location + 1)
            }
        }
        var cursor = 0
        for run in runs?.runs ?? [] where run.range.location >= cursor && NSMaxRange(run.range) <= length {
            if run.range.location > cursor { colour(NSRange(location: cursor, length: run.range.location - cursor), plain) }
            colour(run.range, run.color)
            cursor = NSMaxRange(run.range)
        }
        if cursor < length { colour(NSRange(location: cursor, length: length - cursor), plain) }
        if changed { storage.endEditing(); applications += 1 }
        coloured = runs != nil
    }

    /// Syntax colours are made anew for each pass, so they are compared by value.
    private static func same(_ current: UIColor?, _ wanted: UIColor) -> Bool {
        guard let current else { return false }
        return current == wanted || current.cgColor == wanted.cgColor
    }
}

/// The calling thread's own time on a CPU. Time spent waiting for one, as on a busy device, isn't counted.
func threadCPUTime() -> Duration { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))) }
#endif
