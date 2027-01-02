private import Algorithms
internal import AppKit
internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class EditorViewport: NSScrollView {
    struct Destination {
        var place: EditorSession.ScrollPosition?
        var request: EditorSession.ScrollRequest?
    }

    let textView: EditorTextView
    private let textContainer: NSTextContainer
    var motion = (scale: Motion(), policy: Motion.Policy.system)
    var height = EditorHeight.fills
    var destination = Destination()

    var leadingGutterView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            switch leadingGutterView {
            case let gutter?: addSubview(gutter)
            case nil: gutterWidth = 0
            }
            refreshGutterWidth()
            tile()
        }
    }

    var isRightToLeft = false { didSet { tile() } }
    private var gutterWidth: CGFloat = 0 { didSet { tile() } }
    private var observations: [NotificationCenter.ObservationToken] = []
    private var shownMatch: NSRange?
    private var isSettling = false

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
            NotificationCenter.default.addObserver(of: contentView as NSView, for: .boundsDidChange) { [weak self] _ in self?.boundsDidChange() },
            NotificationCenter.default.addObserver(of: self as NSScrollView, for: .didLiveScroll) { [weak self] _ in self?.destination = Destination() }
        ]
    }

    required init?(coder _: NSCoder) { nil }

    func detach() {
        observations.removeAll()
        textView.controller = nil
        textView.delegate = nil
        textView.endInput()
        textView.documentUndoManager = nil
        (textView.readers, textView.writers) = ([], [:])
    }

    var scrollPosition: EditorSession.ScrollPosition? {
        let (visible, origin) = (contentView.bounds, textView.textContainerOrigin)
        let current = textView.textLayoutManager.flatMap { manager in
            manager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visible.minY - origin.y))).map { fragment in
                EditorSession.ScrollPosition.fragment(
                    offset: manager.offset(of: fragment.rangeInElement.location), distance: fragment.layoutFragmentFrame.minY + origin.y - visible.minY, x: visible.minX)
            }
        }
        return destination.place ?? current
    }

    // --- [LAYOUT]

    override func tile() {
        super.tile()
        place()
    }

    func refreshGutterWidth() { assign(max(0, leadingGutterView?.fittingSize.width ?? 0), to: \.gutterWidth) }

    func resizeDocument() {
        let (viewport, usable) = (contentView.bounds.width, contentView.bounds.width - 2 * textView.textContainerInset.width)
        let wraps = !textView.isHorizontallyResizable
        resizeContainer(to: wraps ? max(1, usable) : .greatestFiniteMagnitude)
        textView.assign(wraps && usable > 0 ? viewport : nil, to: \.frame.size.width)
    }

    func overscroll(by share: CGFloat) {
        let line = textView.font.map { font in font.ascender - font.descender + font.leading } ?? 0
        let room = textView.frame.height > bounds.height ? max(0, bounds.height * share - line) : 0
        assign(room, to: \.contentInsets.bottom)
        assign(-room, to: \.scrollerInsets.bottom)
    }

    func height(fitting width: CGFloat, limit: CGFloat) -> CGFloat {
        let insets = textView.textContainerInset
        let room = width - (leadingGutterView?.fittingSize.width ?? 0) - 2 * insets.width
        resizeContainer(to: textView.isHorizontallyResizable || room <= 0 ? textContainer.size.width : room)
        defer { resizeDocument() }
        var height: CGFloat = 0
        textView.textLayoutManager?.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout, .ensuresExtraLineFragment]) { fragment in
            height = fragment.layoutFragmentFrame.maxY
            return height + 2 * insets.height < limit
        }
        return height + 2 * insets.height
    }

    private func place() {
        switch leadingGutterView {
        case let gutter?:
            let (strip, content) = bounds.divided(atDistance: min(bounds.width, gutterWidth), from: isRightToLeft ? .maxXEdge : .minXEdge)
            gutter.frame = strip
            contentView.frame = content
            verticalScroller?.frame = content.divided(atDistance: verticalScroller?.frame.width ?? 0, from: isRightToLeft ? .minXEdge : .maxXEdge).slice
            horizontalScroller?.frame = content.divided(atDistance: horizontalScroller?.frame.height ?? 0, from: .maxYEdge).slice
        case nil: return
        }
    }

    private func boundsDidChange() {
        resizeDocument()
        textView.controller?.viewportDidChange()
    }

    private func resizeContainer(to width: CGFloat) { textContainer.assign(CGSize(width: width, height: .greatestFiniteMagnitude), to: \.size) }

    // --- [SCROLLING]

    override func scrollWheel(with event: NSEvent) {
        let isVertical = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
        let isFitted = isVertical ? textView.frame.height <= contentView.bounds.height : textView.frame.width <= contentView.bounds.width
        switch height {
        case .fits where isFitted: unsafe nextResponder?.scrollWheel(with: event)
        case .fits, .fills: super.scrollWheel(with: event)
        }
    }

    func begin(at place: EditorSession.ScrollPosition?) { (destination, shownMatch) = place.map { (Destination(place: $0), nil) } ?? (destination, shownMatch) }

    func settle(find match: NSRange?, isReady: Bool) {
        let wasSettling = exchange(&isSettling, with: true)
        defer { isSettling = wasSettling }
        let isShown = unsafe isReady && !wasSettling && window != nil && !contentView.bounds.isEmpty
        let isDue = isShown && (destination.place != nil || destination.request != nil || shownMatch != match)
        let placed = isDue && (destination.place.map(restore) ?? true)
        destination.place = placed ? nil : destination.place
        let scroll = placed ? destination.request.take() : nil
        let shown = placed && exchange(&shownMatch, with: match) != match ? match : nil
        let effects: [(@MainActor () -> Void)?] = [
            scroll.map { request in { @MainActor in self.scroll(to: request.target, motion: request.motion) } }, shown.map { range in { @MainActor in self.show(range) } }
        ]
        effects.compacted().forEach { $0() }
    }

    func scroll(to target: EditorSession.ScrollTarget, motion: Motion.Timing) {
        func origin(at point: (_ visible: CGRect, _ bounds: CGRect, _ leading: CGFloat, _ trailing: CGFloat) -> CGPoint) -> CGPoint {
            layoutSubtreeIfNeeded()
            let (visible, bounds) = (contentView.bounds, textView.bounds)
            let trailing = max(bounds.minX, bounds.maxX - visible.width)
            let edges = isRightToLeft ? (leading: trailing, trailing: bounds.minX) : (leading: bounds.minX, trailing: trailing)
            return point(visible, bounds, edges.leading, edges.trailing)
        }
        switch target {
        case .selection:
            layoutSubtreeIfNeeded()
            show(textView.selectedRange())
        case .top: move(to: origin { visible, bounds, _, _ in CGPoint(x: visible.minX, y: bounds.minY) }, motion: motion)
        case .bottom:
            layOut(at: .max)
            move(to: origin { visible, bounds, _, _ in CGPoint(x: visible.minX, y: bounds.maxY - visible.height) }, motion: motion)
        case .leading: move(to: origin { visible, _, leading, _ in CGPoint(x: leading, y: visible.minY) }, motion: motion)
        case .trailing: move(to: origin { visible, _, _, trailing in CGPoint(x: trailing, y: visible.minY) }, motion: motion)
        case .point(let point):
            layoutSubtreeIfNeeded()
            move(to: point, motion: motion)
        case .rect(let rect):
            move(
                to: origin { visible, _, _, _ in
                    CGPoint(
                        x: rect.minX < visible.minX ? rect.minX : max(visible.minX, rect.maxX - visible.width), y: rect.minY < visible.minY ? rect.minY : max(visible.minY, rect.maxY - visible.height))
                }, motion: motion)
        }
    }

    private func constrained(_ origin: CGPoint) -> CGPoint { contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size)).origin }

    private func restore(_ place: EditorSession.ScrollPosition) -> Bool {
        layoutSubtreeIfNeeded()
        let origin: CGPoint? =
            switch place {
            case .top: CGPoint(x: textView.frame.minX, y: textView.frame.minY - contentInsets.top)
            case .fragment(let offset, let distance, let x): layOut(at: offset).map { frame in CGPoint(x: x, y: frame.minY + textView.textContainerOrigin.y - distance) }
            }
        switch origin {
        case let origin?:
            contentView.scroll(to: constrained(origin))
            reflectScrolledClipView(contentView)
            return true
        case nil: return false
        }
    }

    private func show(_ range: NSRange) {
        layOut(at: range.location)
        textView.scrollRangeToVisible(range)
        switch range.length {
        case 0: return
        default: textView.showFindIndicator(for: range)
        }
    }

    @discardableResult private func layOut(at offset: Int) -> CGRect? {
        textView.textLayoutManager.flatMap { manager in
            let place = min(max(0, offset), manager.offset(of: manager.documentRange.endLocation))
            return manager.location(at: place).flatMap { location in
                _ = manager.textViewportLayoutController.relocateViewport(to: location)
                return manager.textLayoutFragment(for: location)?.layoutFragmentFrame
            }
        }
    }

    private func move(to point: CGPoint, motion timing: Motion.Timing) {
        let origin = constrained(point)
        switch motion.scale.animation(timing, policy: motion.policy, fallback: .cut) {
        case let animation?: NSAnimationContext.animate(animation) { contentView.animator().setBoundsOrigin(origin) }
        case nil:
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                contentView.animator().setBoundsOrigin(origin)
            }
        }
    }
}

