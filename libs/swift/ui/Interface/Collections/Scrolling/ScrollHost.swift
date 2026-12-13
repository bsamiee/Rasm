public import AppKit
internal import Color
internal import CoreGraphics
internal import Observation
public import Foundation
public import SwiftUI
internal import Pointer
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum ScrollTargetOffset: Equatable, Sendable {
    case top
    case bottom
    case leading
    case trailing
    case point(CGPoint)
    case rect(CGRect)
}

// --- [MODELS] --------------------------------------------------------------------------

public enum ScrollHostLayout: Sendable {
    public static func clampedBoundsRect(_ proposed: CGRect, documentSize: CGSize, elasticity: ScrollElasticity) -> CGRect {
        let maxX = max(0, documentSize.width - proposed.width)
        let maxY = max(0, documentSize.height - proposed.height)
        let origin = CGPoint(x: min(max(proposed.origin.x, 0), maxX), y: min(max(proposed.origin.y, 0), maxY))
        return elasticity == .clamped ? CGRect(origin: origin, size: proposed.size) : proposed
    }

    public static func fittedHeight(contentHeight: CGFloat, maximumHeight: CGFloat?, verticalInsets: CGFloat = 0) -> CGFloat {
        let natural = max(0, contentHeight.isFinite ? contentHeight : 0) + max(0, verticalInsets.isFinite ? verticalInsets : 0)
        return maximumHeight.flatMap { height in height.isFinite ? min(natural, max(0, height)) : nil } ?? natural
    }

    public static func effectiveVerticalScrollerSide(edge: ScrollerEdge, layoutDirection: NSUserInterfaceLayoutDirection) -> HorizontalEdge {
        switch (edge, layoutDirection) {
        case (.automatic, .leftToRight), (.opposite, .rightToLeft): .trailing
        case (.automatic, .rightToLeft), (.opposite, .leftToRight): .leading
        @unknown default: .trailing
        }
    }

    public static func clipFrame(
        in bounds: CGRect, insets: NSEdgeInsets, scrollerWidth: CGFloat, scrollerChrome: ScrollerChrome, scrollerEdge: ScrollerEdge, layoutDirection: NSUserInterfaceLayoutDirection,
        hasVerticalScroller: Bool, hasHorizontalScroller: Bool, indicatorInsets: NSEdgeInsets, scrollerStyle: NSScroller.Style = .legacy
    ) -> (clipFrame: CGRect, verticalScrollerFrame: CGRect?, horizontalScrollerFrame: CGRect?) {
        let contentBox = CGRect(
            x: bounds.minX + insets.left, y: bounds.minY + insets.top, width: max(0, bounds.width - insets.left - insets.right), height: max(0, bounds.height - insets.top - insets.bottom))
        let reservesSlot = scrollerChrome == .system && scrollerStyle == .legacy
        let reservedWidth = hasVerticalScroller && reservesSlot ? scrollerWidth : 0
        let reservedHeight = hasHorizontalScroller && reservesSlot ? scrollerWidth : 0
        let side = effectiveVerticalScrollerSide(edge: scrollerEdge, layoutDirection: layoutDirection)

        let clipOriginX = side == .leading ? contentBox.minX + reservedWidth : contentBox.minX
        let clipFrame = CGRect(x: clipOriginX, y: contentBox.minY, width: max(0, contentBox.width - reservedWidth), height: max(0, contentBox.height - reservedHeight))

        let verticalFrame: CGRect? =
            hasVerticalScroller && scrollerChrome != .hidden && scrollerWidth > 0
            ? CGRect(
                x: side == .leading ? contentBox.minX + indicatorInsets.left : contentBox.maxX - scrollerWidth - indicatorInsets.right, y: contentBox.minY + indicatorInsets.top, width: scrollerWidth,
                height: max(0, contentBox.height - reservedHeight - indicatorInsets.top - indicatorInsets.bottom)) : nil

        let horizontalFrame: CGRect? =
            hasHorizontalScroller && scrollerChrome != .hidden && scrollerWidth > 0
            ? CGRect(
                x: clipFrame.minX + indicatorInsets.left, y: contentBox.maxY - scrollerWidth - indicatorInsets.bottom, width: max(0, clipFrame.width - indicatorInsets.left - indicatorInsets.right),
                height: scrollerWidth) : nil

        return (clipFrame, verticalFrame, horizontalFrame)
    }

    public static func normalizedAnchor(origin: CGPoint, contentSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let scrollableX = max(0, contentSize.width - viewportSize.width)
        let scrollableY = max(0, contentSize.height - viewportSize.height)
        return CGPoint(x: scrollableX > 0 ? min(max(origin.x / scrollableX, 0), 1) : 0, y: scrollableY > 0 ? min(max(origin.y / scrollableY, 0), 1) : 0)
    }

    public static func restoredOrigin(anchor: CGPoint, contentSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let scrollableX = max(0, contentSize.width - viewportSize.width)
        let scrollableY = max(0, contentSize.height - viewportSize.height)
        return CGPoint(x: scrollableX * min(max(anchor.x, 0), 1), y: scrollableY * min(max(anchor.y, 0), 1))
    }
}

public struct ScrollPrefetchState<Generation: Equatable & Sendable, Cursor: Hashable & Sendable>: Equatable, Sendable {
    // --- [TYPES]

    public struct Request: Equatable, Sendable {
        public let attachment: UInt
        public let generation: Generation
        public let cursor: Cursor

        public init(attachment: UInt, generation: Generation, cursor: Cursor) {
            self.attachment = attachment
            self.generation = generation
            self.cursor = cursor
        }
    }

    // --- [STATE]

    public private(set) var attachment: UInt = 0
    public private(set) var nearEdges: Set<Edge> = []
    public private(set) var activeRequest: Request?
    public private(set) var completedGeneration: Generation?
    public private(set) var completedCursors: Set<Cursor> = []

    public init() {}

    public var isNear: Bool { !nearEdges.isEmpty }

    // --- [TRANSITIONS]

    public mutating func setNear(_ near: Bool, edge: Edge, attachment: UInt) {
        let updated = near ? nearEdges.union([edge]) : nearEdges.subtracting([edge])
        setNearEdges(updated, attachment: attachment)
    }

    public mutating func setNearEdges(_ edges: Set<Edge>, attachment: UInt) {
        let current = self.attachment == attachment ? edges : nil
        current.map { nearEdges = $0 }
    }

    public func currentRequest(generation: Generation, cursor: Cursor?) -> Request? { cursor.map { Request(attachment: attachment, generation: generation, cursor: $0) } }

