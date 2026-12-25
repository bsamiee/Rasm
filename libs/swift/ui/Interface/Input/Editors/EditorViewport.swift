internal import AppKit
internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class EditorTextView: NSTextView {
    struct InsertionPoint: Equatable {
        let location: Int
        let color: NSColor
    }

    struct PasteboardReader {
        let type: NSPasteboard.PasteboardType
        var isLast = false
        var otherwise: NSPasteboard.PasteboardType?
        let text: @MainActor (NSPasteboard) -> String?
    }

    private static let assistances: [(stated: WritableKeyPath<TextAssistance, Bool>, native: ReferenceWritableKeyPath<NSTextView, Bool>)] = [
        (\.correctsSpelling, \.isAutomaticSpellingCorrectionEnabled), (\.replacesText, \.isAutomaticTextReplacementEnabled), (\.substitutesQuotes, \.isAutomaticQuoteSubstitutionEnabled),
        (\.substitutesDashes, \.isAutomaticDashSubstitutionEnabled), (\.checksSpelling, \.isContinuousSpellCheckingEnabled), (\.checksGrammar, \.isGrammarCheckingEnabled),
        (\.completes, \.isAutomaticTextCompletionEnabled), (\.spacesPastedWords, \.smartInsertDeleteEnabled), (\.detectsLinks, \.isAutomaticLinkDetectionEnabled),
        (\.detectsData, \.isAutomaticDataDetectionEnabled)
    ]

    var onFragmentLayout: (@MainActor (NSTextRange) -> Void)?
    var onViewportLayout: (@MainActor () -> Void)?
    @Invalidating(.display) var currentLineColor: NSColor? = nil
    @Invalidating(.display) var activeLineIndex: Int? = nil
    @Invalidating(.display) var findInsertionPoint: InsertionPoint? = nil
    @Invalidating(.display) var prompt: String? = nil
    @Invalidating(.display) var isBlank = true
    var promptColor = NSColor.placeholderTextColor
    var onInputBoundary: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor () -> Void)?
    var onAssistance: (@MainActor (TextAssistance) -> Void)?
    var rotors: (@MainActor () -> [NSAccessibilityCustomRotor])?
    var onLineCommand: (@MainActor (CodeEditingCommand) -> Bool)?
    var openLink: (@MainActor (Int) -> Bool)?
    var findCommand: (@MainActor (NSTextFinder.Action) -> (@MainActor () -> Void)?)?
    weak var documentUndoManager: UndoManager?
    var completionTriggers: Set<Character> = []
    var readers: [PasteboardReader] = [] { didSet { (oldValue.map(\.type) == readers.map(\.type) ? nil : self)?.updateDragTypeRegistration() } }
    var writers: [(type: NSPasteboard.PasteboardType, text: @MainActor (String) -> String?)] = []
    var assistsInPlace = true { didSet { (oldValue == assistsInPlace ? nil : self)?.settleAssistance() } }
    private var stated: TextAssistance?
    private var assistance = TextAssistance.source
    private(set) var actionName: LocalizedStringResource?
    private(set) var isHandlingInput = false

    override var undoManager: UndoManager? { documentUndoManager ?? super.undoManager }

    var showsRewrite: Bool {
        switch writingToolsCoordinator?.state {
        case .interactiveResting, .interactiveStreaming: true
        case .inactive, .noninteractive, nil: false
        @unknown default: false
        }
    }

    // --- [RENDERING]

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let host = unsafe window
        let selection = selectedRange()
        let ink = host?.isKeyWindow == true && host?.firstResponder === self && selection.location != NSNotFound ? currentLineColor : nil
        switch ink.flatMap({ ink in
            textLayoutManager.flatMap { manager in
                manager.textContentManager.flatMap { content in
                    content.location(content.documentRange.location, offsetBy: selection.location).flatMap { location in
                        manager.textLayoutFragment(for: location).map { fragment in (color: ink, frame: fragment.layoutFragmentFrame) }
                    }
                }
            }
        }) {
        case let hit?:
            hit.color.setFill()
            NSRect(x: rect.minX, y: hit.frame.minY + textContainerOrigin.y, width: rect.width, height: hit.frame.height).intersection(rect).fill()
        case nil: break
        }
        switch (findInsertionPoint, textLayoutManager) {
        case (let insertion?, let manager?):
            let carets = manager.textContentManager.flatMap { content in content.location(content.documentRange.location, offsetBy: insertion.location) }
            switch carets.flatMap({ NSTextRange(location: $0, end: nil) }) {
            case let caret?:
                let origin = textContainerOrigin
                let pixel = convertFromBacking(CGSize(width: 1, height: 1)).width
                manager.enumerateTextSegments(in: caret, type: .selection, options: .rangeNotRequired) { _, frame, _, _ in
                    insertion.color.setFill()
                    CGRect(x: frame.minX + origin.x, y: frame.minY + origin.y, width: pixel, height: frame.height).intersection(rect).fill()
                    return false
                }
            case nil: break
            }
        default: break
        }
        let inset = unsafe textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0)
        let place = NSRect(x: inset, y: textContainerOrigin.y, width: max(0, bounds.width - 2 * inset), height: bounds.height)
        (isBlank ? prompt : nil).map { prompt in
            (prompt as NSString).draw(
                in: place, withAttributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: promptColor, .paragraphStyle: defaultParagraphStyle ?? .default])
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onViewportLayout?()
    }

    override func textViewportLayoutController(_ controller: NSTextViewportLayoutController, configureRenderingSurfaceFor fragment: NSTextLayoutFragment) {
        onFragmentLayout?(fragment.rangeInElement)
        super.textViewportLayoutController(controller, configureRenderingSurfaceFor: fragment)
    }

    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        onViewportLayout?()
    }

    // --- [INPUT]

    func assist(_ next: TextAssistance) {
        assistance = stated == next ? assistance : next
        stated = next
        settleAssistance()
        writingToolsBehavior = assistance.writingTools
        allowedWritingToolsResultOptions = assistance.rewritesAsPlainText ? .plainText : []
    }

    private func settleAssistance() {
        let active = assistsInPlace ? assistance : .source
        Self.assistances.forEach { entry in self[keyPath: entry.native] = active[keyPath: entry.stated] }
        inlinePredictionType = active.completes ? .default : .no
        mathExpressionCompletionType = inlinePredictionType
    }

    private func choosing(_ toggle: () -> Void) {
        assistsInPlace = true
        toggle()
        assistance = Self.assistances.reduce(into: assistance) { chosen, entry in chosen[keyPath: entry.stated] = self[keyPath: entry.native] }
        onAssistance?(assistance)
    }

    override func toggleAutomaticSpellingCorrection(_ sender: Any?) { choosing { super.toggleAutomaticSpellingCorrection(sender) } }

    override func toggleAutomaticTextReplacement(_ sender: Any?) { choosing { super.toggleAutomaticTextReplacement(sender) } }

    override func toggleAutomaticQuoteSubstitution(_ sender: Any?) { choosing { super.toggleAutomaticQuoteSubstitution(sender) } }

    override func toggleAutomaticDashSubstitution(_ sender: Any?) { choosing { super.toggleAutomaticDashSubstitution(sender) } }

    override func toggleContinuousSpellChecking(_ sender: Any?) { choosing { super.toggleContinuousSpellChecking(sender) } }

    override func toggleGrammarChecking(_ sender: Any?) { choosing { super.toggleGrammarChecking(sender) } }

    override func toggleSmartInsertDelete(_ sender: Any?) { choosing { super.toggleSmartInsertDelete(sender) } }

    override func toggleAutomaticTextCompletion(_ sender: Any?) { choosing { super.toggleAutomaticTextCompletion(sender) } }

    override func toggleAutomaticLinkDetection(_ sender: Any?) { choosing { super.toggleAutomaticLinkDetection(sender) } }

    override func toggleAutomaticDataDetection(_ sender: Any?) { choosing { super.toggleAutomaticDataDetection(sender) } }

    // --- [PASTEBOARD]

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { ordered(around: super.readablePasteboardTypes) }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { ordered(around: super.acceptableDragTypes) }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { super.writablePasteboardTypes + writers.map(\.type) }

    private func ordered(around types: [NSPasteboard.PasteboardType]) -> [NSPasteboard.PasteboardType] {
        let own = readers.map(\.type)
        return readers.filter { reader in !reader.isLast }.map(\.type) + types.filter { type in !own.contains(type) } + readers.filter(\.isLast).map(\.type)
    }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let reader = readers.first { reader in reader.type == type }
        switch (reader, reader?.text(board)) {
        case (nil, _): return super.readSelection(from: board, type: type)
        case (_, let text?):
            insertText(text, replacementRange: rangeForUserTextChange)
            return true
        case (let reader?, nil): return reader.otherwise.map { type in super.readSelection(from: board, type: type) } ?? false
        }
    }

    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let selected = selectedRanges.map { range in (string as NSString).substring(with: range.rangeValue) }.joined(separator: "\n")
        let written = writers.first { writer in writer.type == type }?.text(selected)
        return written.map { text in board.setString(text, forType: type) } ?? super.writeSelection(to: board, type: type)
    }

    private func naming(_ name: LocalizedStringResource, _ edit: () -> Void) {
        actionName = name
        edit()
        actionName = nil
    }

    override func paste(_ sender: Any?) { naming(LocalizedStringResource("Paste", bundle: .module)) { super.paste(sender) } }

    override func pasteAsPlainText(_ sender: Any?) { naming(LocalizedStringResource("Paste", bundle: .module)) { super.pasteAsPlainText(sender) } }

    override func cut(_ sender: Any?) { naming(LocalizedStringResource("Cut", bundle: .module)) { super.cut(sender) } }

    override func delete(_ sender: Any?) { naming(LocalizedStringResource("Delete", bundle: .module)) { super.delete(sender) } }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        var isAccepted = false
        naming(LocalizedStringResource("Drop", bundle: .module)) { isAccepted = super.performDragOperation(sender) }
        return isAccepted
    }

    // --- [COMPLETION]

    override var rangeForUserCompletion: NSRange {
        let caret = selectedRange().location
        let text = string as NSString
        let gap = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: NSRange(0..<min(caret, text.length)))
        let word = NSRange((gap.location == NSNotFound ? 0 : gap.upperBound)..<min(caret, text.length))
        let opens = text.substring(with: word).first.map(completionTriggers.contains) ?? false
        return opens ? word : super.rangeForUserCompletion
    }

    override func insertCompletion(_ word: String, forPartialWordRange range: NSRange, movement: Int, isFinal: Bool) {
        isHandlingInput = true
        super.insertCompletion(word, forPartialWordRange: range, movement: movement, isFinal: isFinal)
        isHandlingInput = !isFinal
        (isFinal ? onInputBoundary : nil)?()
    }

    // --- [FINDING]

    private func finding(_ item: Any?) -> (@MainActor () -> Void)? {
        (item as? any NSValidatedUserInterfaceItem).flatMap { item in NSTextFinder.Action(rawValue: item.tag) }.flatMap { action in findCommand?(action) }
    }

    override func performTextFinderAction(_ sender: Any?) {
        let command: (@MainActor () -> Void)? = usesFindBar ? { @MainActor in super.performTextFinderAction(sender) } : finding(sender)
        command?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(NSResponder.performTextFinderAction(_:)) && !usesFindBar ? finding(item) != nil : super.validateUserInterfaceItem(item)
    }

    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] { super.accessibilityCustomRotors() + (rotors?() ?? []) }

    override func accessibilityFrame() -> NSRect {
        let whole = super.accessibilityFrame()
        let shown = unsafe window.map { window in whole.intersection(window.convertToScreen(convert(visibleRect, to: nil))) } ?? whole
        return shown.isNull ? whole : shown
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        let wasHandlingInput = accepted && exchange(&isHandlingInput, with: false)
        needsDisplay = true
        (wasHandlingInput ? onInputBoundary : nil)?()
        (accepted ? onFocusChange : nil)?()
        return accepted
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handleInput { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { handleInput { super.unmarkText() } }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        handleInput { super.insertText(string, replacementRange: replacementRange) }
        let opens = (string as? String)?.last.map(completionTriggers.contains) ?? false
        (opens && actionName == nil ? self : nil)?.complete(nil)
    }

    private func handleInput(_ operation: () -> Void) {
        let wasHandlingInput = exchange(&isHandlingInput, with: true)
        operation()
        isHandlingInput = wasHandlingInput
        (wasHandlingInput ? nil : onInputBoundary)?()
    }

    override func mouseDown(with event: NSEvent) {
        let link = event.modifierFlags.contains(.command) ? openLink : nil
        switch link?(characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))) {
        case true?: ()
        case false?, nil: super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let command: CodeEditingCommand? =
            switch (modifiers, event.specialKey, event.charactersIgnoringModifiers) {
            case ([.command, .control], .upArrow?, _): .moveLinesUp
            case ([.command, .control], .downArrow?, _): .moveLinesDown
            case ([.command, .control], .leftArrow?, _): .toggleFold
            case ([.command], _, "'"): .nextProblem
            case ([.command, .shift], _, "'"), ([.command, .shift], _, "\""): .previousProblem
            default: nil
            }
        switch command {
        case let command? where onLineCommand?(command) == true: break
        default: super.keyDown(with: event)
        }
    }
}