final class EditorTextView: NSTextView {
    struct Mark: Equatable {
        let range: NSRange
        let color: NSColor

        @MainActor func draw(in view: EditorTextView, clippedTo rect: NSRect) {
            let origin = view.textContainerOrigin
            let pixel = view.convertFromBacking(CGSize(width: 1, height: 1)).width
            color.setFill()
            let segments = view.textLayoutManager.flatMap { manager in manager.textRange(range.lowerBound..<range.upperBound) }
            switch segments {
            case let segments?:
                view.textLayoutManager?.enumerateTextSegments(in: segments, type: .selection, options: .rangeNotRequired) { _, frame, _, _ in
                    NSRect(x: frame.minX + origin.x, y: frame.minY + origin.y, width: max(pixel, frame.width), height: frame.height).intersection(rect).fill()
                    return true
                }
            case nil: return
            }
        }
    }

    struct Placement: Equatable {
        let session: EditorSession
        let version: EditorDocumentVersion
        let range: NSRange
        let selections: [EditorSession.Selection]

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.session === rhs.session && lhs.version == rhs.version && lhs.range == rhs.range && lhs.selections == rhs.selections }
    }

    struct PasteboardReader {
        let type: NSPasteboard.PasteboardType
        var isLast = false
        var otherwise: NSPasteboard.PasteboardType?
        let read: @MainActor (_ board: NSPasteboard, _ insert: (String) -> Bool) -> Bool?
    }

    private static let assistances: [TextAssistance.Feature: ReferenceWritableKeyPath<NSTextView, Bool>] = [
        .spellingCorrection: \.isAutomaticSpellingCorrectionEnabled, .textReplacement: \.isAutomaticTextReplacementEnabled, .smartQuotes: \.isAutomaticQuoteSubstitutionEnabled,
        .smartDashes: \.isAutomaticDashSubstitutionEnabled, .spelling: \.isContinuousSpellCheckingEnabled, .grammar: \.isGrammarCheckingEnabled, .completion: \.isAutomaticTextCompletionEnabled,
        .smartInsertDelete: \.smartInsertDeleteEnabled, .links: \.isAutomaticLinkDetectionEnabled, .data: \.isAutomaticDataDetectionEnabled
    ]

    weak var controller: EditorTextController? { didSet { updateToolTip() } }
    private var removeTooltip: (@MainActor () -> Void)?
    weak var documentUndoManager: UndoManager?
    @Invalidating(.display) var currentLineColor: NSColor? = nil
    @Invalidating(.display) var findMark: Mark? = nil
    @Invalidating(.display) var prompt: String? = nil
    @Invalidating(.display) var isBlank = true
    var promptColor = NSColor.placeholderTextColor
    var completionTriggers: Set<Character> = []

    private var registeredTypes: [NSPasteboard.PasteboardType] = [] { didSet { updateDragTypeRegistration() } }
    var readers: [PasteboardReader] = [] { didSet { assign(readers.map(\.type), to: \.registeredTypes) } }

    var writers: [NSPasteboard.PasteboardType: @MainActor (String) -> String?] = [:]
    var assistsInPlace = true { didSet { settleAssistance() } }
    var isRewriting = false
    private(set) var isFocused = false
    private(set) var actionName: LocalizedStringResource?
    private var stated: TextAssistance?
    private var assistance = TextAssistance.source
    private var isNested = false
    private var isCompleting = false

    var holdsInput: Bool { isNested || isCompleting || hasMarkedText() || isRewriting && showsRewrite }

    override var undoManager: UndoManager? { holdsInput ? nil : documentUndoManager ?? super.undoManager }

    private var showsRewrite: Bool {
        switch writingToolsCoordinator?.state {
        case .interactiveResting, .interactiveStreaming: true
        case .inactive, .noninteractive, nil: false
        @unknown default: false
        }
    }

    // --- [RENDERING]

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        updateToolTip()
    }

    private func updateToolTip() {
        removeTooltip?()
        removeTooltip = controller.map { owner in
            let tag = unsafe addToolTip(bounds, owner: owner, userData: nil)
            return { [weak self] in self?.removeToolTip(tag) }
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let origin = textContainerOrigin
        let line = currentLineColor.flatMap { color in
            textLayoutManager.flatMap { manager in manager.location(at: selectedRange().location).flatMap { caret in manager.textLayoutFragment(for: caret) } }.map { fragment in
                (color: color, frame: fragment.layoutFragmentFrame)
            }
        }
        line?.color.setFill()
        line.map { line in NSRect(x: rect.minX, y: line.frame.minY + origin.y, width: rect.width, height: line.frame.height).intersection(rect) }?.fill()
        findMark?.draw(in: self, clippedTo: rect)
        let inset = origin.x + (unsafe textContainer?.lineFragmentPadding ?? 0)
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: promptColor, .paragraphStyle: defaultParagraphStyle ?? .default]
        let placeholder = isBlank ? prompt : nil
        (placeholder as NSString?)?.draw(in: NSRect(x: inset, y: origin.y, width: max(0, bounds.width - 2 * inset), height: bounds.height), withAttributes: attributes)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.viewportDidChange()
    }

    override func textViewportLayoutController(_ viewport: NSTextViewportLayoutController, configureRenderingSurfaceFor fragment: NSTextLayoutFragment) {
        controller?.refreshInk(in: fragment.rangeInElement)
        super.textViewportLayoutController(viewport, configureRenderingSurfaceFor: fragment)
    }

    override func textViewportLayoutControllerDidLayout(_ viewport: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(viewport)
        controller?.viewportDidChange()
    }

    // --- [ASSISTANCE]

    func assist(_ next: TextAssistance, keepsChoice: Bool = true) {
        assistance = keepsChoice && stated == next ? assistance : next
        stated = next
        settleAssistance()
        writingToolsBehavior = assistance.writingTools
        allowedWritingToolsResultOptions = assistance.rewritesAsPlainText ? .plainText : []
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

    private func settleAssistance() {
        let active = assistsInPlace ? assistance : .source
        let view: NSTextView = self
        Self.assistances.forEach { feature, path in view.assign(active.features.contains(feature), to: path) }
        inlinePredictionType = active.features.contains(.completion) ? .default : .no
        mathExpressionCompletionType = inlinePredictionType
    }

    private func choosing(_ toggle: () -> Void) {
        let assistedInPlace = assistsInPlace
        assistsInPlace = true
        toggle()
        var chosen = assistance
        chosen.features = Set(Self.assistances.compactMap { feature, path in self[keyPath: path] ? feature : nil })
        assistance = controller?.accept(chosen) ?? chosen
        assistsInPlace = assistedInPlace
    }

    // --- [SELECTION]

    var selections: [EditorSession.Selection] {
        textLayoutManager.map { manager in
            manager.textSelections.lazy.filter { selection in !selection.isTransient }.map { selection in
                let ranges = selection.textRanges.map { range in NSRange(manager.offset(of: range.location)..<manager.offset(of: range.endLocation)) }
                return EditorSession.Selection(
                    ranges: ranges, affinity: selection.affinity, granularity: selection.granularity, isLogical: selection.isLogical, anchorPositionOffset: selection.anchorPositionOffset,
                    secondary: selection.secondarySelectionLocation.map(manager.offset))
            }
        } ?? [.init(ranges: selectedRanges.map(\.rangeValue), affinity: selectionAffinity == .upstream ? .upstream : .downstream)]
    }

    private var hasMultipleSelections: Bool { textLayoutManager?.textSelections.lazy.filter { selection in !selection.isTransient }.dropFirst().first != nil }

    @discardableResult func install(_ next: [EditorSession.Selection]) -> Bool {
        switch (next.first, textLayoutManager) {
        case (nil, _): return false
        case _ where next == selections: return false
        case (let main?, nil): select(main)
        case (.some, let manager?):
            manager.textSelections = next.compactMap { selection in
                let ranges = selection.ranges.compactMap { range in manager.textRange(range.lowerBound..<range.upperBound) }
                return ranges.first.map { _ in
                    let native = NSTextSelection(ranges, affinity: selection.affinity, granularity: selection.granularity)
                    native.typingAttributes = typingAttributes
                    native.isLogical = selection.isLogical
                    native.anchorPositionOffset = selection.anchorPositionOffset
                    native.secondarySelectionLocation = selection.secondary.flatMap(manager.location(at:))
                    return native
                }
            }
            needsDisplay = true
        }
        return true
    }

    private func select(_ selection: EditorSession.Selection) {
        setSelectedRanges(selection.ranges.map { range in NSValue(range: range) }, affinity: selection.affinity == .upstream ? .upstream : .downstream, stillSelecting: false)
    }

    private func atEachSelection(_ operation: () -> Void) {
        switch selections {
        case let groups where groups.count > 1:
            handleInput {
                let edited = groups.sorted { left, right in left.start > right.start }.map { selection in
                    let length = unsafe textStorage?.length ?? 0
                    select(selection)
                    install([selection])
                    operation()
                    return (locations: selections, change: (unsafe textStorage?.length ?? 0) - length)
                }
                let shifts = edited.reversed().reductions(0) { offset, group in offset + group.change }
                install(zip(edited.reversed(), shifts).flatMap { group, shift in group.locations.map { location in location.shifted(by: shift) } })
            }
        default: operation()
        }
    }

    // --- [INPUT]

    func endInput() {
        isRewriting = false
        isCompleting = false
        writingToolsCoordinator?.stopWritingTools()
        unmarkText()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handleInput { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { handleInput { super.unmarkText() } }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let replacesSelection = replacementRange.location == NSNotFound && !hasMarkedText()
        handleInput { replacesSelection ? atEachSelection { replaceSelection(with: string) } : super.insertText(string, replacementRange: replacementRange) }
        let typed = (string as? String)?.last
        completionTriggers.lazy.filter { $0 == typed && self.actionName == nil }.forEach { _ in complete(nil) }
    }

    func performAtEachSelection(_ command: Selector) -> Bool {
        switch command {
        case _ where !hasMultipleSelections: return false
        case #selector(NSResponder.cancelOperation(_:)): handleInput { install(Array(selections.prefix(1))) }
        default: atEachSelection { doCommand(by: command) }
        }
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        isFocused = accepted || isFocused
        controller?.focusDidChange()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        (isFocused, isCompleting) = (isFocused && !accepted, isCompleting && !accepted)
        controller?.inputDidChange()
        controller?.focusDidChange()
        return accepted
    }

    override func mouseDown(with event: NSEvent) {
        let follow = event.modifierFlags.contains(.command) ? controller?.link(at: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))) : nil
        let forward: @MainActor () -> Void = { super.mouseDown(with: event) }
        (follow ?? forward)()
    }

    override func keyDown(with event: NSEvent) {
        switch controller {
        case let controller? where controller.receive(event): return
        case .some, nil: super.keyDown(with: event)
        }
    }

    private func handleInput(_ operation: () -> Void) {
        let wasNested = exchange(&isNested, with: true)
        operation()
        isNested = wasNested
        controller?.inputDidChange()
    }

    private func replaceSelection(with string: Any) {
        let ranges = selectedRanges.map(\.rangeValue)
        ranges.dropFirst().reversed().forEach { range in
            super.insertText("", replacementRange: range)
            setSelectedRange(ranges[0])
        }
        super.insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    // --- [PASTEBOARD]

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { ordered(around: super.readablePasteboardTypes) }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { ordered(around: super.acceptableDragTypes) }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { super.writablePasteboardTypes + writers.keys }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        switch (readers.first { reader in reader.type == type }, controller?.placement) {
        case (nil, _): readText(from: board, type: type)
        case (.some, nil): false
        case (let reader?, let place?):
            reader.read(board) { text in insert(text, at: place) } ?? reader.otherwise.map { type in controller?.placement == place && readText(from: board, type: type) } ?? false
        }
    }

    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        func selected() -> String {
            let source = string as NSString
            let ranges = EditorSession.Position(selections: selections).ranges
            return ranges.filter { range in range.length > 0 }.map(source.substring).joined(separator: "\n")
        }
        let written = type == .string && hasMultipleSelections ? selected() : writers[type]?(selected())
        return written.map { text in board.setString(text, forType: type) } ?? super.writeSelection(to: board, type: type)
    }

    override func paste(_ sender: Any?) { naming(.paste) { super.paste(sender) } }
    override func pasteAsPlainText(_ sender: Any?) { naming(.paste) { super.pasteAsPlainText(sender) } }

    override func cut(_ sender: Any?) {
        naming(.cut) {
            super.copy(sender)
            atEachSelection { super.delete(sender) }
        }
    }

    override func delete(_ sender: Any?) { naming(.delete) { atEachSelection { super.delete(sender) } } }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { naming(.drop) { super.performDragOperation(sender) } }

    private func ordered(around types: [NSPasteboard.PasteboardType]) -> [NSPasteboard.PasteboardType] {
        let own = readers.map(\.type)
        return readers.filter { reader in !reader.isLast }.map(\.type) + types.filter { type in !own.contains(type) } + readers.filter(\.isLast).map(\.type)
    }

    private func insert(_ text: String, at place: Placement) -> Bool {
        let range = controller?.placement == place ? (!hasMultipleSelections && selectedRanges.count == 1 ? place.range : NSRange(location: NSNotFound, length: 0)) : nil
        return range.map { range in
            insertText(text, replacementRange: range)
            return true
        } ?? false
    }

    private func readText(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let text = hasMultipleSelections && type == .string ? board.string(forType: type) : nil
        return text.map { text in
            insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        } ?? super.readSelection(from: board, type: type)
    }

    private func naming<Result>(_ name: LocalizedStringResource, _ edit: () -> Result) -> Result {
        let previous = exchange(&actionName, with: name)
        defer { actionName = previous }
        return edit()
    }

    // --- [COMPLETION]

    override var rangeForUserCompletion: NSRange {
        let (caret, text) = (selectedRange().location, string as NSString)
        let gap = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: NSRange(0..<min(caret, text.length)))
        let word = NSRange((gap.location == NSNotFound ? 0 : gap.upperBound)..<min(caret, text.length))
        return text.substring(with: word).first.map(completionTriggers.contains) == true ? word : super.rangeForUserCompletion
    }

    override func insertCompletion(_ word: String, forPartialWordRange range: NSRange, movement: Int, isFinal: Bool) {
        isCompleting = !isFinal
        handleInput { super.insertCompletion(word, forPartialWordRange: range, movement: movement, isFinal: isFinal) }
    }

    // --- [FINDING]

    override func performTextFinderAction(_ sender: Any?) {
        let native: @MainActor () -> Void = { super.performTextFinderAction(sender) }
        (usesFindBar ? native : finding(sender))?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(NSResponder.performTextFinderAction(_:)) && !usesFindBar ? finding(item) != nil : super.validateUserInterfaceItem(item)
    }

    private func finding(_ item: Any?) -> (@MainActor () -> Void)? {
        (item as? any NSValidatedUserInterfaceItem).flatMap { item in NSTextFinder.Action(rawValue: item.tag) }.flatMap { action in controller?.finding(action) }
    }

    // --- [ACCESSIBILITY]

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { (super.accessibilityCustomActions() ?? []) + (controller?.offeredActions ?? []) }

    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] { super.accessibilityCustomRotors() + (controller?.offeredRotors ?? []) }

    override func accessibilityFrame() -> NSRect {
        let whole = super.accessibilityFrame()
        let shown = unsafe window.map { window in whole.intersection(window.convertToScreen(convert(visibleRect, to: nil))) } ?? whole
        return shown.isNull ? whole : shown
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSTextLayoutManager {
    func fragments(in rows: ClosedRange<CGFloat>) -> [NSTextLayoutFragment] {
        let first = textLayoutFragment(for: CGPoint(x: 0, y: max(0, rows.lowerBound)))?.rangeInElement.location ?? textViewportLayoutController.viewportRange?.location
        return first.map { first in
            var fragments: [NSTextLayoutFragment] = []
            enumerateTextLayoutFragments(from: first, options: [.ensuresExtraLineFragment]) { fragment in
                let frame = fragment.layoutFragmentFrame
                fragments += frame.maxY >= rows.lowerBound && frame.minY <= rows.upperBound ? [fragment] : []
                return frame.minY <= rows.upperBound
            }
            return fragments
        } ?? []
    }

    func offset(of location: any NSTextLocation) -> Int { offset(from: documentRange.location, to: location) }

    func location(at offset: Int) -> (any NSTextLocation)? { location(documentRange.location, offsetBy: offset) }

    func textRange(_ range: Range<Int>) -> NSTextRange? {
        location(at: range.lowerBound).flatMap { lower in location(lower, offsetBy: range.count).flatMap { upper in NSTextRange(location: lower, end: upper) } }
    }
}