    public func candidate(generation: Generation, cursor: Cursor?, isLoading: Bool) -> Request? {
        currentRequest(generation: generation, cursor: cursor).flatMap { request in
            let eligible = isNear && !isLoading && (completedGeneration != generation || !completedCursors.contains(request.cursor))
            return request == activeRequest || eligible ? request : nil
        }
    }

    public mutating func canBegin(_ request: Request, current: Request?, isLoading: Bool) -> Bool {
        let completed = completedGeneration == request.generation && completedCursors.contains(request.cursor)
        switch (activeRequest, current) {
        case (nil, let current?) where current == request && request.attachment == attachment && isNear && !isLoading && !completed:
            completedCursors = completedGeneration == request.generation ? completedCursors : []
            completedGeneration = request.generation
            activeRequest = request
            return true
        default: return false
        }
    }

    public mutating func complete(_ request: Request, current: Request?, succeeded: Bool) -> Bool {
        let wasActive = activeRequest == request
        cancel(request)
        let matches = wasActive && current == request && request.attachment == attachment
        let completed = matches && succeeded ? request.cursor : nil
        completed.map { _ = completedCursors.insert($0) }
        return matches
    }

    public mutating func cancel(_ request: Request) { activeRequest = activeRequest == request ? nil : activeRequest }

