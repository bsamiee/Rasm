internal import AppKit
internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class EditorTextView: NSTextView {
    var onFragmentLayout: (@MainActor (NSTextRange) -> Void)?
    var onViewportLayout: (@MainActor () -> Void)?
    var currentLineColor: NSColor?
    var findInsertionPoint: (location: Int, color: NSColor)?
    var onInputBoundary: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onLineCommand: (@MainActor (CodeEditingCommand) -> Bool)?
    var openLink: (@MainActor (Int) -> Bool)?
    var findCommand: (@MainActor (NSTextFinder.Action) -> (@MainActor () -> Void)?)?
    weak var documentUndoManager: UndoManager?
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

    func assist(_ assistance: TextAssistance) {
        isAutomaticSpellingCorrectionEnabled = assistance.corrects
        isAutomaticTextReplacementEnabled = assistance.corrects
        isAutomaticQuoteSubstitutionEnabled = assistance.substitutes
        isAutomaticDashSubstitutionEnabled = assistance.substitutes
        isContinuousSpellCheckingEnabled = assistance.checksSpelling
        isGrammarCheckingEnabled = assistance.checksSpelling
        isAutomaticTextCompletionEnabled = assistance.completes
        inlinePredictionType = assistance.completes ? .default : .no
        mathExpressionCompletionType = inlinePredictionType
        smartInsertDeleteEnabled = assistance.spacesPastedWords
        isAutomaticLinkDetectionEnabled = assistance.detectsLinks
        isAutomaticDataDetectionEnabled = assistance.detectsLinks
        writingToolsBehavior = assistance.writingTools
        allowedWritingToolsResultOptions = assistance.rewritesAsPlainText ? .plainText : []
    }

    private func finding(_ item: Any?) -> (@MainActor () -> Void)? {
        (item as? any NSValidatedUserInterfaceItem).flatMap { item in NSTextFinder.Action(rawValue: item.tag) }.flatMap { action in findCommand?(action) }
    }

    override func performTextFinderAction(_ sender: Any?) {
        let command: (@MainActor () -> Void)? = usesFindBar ? { super.performTextFinderAction(sender) } : finding(sender)
        command?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(NSResponder.performTextFinderAction(_:)) && !usesFindBar ? finding(item) != nil : super.validateUserInterfaceItem(item)
    }

    override func accessibilityFrame() -> NSRect {
        let whole = super.accessibilityFrame()
        let shown = unsafe window.map { window in whole.intersection(window.convertToScreen(convert(visibleRect, to: nil))) } ?? whole
        return shown.isNull ? whole : shown
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(true)
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(false)
        return accepted
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handleInput { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { handleInput { super.unmarkText() } }

    override func insertText(_ string: Any, replacementRange: NSRange) { handleInput { super.insertText(string, replacementRange: replacementRange) } }

    private func handleInput(_ operation: () -> Void) {
        let wasHandlingInput = exchange(&isHandlingInput, with: true)
        operation()
        isHandlingInput = wasHandlingInput
        (wasHandlingInput ? nil : onInputBoundary)?()
    }

    override func mouseDown(with event: NSEvent) {
        let handler = event.modifierFlags.contains(.command) ? openLink : nil
        let opened =
            handler.flatMap { handle in
                textLayoutManager.flatMap { manager in
                    manager.textContentManager.map { content in
                        let origin = textContainerOrigin
                        let cursor = convert(event.locationInWindow, from: nil)
                        let point = CGPoint(x: cursor.x - origin.x, y: cursor.y - origin.y)
                        let start = content.documentRange.location
                        let hits = manager.textSelectionNavigation.textSelections(
                            interactingAt: point, inContainerAt: start, anchors: [], modifiers: [], selecting: false, bounds: visibleRect.offsetBy(dx: -origin.x, dy: -origin.y))
                        return hits.first?.textRanges.first.map { range in handle(content.offset(from: start, to: range.location)) } ?? false
                    }
                }
            } ?? false
        switch opened {
        case false: super.mouseDown(with: event)
        case true: ()
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let command: CodeEditingCommand? =
            switch modifiers == [.command, .control] ? event.specialKey : nil {
            case .upArrow: .moveLinesUp
            case .downArrow: .moveLinesDown
            case .leftArrow: .toggleFold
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
    private var restoreOrigin: CGPoint?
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

    var scrollOrigin: CGPoint { restoreOrigin ?? contentView.bounds.origin }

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

    // --- [SCROLLING]

    func restoreScroll(to origin: CGPoint?) {
        restoreOrigin = origin
        findTarget = nil
    }

    func cancelRestoration() { restoreOrigin = nil }

    func settle(find range: NSRange?) {
        let clip = contentView
        switch (unsafe window, clip.bounds.isEmpty || isSettling) {
        case (.some, false):
            isSettling = true
            defer { isSettling = false }
            switch restoreOrigin.take() {
            case let origin?:
                layoutSubtreeIfNeeded()
                let target = CGRect(origin: origin, size: clip.bounds.size)
                (origin == .zero ? nil : textView.textLayoutManager)?.ensureLayout(for: target)
                clip.scroll(to: clip.constrainBoundsRect(target).origin)
                reflectScrolledClipView(clip)
            case nil: break
            }
            let previous = exchange(&findTarget, with: range)
            (previous == range ? nil : range).map(show)
        default: break
        }
    }

    private func show(_ range: NSRange) {
        layOut(at: range.location)
        textView.scrollRangeToVisible(range)
        (range.length > 0 ? textView : nil)?.showFindIndicator(for: range)
    }

    private func layOut(at offset: Int) {
        let manager = textView.textLayoutManager
        let location = manager?.textContentManager.flatMap { content in content.location(content.documentRange.location, offsetBy: offset) }
        _ = location.flatMap { location in manager?.textViewportLayoutController.relocateViewport(to: location) }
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
            layOut(at: (textView.string as NSString).length)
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