final class EditorViewport: NSScrollView {
    let textView: EditorTextView
    private let textContainer: NSTextContainer
    var onBoundsChange: (@MainActor () -> Void)?
    var motionScale = Motion()
    var height = EditorHeight.fills
    var overscroll: CGFloat = 0 { didSet { (oldValue == overscroll ? nil : self)?.settleOverscroll() } }
    var isRightToLeft = false { didSet { (oldValue == isRightToLeft ? nil : self)?.tile() } }
    var leadingGutterView: NSView? {
        didSet {
            switch oldValue {
            case let previous? where previous !== leadingGutterView && (unsafe previous.superview) === self: previous.removeFromSuperview()
            default: break
            }
            switch leadingGutterView {
            case let gutter? where (unsafe gutter.superview) !== self: addSubview(gutter)
            default: break
            }
            tile()
        }
    }

    private var token: ScrollToken?
    private var tokenObserver: UUID?
    private var lastObservedGeneration: UInt64 = 0
    private var observations: [NotificationCenter.ObservationToken] = []
    private var restored: EditorSession.ScrollPosition?
    private var revealed: NSRange?
    private var findTarget: NSRange?
    private var isSettling = false
    private var gutterWidth: CGFloat = 0

    init(textContainer: NSTextContainer) {
        self.textContainer = textContainer
        textView = EditorTextView(frame: .zero, textContainer: textContainer)
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        autohidesScrollers = true
        hasVerticalScroller = true
        hasHorizontalScroller = true
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
        textContainer.widthTracksTextView = false
        documentView = textView
        observations = [
            NotificationCenter.default.addObserver(of: contentView as NSView, for: .boundsDidChange) { [weak self] _ in self?.contentBoundsDidChange() },
            NotificationCenter.default.addObserver(of: self as NSScrollView, for: .willStartLiveScroll) { [weak self] _ in self?.cancelRestoration() },
            NotificationCenter.default.addObserver(of: self as NSScrollView, for: .didLiveScroll) { [weak self] _ in self?.cancelRestoration() }
        ]
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit {
        switch (token, tokenObserver) {
        case (let active?, let observer?): active.removeObserver(observer)
        default: break
        }
    }

    var scrollPosition: EditorSession.ScrollPosition? {
        let visible = contentView.bounds
        let origin = textView.textContainerOrigin
        let manager = textView.textLayoutManager
        let first = manager?.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visible.minY - origin.y)))
        let current = first.flatMap { fragment in
            manager?.textContentManager.map { content in
                EditorSession.ScrollPosition(
                    offset: content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location), distance: fragment.layoutFragmentFrame.minY + origin.y - visible.minY,
                    x: visible.minX)
            }
        }
        return restored ?? current
    }

    // --- [LAYOUT]

    override func tile() {
        super.tile()
        switch leadingGutterView {
        case let gutter?:
            let width = min(bounds.width, max(0, gutter.fittingSize.width))
            let contentWidth = max(0, bounds.width - width)
            let (gutterX, contentX): (CGFloat, CGFloat) = isRightToLeft ? (bounds.maxX - width, bounds.minX) : (bounds.minX, bounds.minX + width)
            gutter.frame = NSRect(x: gutterX, y: bounds.minY, width: width, height: bounds.height)
            contentView.frame = NSRect(x: contentX, y: bounds.minY, width: contentWidth, height: bounds.height)
            switch verticalScroller {
            case let scroller? where !scroller.isHidden:
                let scrollerX = isRightToLeft ? bounds.minX : max(contentX, bounds.maxX - scroller.frame.width)
                scroller.frame = NSRect(x: scrollerX, y: bounds.minY, width: scroller.frame.width, height: bounds.height)
            default: break
            }
            switch horizontalScroller {
            case let scroller? where !scroller.isHidden: scroller.frame = NSRect(x: contentX, y: bounds.maxY - scroller.frame.height, width: contentWidth, height: scroller.frame.height)
            default: break
            }
        case nil: break
        }
    }

    func refreshGutterWidth() {
        let width = leadingGutterView?.fittingSize.width ?? 0
        let previous = exchange(&gutterWidth, with: width)
        (previous == width ? nil : self)?.tile()
    }

    private func contentBoundsDidChange() {
        resizeDocument()
        onBoundsChange?()
    }

    func resizeDocument() {
        let wrapping = !textView.isHorizontallyResizable
        let viewport = contentView.bounds.width
        let usable = viewport - 2 * textView.textContainerInset.width
        let width = wrapping ? max(1, usable) : CGFloat.greatestFiniteMagnitude
        (wrapping && usable > 0 && textView.frame.width != viewport ? textView : nil)?.setFrameSize(CGSize(width: viewport, height: textView.frame.height))
        (textContainer.size.width == width ? nil : textContainer)?.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    func settleOverscroll() {
        let line = textView.font.map { font in font.ascender - font.descender + font.leading } ?? 0
        let room = textView.frame.height > bounds.height ? max(0, bounds.height * overscroll - line) : 0
        switch contentInsets.bottom == room {
        case true: ()
        case false:
            contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: room, right: 0)
            scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -room, right: 0)
        }
    }

    func height(fitting width: CGFloat, limit: CGFloat) -> CGFloat {
        let insets = textView.textContainerInset
        let room = width - (leadingGutterView?.fittingSize.width ?? 0) - 2 * insets.width
        (textView.isHorizontallyResizable || room <= 0 || textContainer.size.width == room ? nil : textContainer)?.size = CGSize(width: room, height: .greatestFiniteMagnitude)
        defer { resizeDocument() }
        var height: CGFloat = 0
        _ = textView.textLayoutManager.flatMap { manager in
            manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout, .ensuresExtraLineFragment]) { fragment in
                height = fragment.layoutFragmentFrame.maxY
                return height + 2 * insets.height < limit
            }
        }
        return height + 2 * insets.height
    }

    // --- [SCROLLING]

    override func scrollWheel(with event: NSEvent) {
        switch height {
        case .fits where textView.frame.height <= contentView.bounds.height: unsafe nextResponder?.scrollWheel(with: event)
        case .fits, .fills: super.scrollWheel(with: event)
        }
    }

    func restoreScroll(to position: EditorSession.ScrollPosition?) {
        restored = position ?? EditorSession.ScrollPosition(offset: 0, distance: textView.textContainerOrigin.y, x: 0)
        (revealed, findTarget) = (nil, nil)
    }

    func cancelRestoration() { (restored, revealed) = (nil, nil) }

    func reveal(_ range: NSRange) { revealed = range }

    func settle(find range: NSRange?) {
        let clip = contentView
        switch (unsafe window, clip.bounds.isEmpty || isSettling) {
        case (.some, false):
            isSettling = true
            defer { isSettling = false }
            switch restored.take() {
            case let position?:
                layoutSubtreeIfNeeded()
                let y = layOut(at: position.offset).map { frame in frame.minY + textView.textContainerOrigin.y - position.distance } ?? 0
                clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: CGPoint(x: position.x, y: y), size: clip.bounds.size)).origin)
                reflectScrolledClipView(clip)
            case nil: break
            }
            revealed.take().map(show)
            let previous = exchange(&findTarget, with: range)
            (previous == range ? nil : range).map(show)
        default: break
        }
    }

    private func show(_ range: NSRange) {
        _ = layOut(at: range.location)
        textView.scrollRangeToVisible(range)
        (range.length > 0 ? textView : nil)?.showFindIndicator(for: range)
    }

    private func layOut(at offset: Int) -> CGRect? {
        textView.textLayoutManager.flatMap { manager in
            manager.textContentManager.flatMap { content in
                let length = content.offset(from: content.documentRange.location, to: content.documentRange.endLocation)
                return content.location(content.documentRange.location, offsetBy: min(max(0, offset), length)).flatMap { location in
                    _ = manager.textViewportLayoutController.relocateViewport(to: location)
                    return manager.textLayoutFragment(for: location)?.layoutFragmentFrame
                }
            }
        }
    }

    func attachToken(_ next: ScrollToken?) {
        switch (token, next) {
        case (let current?, let incoming?) where current === incoming: consumeToken()
        default:
            switch (token, tokenObserver) {
            case (let current?, let observer?): current.removeObserver(observer)
            default: break
            }
            token = next
            tokenObserver = next?.addObserver { [weak self] in self?.consumeToken() }
            lastObservedGeneration = next?.currentGeneration ?? 0
        }
    }

    private func consumeToken() {
        switch token?.consume(lastObserved: &lastObservedGeneration) {
        case let request?: performScroll(to: request.target, motion: request.motion)
        case nil: break
        }
    }

    private func performScroll(to target: ScrollTargetOffset, motion: Motion.Timing) {
        switch target {
        case .bottom:
            _ = layOut(at: .max)
            layoutSubtreeIfNeeded()
        case .top, .leading, .trailing, .point, .rect: ()
        }
        let clip = contentView
        let visible = clip.bounds
        let bounds = textView.bounds
        let trailingX = max(bounds.minX, bounds.maxX - visible.width)
        let proposed: CGPoint =
            switch target {
            case .top: CGPoint(x: visible.minX, y: bounds.minY)
            case .bottom: CGPoint(x: visible.minX, y: bounds.maxY - visible.height)
            case .leading: CGPoint(x: isRightToLeft ? trailingX : bounds.minX, y: visible.minY)
            case .trailing: CGPoint(x: isRightToLeft ? bounds.minX : trailingX, y: visible.minY)
            case .point(let point): point
            case .rect(let rect):
                CGPoint(
                    x: rect.minX < visible.minX ? rect.minX : rect.maxX > visible.maxX ? rect.maxX - visible.width : visible.minX,
                    y: rect.minY < visible.minY ? rect.minY : rect.maxY > visible.maxY ? rect.maxY - visible.height : visible.minY)
            }
        let constrained = clip.constrainBoundsRect(CGRect(origin: proposed, size: visible.size)).origin
        switch motionScale.animation(motion) {
        case let animation?: NSAnimationContext.animate(animation) { clip.animator().setBoundsOrigin(constrained) }
        case nil:
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                clip.animator().setBoundsOrigin(constrained)
            }
        }
    }
}