    public mutating func invalidateOnDisappear() {
        attachment &+= 1
        nearEdges = []
        activeRequest = nil
        completedGeneration = nil
        completedCursors = []
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ScrollToken: Sendable {
    package struct Request: Sendable {
        package let target: ScrollTargetOffset
        fileprivate let motion: MotionScale.Token
    }

    private let request = Mutex<(generation: UInt64, request: Request?)>((0, nil))
    private let observers = Mutex<[UUID: @MainActor @Sendable () -> Void]>([:])

    public init() {}

    public var currentGeneration: UInt64 { request.withLock { pending in pending.generation } }

    public func scrollTo(_ target: ScrollTargetOffset, motion: MotionScale.Token = .instant) {
        request.withLock { pending in
            pending.generation &+= 1
            pending.request = Request(target: target, motion: motion)
        }
        let activeObservers = observers.withLock { entries in Array(entries.values) }
        (activeObservers.isEmpty ? nil : activeObservers).map { handlers in _ = Task { @MainActor in handlers.forEach { $0() } } }
    }

    package func consume(lastObserved: inout UInt64) -> Request? {
        request.withLock { pending in
            let request = pending.generation == lastObserved ? nil : pending.request
            lastObserved = pending.generation
            return request
        }
    }

    func addObserver(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID {
        let id = UUID()
        observers.withLock { entries in entries[id] = handler }
        return id
    }

    func removeObserver(_ id: UUID) { observers.withLock { entries in _ = entries.removeValue(forKey: id) } }
}

@MainActor public final class OverlayScroller: NSScroller {
    // --- [STATE]

    public var chrome: ScrollerChrome = .system {
        didSet {
            (chrome == oldValue ? nil : chrome).map { updated in
                isHidden = updated == .hidden
                needsDisplay = true
            }
        }
    }

    public var flashesOnHover = true
    public var palette: ScrollerPalette? { didSet { needsDisplay = needsDisplay || palette != oldValue } }

    public private(set) var isLiveScrolling = false { didSet { needsDisplay = needsDisplay || isLiveScrolling != oldValue } }
    var onKnobReleased: (@MainActor () -> Void)?
    private var isPointerHovered = false
    private var hoverArea: NSTrackingArea?

    public override static var isCompatibleWithOverlayScrollers: Bool { true }

    // --- [LIFECYCLE]

    isolated deinit { hoverArea.map(removeTrackingArea) }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hoverArea.take().map(removeTrackingArea)
        switch chrome {
        case .hidden: isPointerHovered = false
        case .system, .overlayNoSlot:
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }
    }

    // --- [EVENTS]

    public override func mouseEntered(with event: NSEvent) {
        isPointerHovered = true
        let flash = flashesOnHover && !isLiveScrolling
        (flash ? enclosingScrollView : nil)?.flashScrollers()
        needsDisplay = needsDisplay || flash
        super.mouseEntered(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        isPointerHovered = false
        needsDisplay = needsDisplay || (flashesOnHover && !isLiveScrolling)
        super.mouseExited(with: event)
    }

    public override func trackKnob(with event: NSEvent) {
        isLiveScrolling = true
        defer {
            isLiveScrolling = false
            onKnobReleased?()
        }
        super.trackKnob(with: event)
    }

    // --- [DRAWING]

    public override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        let style = enclosingScrollView?.scrollerStyle ?? .legacy
        let track = palette.flatMap { colors in NSColor(cgColor: colors.track.withAlpha(0.35).cgColor) }
        switch (chrome == .system && (style == .legacy || isPointerHovered || isLiveScrolling), track) {
        case (true, let fill?):
            fill.setFill()
            slotRect.fill()
            palette.flatMap { colors in NSColor(cgColor: colors.trackBorder.withAlpha(0.35).cgColor) }.map { border in
                border.setStroke()
                NSBezierPath(rect: slotRect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
        case (true, nil): super.drawKnobSlot(in: slotRect, highlight: flag)
        case (false, _): break
        }
    }

    public override func drawKnob() {
        let engaged = isPointerHovered || isLiveScrolling
        let inset = chrome == .overlayNoSlot ? 2.0 : 1.5
        let pill = rect(for: .knob).insetBy(dx: inset, dy: inset)
        let alpha: Double =
            switch (chrome, engaged) {
            case (.overlayNoSlot, false): 0.45
            case (.overlayNoSlot, true): 0.82
            case (.system, false): 0.6
            case (.system, true): 0.9
            case (.hidden, _): 0
            }
        let color = palette.flatMap { colors in NSColor(cgColor: (engaged ? colors.knobHover : colors.knob).withAlpha(alpha).cgColor) }
        switch (chrome, pill.isEmpty, color) {
        case (.hidden, _, _): break
        case (_, false, let fill?):
            let radius = min(pill.width, pill.height) / 2
            fill.setFill()
            NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius).fill()
        default: super.drawKnob()
        }
    }
}

@MainActor public final class InsetClipView: NSClipView {
    public var frameInsets = NSEdgeInsets() {
        didSet {
            let previous = (oldValue.top, oldValue.left, oldValue.bottom, oldValue.right)
            let current = (frameInsets.top, frameInsets.left, frameInsets.bottom, frameInsets.right)
            needsLayout = needsLayout || previous != current
        }
    }

    public var elasticity: ScrollElasticity = .automatic

    public override var isFlipped: Bool { true }

    public override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        let constrained = super.constrainBoundsRect(proposedBounds)
        return documentView.map { document in ScrollHostLayout.clampedBoundsRect(constrained, documentSize: document.frame.size, elasticity: elasticity) } ?? constrained
    }
}

@MainActor public final class NativeScrollView: NSScrollView {
    // --- [STATE]

    public var style: ScrollViewportStyle = .default {
        didSet {
            let changed = style == oldValue ? nil : style
            changed.map { _ in applyStyle() }
        }
    }

    public var scrollerPalette: ScrollerPalette? {
        didSet {
            overlayVerticalScroller.palette = scrollerPalette
            overlayHorizontalScroller.palette = scrollerPalette
        }
    }

    public var leadingAccessoryView: NSView? { didSet { replaceAccessory(oldValue, with: leadingAccessoryView) } }

    public var trailingAccessoryView: NSView? { didSet { replaceAccessory(oldValue, with: trailingAccessoryView) } }

    public var topAccessoryView: NSView? { didSet { replaceAccessory(oldValue, with: topAccessoryView) } }

    public var bottomAccessoryView: NSView? { didSet { replaceAccessory(oldValue, with: bottomAccessoryView) } }

    public var sizesDocumentToViewport = false
    fileprivate var documentHeight: (@MainActor (CGFloat) -> CGFloat?)?
    var scrollMotion: MotionScale? {
        didSet {
            switch scrollMotion {
            case nil: stopResidualMotion()
            case .some: break
            }
        }
    }
    public let insetClipView = InsetClipView()
    public let overlayVerticalScroller = OverlayScroller()
    public let overlayHorizontalScroller = OverlayScroller()

    var viewportSource: ScrollViewportSource? { didSet { viewportSource?.publish(scrollGeometry) } }

    private var refreshAction: RefreshAction?
    private var refreshTask: Task<Void, Never>?
    private var windowObservation: WindowObservation?
    private var observedScrollToken: (token: ScrollToken, id: UUID)?
    private var liveResizeAnchor: CGPoint?
    private var lastObservedTokenGeneration: UInt64 = 0
    private weak var pendingReveal: ScrollRevealAnchor.Anchor?
    private enum LayoutPass {
        case idle
        case tiling
    }

    private var layoutPass = LayoutPass.idle
    private enum WheelDestination {
        case viewport
        case responder(WheelResponder)
    }

    private final class WheelResponder {
        weak var value: NSResponder?
        init(_ responder: NSResponder) { value = responder }
    }

    private var wheelOwnership = WheelOwnership<WheelDestination>.idle
    private var pendingWheel: (event: NSEvent, fallback: WheelDestination)?

    public init(style: ScrollViewportStyle = .default) {
        self.style = style
        super.init(frame: .zero)
        configure()
    }

    @available(*, unavailable) public required init?(coder _: NSCoder) { nil }

    public override var isFlipped: Bool { true }

    public var scrollGeometry: ScrollGeometry? {
        documentView.map { document in
            let visible = document.convert(insetClipView.bounds, from: insetClipView)
            let bounds = document.bounds
            let offset = CGPoint(x: visible.minX - bounds.minX, y: document.isFlipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY)
            return ScrollGeometry(contentOffset: offset, contentSize: bounds.size, contentInsets: .init(), containerSize: visible.size)
        }
    }

    isolated deinit {
        refreshTask?.cancel()
        detachWindowObserver()
        detachScrollToken()
    }

    // --- [CONFIGURATION]

    private func configure() {
        contentView = insetClipView
        verticalScroller = overlayVerticalScroller
        horizontalScroller = overlayHorizontalScroller
        automaticallyAdjustsContentInsets = false
        drawsBackground = false
        borderType = .noBorder
        [overlayVerticalScroller, overlayHorizontalScroller].forEach { scroller in
            scroller.onKnobReleased = { [weak self] in
                self?.consumeToken(self?.observedScrollToken?.token)
                self?.pendingReveal?.schedule()
            }
        }
        applyStyle()
    }

    private func applyStyle() {
        hasVerticalScroller = style.axes.contains(.vertical)
        hasHorizontalScroller = style.axes.contains(.horizontal)
        scrollerStyle = style.preferredAppKitScrollerStyle()
        autohidesScrollers = style.scrollerChrome != .system
        verticalScrollElasticity = style.elasticity == .automatic && style.axes.contains(.vertical) ? .automatic : .none
        horizontalScrollElasticity = style.elasticity == .automatic && style.axes.contains(.horizontal) ? .automatic : .none
        insetClipView.elasticity = style.elasticity

        overlayVerticalScroller.chrome = style.scrollerChrome
        overlayHorizontalScroller.chrome = style.scrollerChrome
        overlayVerticalScroller.flashesOnHover = style.flashesLegacyScrollerOnHover
        overlayHorizontalScroller.flashesOnHover = style.flashesLegacyScrollerOnHover

        let activeInsets = accessoryInsets()
        insetClipView.frameInsets = activeInsets
        invalidateIntrinsicContentSize()
        needsLayout = true
        tile()
    }

    private func replaceAccessory(_ oldView: NSView?, with newView: NSView?) {
        let change = oldView === newView ? nil : (oldView, newView)
        change.map { previous, replacement in
            previous?.removeFromSuperview()
            replacement.map { addSubview($0) }
            insetClipView.frameInsets = accessoryInsets()
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    private func accessoryInsets() -> NSEdgeInsets {
        let leading = style.floatingAccessories.contains(.leadingGutter) ? (leadingAccessoryView?.fittingSize.width ?? 0) : 0
        let trailing = style.floatingAccessories.contains(.trailingMinimap) ? (trailingAccessoryView?.fittingSize.width ?? 0) : 0
        let (left, right) = userInterfaceLayoutDirection == .rightToLeft ? (trailing, leading) : (leading, trailing)
        let top = style.floatingAccessories.contains(.topHeader) ? (topAccessoryView?.fittingSize.height ?? 0) : 0
        let bottom = style.floatingAccessories.contains(.bottomFooter) ? (bottomAccessoryView?.fittingSize.height ?? 0) : 0
        return NSEdgeInsets(top: top, left: left, bottom: bottom, right: right)
    }

    // --- [LAYOUT]

    public override var intrinsicContentSize: NSSize { fittedSize(width: bounds.width) }

    fileprivate func fittedSize(width: CGFloat) -> NSSize {
        switch (style.sizing.fitsContent, documentView) {
        case (true, let document?):
            let insets = accessoryInsets()
            let slot = scrollerStyle == .legacy && style.scrollerChrome == .system && hasHorizontalScroller ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle) : 0
            let reserved = scrollerStyle == .legacy && style.scrollerChrome == .system && hasVerticalScroller ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle) : 0
            let contentWidth = width - insets.left - insets.right - reserved
            let fitted = contentWidth > 0 ? documentHeight?(contentWidth) : nil
            let height = ScrollHostLayout.fittedHeight(contentHeight: fitted ?? document.fittingSize.height, maximumHeight: style.sizing.maxHeight, verticalInsets: insets.top + insets.bottom + slot)
            return NSSize(width: NSView.noIntrinsicMetric, height: height)
        default: return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    }

    public override func tile() {
        switch layoutPass {
        case .tiling: break
        case .idle: layOutViewport()
        }
    }

    private func layOutViewport() {
        layoutPass = .tiling
        defer {
            layoutPass = .idle
            viewportSource?.publish(scrollGeometry)
            pendingReveal?.schedule()
        }

        let previousOrigin = insetClipView.bounds.origin
        super.tile()
        let insets = accessoryInsets()
        insetClipView.frameInsets = insets
        layoutAccessories(in: bounds, insets: insets)

        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let indicatorInsets = NSEdgeInsets(
            top: style.indicatorInsets.top, left: rtl ? style.indicatorInsets.trailing : style.indicatorInsets.leading, bottom: style.indicatorInsets.bottom,
            right: rtl ? style.indicatorInsets.leading : style.indicatorInsets.trailing)
        let baseLayout = ScrollHostLayout.clipFrame(
            in: bounds, insets: insets, scrollerWidth: scrollerWidth, scrollerChrome: style.scrollerChrome, scrollerEdge: style.scrollerEdge, layoutDirection: userInterfaceLayoutDirection,
            hasVerticalScroller: hasVerticalScroller, hasHorizontalScroller: hasHorizontalScroller, indicatorInsets: indicatorInsets, scrollerStyle: scrollerStyle)
        syncDocumentFrame(to: baseLayout.clipFrame.size)
        let docSize = documentView?.frame.size ?? .zero
        let needsVertical = hasVerticalScroller && style.scrollerChrome != .hidden && (!autohidesScrollers || docSize.height > baseLayout.clipFrame.height + 0.5)
        let needsHorizontal = hasHorizontalScroller && style.scrollerChrome != .hidden && (!autohidesScrollers || docSize.width > baseLayout.clipFrame.width + 0.5)
        let resolved =
            needsVertical == hasVerticalScroller && needsHorizontal == hasHorizontalScroller
            ? baseLayout
            : ScrollHostLayout.clipFrame(
                in: bounds, insets: insets, scrollerWidth: scrollerWidth, scrollerChrome: style.scrollerChrome, scrollerEdge: style.scrollerEdge, layoutDirection: userInterfaceLayoutDirection,
                hasVerticalScroller: needsVertical, hasHorizontalScroller: needsHorizontal, indicatorInsets: indicatorInsets, scrollerStyle: scrollerStyle)

        let resize = insetClipView.frame == resolved.clipFrame ? nil : resolved.clipFrame
        resize.map { insetClipView.frame = $0 }
        switch (liveResizeAnchor, documentView) {
        case (nil, .some):
            let restored = insetClipView.constrainBoundsRect(CGRect(origin: previousOrigin, size: resolved.clipFrame.size)).origin
            let adjusted = insetClipView.bounds.origin == restored ? nil : restored
            adjusted.map(insetClipView.scroll(to:))
        default: break
        }
        [(overlayVerticalScroller, resolved.verticalScrollerFrame), (overlayHorizontalScroller, resolved.horizontalScrollerFrame)].forEach { scroller, frame in
            frame.map { scroller.frame = $0 }
            scroller.isHidden = frame == nil
        }
        reflectScrolledClipView(insetClipView)
        consumeToken(observedScrollToken?.token)
    }

    public override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        let source = clipView === insetClipView && layoutPass == .idle ? viewportSource : nil
        source?.publish(scrollGeometry)
    }

    private func syncDocumentFrame(to clipSize: CGSize) {
        switch (sizesDocumentToViewport && (clipSize.width > 0 || clipSize.height > 0), documentView) {
        case (true, let document?):
            let wraps = documentHeight == nil && !style.axes.contains(.horizontal) && abs(document.frame.width - clipSize.width) > 0.5
            let proposal = wraps ? CGSize(width: max(0, clipSize.width), height: document.frame.height) : nil
            proposal.map(document.setFrameSize)
            let width = style.axes.contains(.horizontal) ? max(clipSize.width, document.fittingSize.width) : clipSize.width
            let height = style.axes.contains(.vertical) ? documentHeight?(width) ?? document.fittingSize.height : clipSize.height
            let frame = CGRect(origin: .zero, size: CGSize(width: max(0, width), height: max(0, height)))
            let resolved = document.frame == frame ? nil : frame
            resolved.map { document.frame = $0 }
        default: break
        }
    }

    private func layoutAccessories(in bounds: CGRect, insets: NSEdgeInsets) {
        let midHeight = max(0, bounds.height - insets.top - insets.bottom)
        let (left, right) = userInterfaceLayoutDirection == .rightToLeft ? (trailingAccessoryView, leadingAccessoryView) : (leadingAccessoryView, trailingAccessoryView)
        let placement: [(NSView?, CGRect)] = [
            (topAccessoryView, CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: insets.top)),
            (bottomAccessoryView, CGRect(x: bounds.minX, y: bounds.maxY - insets.bottom, width: bounds.width, height: insets.bottom)),
            (left, CGRect(x: bounds.minX, y: bounds.minY + insets.top, width: insets.left, height: midHeight)),
            (right, CGRect(x: bounds.maxX - insets.right, y: bounds.minY + insets.top, width: insets.right, height: midHeight))
        ]
        placement.forEach { item, frame in item.map { view in view.frame = frame } }
    }

    // --- [REFRESH]

    func setRefreshAction(_ action: RefreshAction?) {
        refreshAction = action
        switch (action, refreshController) {
        case (nil, _):
            refreshTask.take()?.cancel()
            refreshController?.endRefreshing()
            refreshController = nil
        case (.some, nil):
            let controller = NSRefreshController()
            controller.target = self
            controller.action = #selector(refresh(_:))
            refreshController = controller
        case (.some, .some): break
        }
    }

    @objc private func refresh(_ controller: NSRefreshController) {
        switch (refreshTask, refreshAction) {
        case (nil, let action?):
            refreshTask = Task { @MainActor [weak self, weak controller] in
                await action()
                switch (self, controller) {
                case let (owner?, controller?) where owner.refreshController === controller:
                    controller.endRefreshing()
                    owner.refreshTask = nil
                default: break
                }
            }
        default: break
        }
    }

    // --- [WINDOW_OBSERVER]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch (newWindow, unsafe window) {
        case (nil, .some): detachWindowObserver()
        case let (replacement?, previous?) where replacement !== previous: detachWindowObserver()
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachWindowObserver()
    }

    public override func viewDidHide() {
        clearWheel()
        super.viewDidHide()
    }

    private func attachWindowObserver() {
        detachWindowObserver()
        windowObservation = (unsafe window).map { window in
            WindowObservation(for: window) { [weak self, weak window] event, state in
                self?.handleWindowEvent(event)
                WindowInputInterruption.classify(event, state: state, window: window).map { _ in self?.clearWheel() }
            }
        }
    }

    private func handleWindowEvent(_ event: WindowEvent) {
        switch (style.preservesPositionOnLiveResize, event, documentView?.frame.size) {
        case (true, .liveResizeBegan, let docSize?):
            liveResizeAnchor = ScrollHostLayout.normalizedAnchor(origin: insetClipView.bounds.origin, contentSize: docSize, viewportSize: insetClipView.bounds.size)
        case (true, .resized, let docSize?), (true, .liveResizeEnded, let docSize?):
            let anchor = event == .liveResizeEnded ? liveResizeAnchor.take() : liveResizeAnchor
            anchor.map { value in
                insetClipView.scroll(to: ScrollHostLayout.restoredOrigin(anchor: value, contentSize: docSize, viewportSize: insetClipView.bounds.size))
                reflectScrolledClipView(insetClipView)
            }
        case (_, .liveResizeEnded, _): liveResizeAnchor = nil
        default: break
        }
    }

    private func detachWindowObserver() {
        windowObservation = nil
        liveResizeAnchor = nil
        clearWheel()
    }

    private func clearWheel() {
        wheelOwnership = .idle
        pendingWheel = nil
    }

    // --- [SCROLL_TOKEN_AND_WHEEL]

    public func attachToken(_ token: ScrollToken?) {
        switch (observedScrollToken?.token, token) {
        case (.some, nil): detachScrollToken()
        case (let previous, let token?) where previous !== token:
            detachScrollToken()
            let observerID = token.addObserver { [weak self, weak token] in
                switch (self, token) {
                case let (owner?, token?) where owner.observedScrollToken?.token === token: owner.consumeToken(token)
                default: break
                }
            }
            observedScrollToken = (token, observerID)
        default: break
        }
        consumeToken(token)
    }

    private func detachScrollToken() {
        observedScrollToken.take().map { entry in entry.token.removeObserver(entry.id) }
        lastObservedTokenGeneration = 0
    }

    public func consumeToken(_ token: ScrollToken?) {
        let viewportSize = insetClipView.bounds.size
        let available = viewportSize.width > 0 && viewportSize.height > 0 && !overlayVerticalScroller.isLiveScrolling && !overlayHorizontalScroller.isLiveScrolling
        switch (available, token, documentView) {
        case (true, let token?, let document?): token.consume(lastObserved: &lastObservedTokenGeneration).map { request in scroll(to: request, in: document, viewportSize: viewportSize) }
        default: break
        }
    }

    private func scroll(to request: ScrollToken.Request, in document: NSView, viewportSize: CGSize) {
        let previous = insetClipView.bounds.origin
        let limitX = max(0, document.frame.width - viewportSize.width)
        let limitY = max(0, document.frame.height - viewportSize.height)
        let leadingX = userInterfaceLayoutDirection == .rightToLeft ? limitX : 0
        let destination =
            switch request.target {
            case .top: CGPoint(x: previous.x, y: 0)
            case .bottom: CGPoint(x: previous.x, y: limitY)
            case .leading: CGPoint(x: leadingX, y: previous.y)
            case .trailing: CGPoint(x: limitX - leadingX, y: previous.y)
            case .point(let point): point
            case .rect(let rect): rect.origin
            }
        let x = style.axes.contains(.horizontal) && destination.x.isFinite ? min(max(destination.x, 0), limitX) : previous.x
        let y = style.axes.contains(.vertical) && destination.y.isFinite ? min(max(destination.y, 0), limitY) : previous.y
        insetClipView.scroll(to: CGPoint(x: x, y: y))
        reflectScrolledClipView(insetClipView)
        let actual = insetClipView.bounds.origin
        switch actual != previous ? scrollMotion?.spring(for: request.motion) : nil {
        case let spring?:
            document.wantsLayer = true
            document.layer.map { layer in
                ResidualScrollCurve.applyAdditiveFold(to: layer, delta: actual.x - previous.x, axis: .horizontal, spring: spring)
                ResidualScrollCurve.applyAdditiveFold(to: layer, delta: actual.y - previous.y, axis: .vertical, spring: spring)
            }
        case nil: stopResidualMotion()
        }
    }

    private func stopResidualMotion() { documentView?.layer.map { ResidualScrollCurve.removeAdditiveFolds(from: $0) } }

    fileprivate func reveal(_ region: CGRect, in source: NSView, for anchor: ScrollRevealAnchor.Anchor) -> Bool {
        let visible = insetClipView.bounds
        let target = insetClipView.convert(region, from: source)
        let available = !visible.isEmpty && !target.isEmpty && !overlayVerticalScroller.isLiveScrolling && !overlayHorizontalScroller.isLiveScrolling
        switch (available, documentView) {
        case (true, let document?) where source.isDescendant(of: document) && insetClipView.documentRect.intersects(target):
            let origin = CGPoint(
                x: style.axes.contains(.horizontal) ? target.midX - visible.width / 2 : visible.minX, y: style.axes.contains(.vertical) ? target.midY - visible.height / 2 : visible.minY)
            let destination = insetClipView.constrainBoundsRect(CGRect(origin: origin, size: visible.size)).origin
            stopResidualMotion()
            switch destination {
            case visible.origin: break
            default:
                insetClipView.scroll(to: destination)
                reflectScrolledClipView(insetClipView)
            }
            let revealed = insetClipView.bounds.intersects(target)
            pendingReveal = revealed ? nil : anchor
            return revealed
        default:
            pendingReveal = anchor
            return false
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        switch WheelEvent(event) {
        case let sample? where sample.timing.timestamp.isFinite && (style.forwardsUnhandledWheelEvents || wheelOwnership.owner != nil || pendingWheel != nil):
            let timing = sample.timing
            let pending: (event: NSEvent, fallback: WheelDestination)? =
                switch timing.stage {
                case .update where sample.hasMotion, .release, .cancel: pendingWheel.take()
                default: nil
                }
            let routed = wheelOwnership.routing(timing) { sample.hasMotion ? (canScroll(sample.delta) ? .viewport : pending?.fallback ?? wheelFallback()) : nil }
            wheelOwnership = routed.ownership
            switch timing.stage {
            case .begin where !sample.hasMotion:
                switch wheelFallback() {
                case .viewport:
                    pendingWheel = nil
                    dispatchWheel(event, to: .viewport)
                case let fallback: pendingWheel = (event, fallback)
                }
            case .update where pendingWheel != nil: break
            default:
                switch timing.stage {
                case .begin: pendingWheel = nil
                default: break
                }
                let recipient = routed.owner ?? pending?.fallback ?? wheelFallback()
                pending.map { dispatchWheel($0.event, to: recipient) }
                dispatchWheel(event, to: recipient)
            }
        default: dispatchWheel(event, to: .viewport)
        }
    }

    private func wheelFallback() -> WheelDestination {
        let responder = style.forwardsUnhandledWheelEvents ? (unsafe nextResponder) : nil
        return responder.map { .responder(WheelResponder($0)) } ?? .viewport
    }

    private func dispatchWheel(_ event: NSEvent, to destination: WheelDestination) {
        switch destination {
        case .responder(let responder): responder.value?.scrollWheel(with: event)
        case .viewport:
            stopResidualMotion()
            super.scrollWheel(with: event)
        }
    }

    private func canScroll(_ delta: CGVector) -> Bool {
        let visible = insetClipView.bounds
        let document = insetClipView.documentRect
        let halfPixel = 0.5 / ((unsafe window)?.backingScaleFactor ?? 1)
        let horizontal = delta.dx > 0 ? visible.minX - document.minX : document.maxX - visible.maxX
        let vertical = delta.dy > 0 ? visible.minY - document.minY : document.maxY - visible.maxY
        let horizontalIntent = delta.dx != 0 && (!usesPredominantAxisScrolling || abs(delta.dx) >= abs(delta.dy))
        let verticalIntent = delta.dy != 0 && (!usesPredominantAxisScrolling || abs(delta.dy) >= abs(delta.dx))
        return (style.axes.contains(.horizontal) && horizontalIntent && horizontal > halfPixel)
            || (style.axes.contains(.vertical) && verticalIntent && (vertical > halfPixel || delta.dy > 0 && refreshController != nil))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSScrollView {
    func scrollAtDragEdge(windowLocation: CGPoint, elapsed: TimeInterval) {
        let clip = contentView
        let visible = clip.bounds
        let point = clip.convert(windowLocation, from: nil)
        let document = clip.documentRect
        let duration = elapsed.isFinite ? min(max(elapsed, 0), 0.1) : 0
        let trackingRegion = visible.insetBy(dx: -visible.width / 4, dy: -visible.height / 4)
        let tracked = !document.isNull && !document.isInfinite && trackingRegion.contains(point) ? point : nil
        tracked.map { point in
            let origin = CGPoint(
                x: dragOrigin(at: point.x, visible: visible.minX...visible.maxX, available: document.minX...document.maxX, elapsed: duration),
                y: dragOrigin(at: point.y, visible: visible.minY...visible.maxY, available: document.minY...document.maxY, elapsed: duration))
            let adjustment = origin == visible.origin ? nil : origin
            adjustment.map { origin in
                clip.scroll(to: origin)
                reflectScrolledClipView(clip)
            }
        }
    }

    private func dragOrigin(at point: CGFloat, visible: ClosedRange<CGFloat>, available: ClosedRange<CGFloat>, elapsed: TimeInterval) -> CGFloat {
        let origin = visible.lowerBound
        let length = visible.upperBound - origin
        let band = min(44, length / 4)
        switch band {
        case let band where band > 0 && available.upperBound - available.lowerBound > length:
            let towardStart = min(max(1 - (point - origin) / band, 0), 1)
            let towardEnd = min(max(1 - (visible.upperBound - point) / band, 0), 1)
            let delta = (towardEnd * towardEnd - towardStart * towardStart) * 2 * length * elapsed
            return delta == 0 ? origin : min(max(origin + delta, available.lowerBound), available.upperBound - length)
        default: return origin
        }
    }
}

extension ScrollGeometry {
    public func isNear(_ edge: Edge, within screens: CGFloat, layoutDirection: LayoutDirection = .leftToRight) -> Bool {
        let visible = visibleRect
        let (remaining, axisLength): (CGFloat, CGFloat) =
            switch (edge, layoutDirection) {
            case (.top, _): (visible.minY, visible.height)
            case (.bottom, _): (contentSize.height - visible.maxY, visible.height)
            case (.leading, .leftToRight), (.trailing, .rightToLeft): (visible.minX, visible.width)
            case (.trailing, .leftToRight), (.leading, .rightToLeft): (contentSize.width - visible.maxX, visible.width)
            @unknown default: (.infinity, 0)
            }
        return axisLength > 0 && axisLength.isFinite && remaining.isFinite && screens.isFinite && remaining / axisLength <= max(0, screens)
    }
}

extension View {
    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?), toward edge: Edge = .bottom, within screens: CGFloat = 2, isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page, apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void
    ) -> some View { modifier(ScrollPrefetchModifier(next: next, edges: [edge], screens: screens, isLoading: isLoading, load: load, apply: apply)) }

    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?), toward edges: Set<Edge>, within screens: CGFloat = 2, isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page, apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void
    ) -> some View { modifier(ScrollPrefetchModifier(next: next, edges: edges, screens: screens, isLoading: isLoading, load: load, apply: apply)) }
}

@MainActor @Observable final class ScrollViewportSource {
    private(set) var geometry: ScrollGeometry?
    @ObservationIgnored var onChange: (@MainActor (ScrollGeometry) -> Void)?
    @ObservationIgnored private var pending: ScrollGeometry?
    @ObservationIgnored private var delivery: Task<Void, Never>?

    func publish(_ geometry: ScrollGeometry?) {
        pending = geometry
        switch delivery {
        case nil: delivery = Task { @MainActor [weak self] in self?.deliver() }
        case .some: break
        }
    }

    func detach() {
        delivery.take()?.cancel()
        pending = nil
        geometry = nil
        onChange = nil
    }

    private func deliver() {
        delivery = nil
        let next = pending.take()
        switch (next, geometry) {
        case (nil, nil): break
        case let (next?, previous?) where next == previous: break
        default:
            geometry = next
            next.map { onChange?($0) }
        }
    }
}

extension EnvironmentValues { @Entry var hostScrollViewport: ScrollViewportSource? }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ScrollRevealAnchor: NSViewRepresentable {
    let isPending: @MainActor () -> Bool
    let didReveal: @MainActor () -> Void

    func makeNSView(context _: Context) -> Anchor {
        let view = Anchor(frame: .zero)
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Anchor, context _: Context) {
        view.request = self
        view.schedule()
    }

    static func dismantleNSView(_ view: Anchor, coordinator _: Void) { view.request = nil }

    final class Anchor: NSView {
        // --- [STATE]

        var request: ScrollRevealAnchor?
        private var delivery: Task<Void, Never>?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        // --- [LAYOUT]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            schedule()
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            schedule()
        }

        override func layout() {
            super.layout()
            schedule()
        }

        // --- [REVEAL]

        func schedule() {
            switch (delivery, request, unsafe window) {
            case (nil, .some, .some):
                delivery = Task { @MainActor [weak self] in
                    guard let self else { return }
                    delivery = nil
                    guard let request, request.isPending(), (unsafe window) != nil, !isHiddenOrHasHiddenAncestor, !bounds.isEmpty, revealInViewport() else { return }
                    self.request = nil
                    request.didReveal()
                }
            default: break
            }
        }

        private func revealInViewport() -> Bool {
            let sources = sequence(first: self as NSView) { $0.enclosingScrollView }
            return sources.allSatisfy { source in
                guard let owner = source.enclosingScrollView, source === self || visibleRect.isEmpty else { return true }
                let region = source.convert(bounds, from: self).intersection(source.bounds)
                switch owner {
                case let native as NativeScrollView: return native.reveal(region, in: source, for: self)
                default:
                    _ = source.scrollToVisible(region)
                    let clip = owner.contentView
                    return clip.bounds.intersects(clip.convert(region, from: source))
                }
            } && !visibleRect.isEmpty
        }
    }
}

public struct ScrollHost<Content: View, LeadingGutter: View, TrailingAccessory: View, Header: View, Footer: View>: View {
    private let explicitStyle: ScrollViewportStyle?
    private let token: ScrollToken?
    private let onViewportChange: (@MainActor (ScrollGeometry) -> Void)?
    private let content: Content
    private let leadingGutter: LeadingGutter
    private let trailingAccessory: TrailingAccessory
    private let header: Header
    private let footer: Footer

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scrollViewportStyle) private var inheritedStyle
    @Environment(\.motionPolicy) private var motionPolicy

    public init(
        style: ScrollViewportStyle? = nil, token: ScrollToken? = nil, onViewportChange: (@MainActor (ScrollGeometry) -> Void)? = nil, @ContentBuilder content: () -> Content,
        @ContentBuilder leadingGutter: () -> LeadingGutter = { EmptyView() }, @ContentBuilder trailingAccessory: () -> TrailingAccessory = { EmptyView() },
        @ContentBuilder header: () -> Header = { EmptyView() }, @ContentBuilder footer: () -> Footer = { EmptyView() }
    ) {
        self.explicitStyle = style
        self.token = token
        self.onViewportChange = onViewportChange
        self.content = content()
        self.leadingGutter = leadingGutter()
        self.trailingAccessory = trailingAccessory()
        self.header = header()
        self.footer = footer()
    }

    public var body: some View {
        let style = explicitStyle ?? inheritedStyle
        let palette = ScrollerPalette(theme: theme, colorScheme: colorScheme, contrast: contrast)
        let vertical: Edge.Set = style.axes.contains(.vertical) ? .vertical : []
        let horizontal: Edge.Set = style.axes.contains(.horizontal) ? .horizontal : []
        return ScrollHostRepresentable(
            style: style, palette: palette, motion: motionPolicy.permitsSpatialMotion ? theme.motion : nil, token: token, onViewportChange: onViewportChange, content: content,
            leadingGutter: leadingGutter, trailingAccessory: trailingAccessory, header: header, footer: footer
        ).scrollEdgeEffectStyle(style.edgeFadeStyle?.swiftUIStyle, for: vertical.union(horizontal)).scrollEdgeEffectHidden(style.edgeFadeStyle == nil, for: vertical.union(horizontal))
    }
}

private struct ScrollHostedContent<Content: View>: View {
    let content: Content
    let environment: EnvironmentValues
    let viewport: ScrollViewportSource

    var body: some View { content.environment(\.hostScrollViewport, viewport).environment(\.self, environment) }
}

private struct ScrollHostRepresentable<Content: View, LeadingGutter: View, TrailingAccessory: View, Header: View, Footer: View>: NSViewRepresentable {
    let style: ScrollViewportStyle
    let palette: ScrollerPalette
    let motion: MotionScale?
    let token: ScrollToken?
    let onViewportChange: (@MainActor (ScrollGeometry) -> Void)?
    let content: Content
    let leadingGutter: LeadingGutter
    let trailingAccessory: TrailingAccessory
    let header: Header
    let footer: Footer

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context _: Context) -> NativeScrollView {
        let scrollView = NativeScrollView(style: style)
        scrollView.sizesDocumentToViewport = true
        return scrollView
    }

    func updateNSView(_ scrollView: NativeScrollView, context: Context) {
        let coordinator = context.coordinator
        let environment = context.environment
        let direction: NSUserInterfaceLayoutDirection = environment.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        coordinator.viewport.onChange = onViewportChange
        scrollView.viewportSource = coordinator.viewport
        scrollView.userInterfaceLayoutDirection = direction
        scrollView.scrollerPalette = palette
        scrollView.scrollMotion = motion
        scrollView.style = style
        let document = coordinator.updateDocument(content: content, environment: environment)
        scrollView.documentHeight = style.axes == .vertical ? coordinator.height(for:) : nil
        let replacement = scrollView.documentView === document ? nil : document
        replacement.map { scrollView.documentView = $0 }
        scrollView.leadingAccessoryView = coordinator.updateHost(&coordinator.leading, content: style.floatingAccessories.contains(.leadingGutter) ? leadingGutter : nil, environment: environment)
        scrollView.trailingAccessoryView = coordinator.updateHost(
            &coordinator.trailing, content: style.floatingAccessories.contains(.trailingMinimap) ? trailingAccessory : nil, environment: environment)
        scrollView.topAccessoryView = coordinator.updateHost(&coordinator.top, content: style.floatingAccessories.contains(.topHeader) ? header : nil, environment: environment)
        scrollView.bottomAccessoryView = coordinator.updateHost(&coordinator.bottom, content: style.floatingAccessories.contains(.bottomFooter) ? footer : nil, environment: environment)
        scrollView.setRefreshAction(environment.refresh)
        scrollView.invalidateIntrinsicContentSize()
        scrollView.tile()
        scrollView.attachToken(token)
    }

    static func dismantleNSView(_ scrollView: NativeScrollView, coordinator: Coordinator) {
        scrollView.attachToken(nil)
        scrollView.setRefreshAction(nil)
        scrollView.viewportSource = nil
        scrollView.documentHeight = nil
        coordinator.viewport.detach()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeScrollView, context _: Context) -> CGSize? {
        switch style.sizing {
        case .unbounded: return nil
        case .fitted:
            let width = max(0, proposal.width ?? nsView.documentView?.fittingSize.width ?? 0)
            return CGSize(width: width, height: nsView.fittedSize(width: width).height)
        }
    }

    @MainActor final class Coordinator {
        let viewport = ScrollViewportSource()
        private var document: NSHostingController<ScrollHostedContent<Content>>?
        var leading: NSHostingView<ScrollHostedContent<LeadingGutter>>?
        var trailing: NSHostingView<ScrollHostedContent<TrailingAccessory>>?
        var top: NSHostingView<ScrollHostedContent<Header>>?
        var bottom: NSHostingView<ScrollHostedContent<Footer>>?

        func updateDocument(content: Content, environment: EnvironmentValues) -> NSView {
            let root = ScrollHostedContent(content: content, environment: environment, viewport: viewport)
            switch document {
            case let existing?:
                existing.rootView = root
                return existing.view
            case nil:
                let created = NSHostingController(rootView: root)
                created.sizingOptions = [.intrinsicContentSize]
                document = created
                return created.view
            }
        }

        /// Measures at the viewport width, as an unconstrained `fittingSize` uses the ideal line count and clips rows that wrap at that width
        func height(for width: CGFloat) -> CGFloat? {
            guard width.isFinite, width > 0 else { return nil }
            return document?.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }

        func updateHost<V: View>(_ host: inout NSHostingView<ScrollHostedContent<V>>?, content: V?, environment: EnvironmentValues) -> NSView? {
            switch content {
            case nil: host = nil
            case let content?:
                let root = ScrollHostedContent(content: content, environment: environment, viewport: viewport)
                switch host {
                case let existing?: existing.rootView = root
                case nil:
                    let created = NSHostingView(rootView: root)
                    created.sizingOptions = [.intrinsicContentSize]
                    host = created
                }
            }
            return host
        }
    }
}

private struct ScrollPrefetchModifier<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>: ViewModifier {
    private struct ProximitySnapshot: Equatable, Sendable {
        let attachment: UInt
        let nearEdges: Set<Edge>
    }

    private enum Flight {
        case idle
        case loading(waiting: AsyncStream<Void>.Continuation?)
    }

    let next: @MainActor () -> (generation: Generation, cursor: Cursor?)
    let edges: Set<Edge>
    let screens: CGFloat
    let isLoading: @MainActor () -> Bool
    let load: @MainActor (Cursor) async throws(Failure) -> Page
    let apply: @MainActor (Cursor, Result<Page, Failure>) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.hostScrollViewport) private var viewport
    @State private var swiftUIProximity: ProximitySnapshot?
    @State private var state = ScrollPrefetchState<Generation, Cursor>()
    @State private var flight = Flight.idle

    private func prefetch(_ request: ScrollPrefetchState<Generation, Cursor>.Request) async {
        switch flight {
        case .loading(let waiting):
            let (completion, continuation) = AsyncStream<Void>.makeStream()
            flight = .loading(waiting: continuation)
            waiting?.finish()
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
        case .idle: break
        }

        let latest = next()
        let current = state.currentRequest(generation: latest.generation, cursor: latest.cursor)
        let admitted = !Task.isCancelled && state.canBegin(request, current: current, isLoading: isLoading()) ? request : nil
        switch admitted {
        case nil: break
        case let request?:
            flight = .loading(waiting: nil)
            defer {
                state.cancel(request)
                releaseFlight()
            }
            let result: Result<Page, Failure>
            do throws(Failure) { result = .success(try await load(request.cursor)) } catch { result = .failure(error) }
            let finished = next()
            let latest = state.currentRequest(generation: finished.generation, cursor: finished.cursor)
            let succeeded =
                switch result {
                case .success: true
                case .failure: false
                }
            let delivery = !Task.isCancelled && state.complete(request, current: latest, succeeded: succeeded) ? result : nil
            delivery.map { apply(request.cursor, $0) }
        }
    }

    private func releaseFlight() {
        switch flight {
        case .loading(let waiting):
            flight = .idle
            waiting?.finish()
        case .idle: break
        }
    }

    func body(content: Content) -> some View {
        let attachment = state.attachment
        let snapshot = next()
        let candidate = state.candidate(generation: snapshot.generation, cursor: snapshot.cursor, isLoading: isLoading())
        let measured = viewport?.geometry.map { geometry in ProximitySnapshot(attachment: attachment, nearEdges: Set(edges.filter { geometry.isNear($0, within: screens, layoutDirection: direction) }))
        }
        return content.onScrollGeometryChange(for: ProximitySnapshot.self) { geometry in
            let active = Set(edges.filter { edge in geometry.isNear(edge, within: screens, layoutDirection: direction) })
            return ProximitySnapshot(attachment: attachment, nearEdges: active)
        } action: { _, measured in
            swiftUIProximity = measured
            state.setNearEdges(measured.nearEdges, attachment: measured.attachment)
        }.onChange(of: measured, initial: true) { _, measured in
            switch (swiftUIProximity?.attachment == attachment, measured) {
            case (false, let measured?): state.setNearEdges(measured.nearEdges, attachment: measured.attachment)
            default: break
            }
        }.task(id: candidate) {
            switch (Task.isCancelled, candidate) {
            case (false, let request?): await prefetch(request)
            default: break
            }
        }.onDisappear {
            swiftUIProximity = nil
            state.invalidateOnDisappear()
            switch flight {
            case .loading(let waiting):
                flight = .loading(waiting: nil)
                waiting?.finish()
            case .idle: break
            }
        }
    }
}
