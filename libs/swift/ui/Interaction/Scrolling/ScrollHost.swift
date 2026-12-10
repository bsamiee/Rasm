public import AppKit
internal import Appearance
import CoreGraphics
public import Foundation
public import SwiftUI
private import Synchronization
internal import Windowing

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
    public static func clampedBoundsRect(
        _ proposed: CGRect,
        documentSize: CGSize,
        elasticity: ScrollElasticity,
    ) -> CGRect {
        guard elasticity == .clamped else { return proposed }
        let maxX = max(0, documentSize.width - proposed.width)
        let maxY = max(0, documentSize.height - proposed.height)
        return CGRect(
            x: min(max(proposed.origin.x, 0), maxX),
            y: min(max(proposed.origin.y, 0), maxY),
            width: proposed.width,
            height: proposed.height,
        )
    }

    public static func fittedHeight(
        contentHeight: CGFloat,
        maximumHeight: CGFloat?,
        verticalInsets: CGFloat = 0,
    ) -> CGFloat {
        let natural = max(0, contentHeight.isFinite ? contentHeight : 0) + max(0, verticalInsets.isFinite ? verticalInsets : 0)
        guard let maximumHeight, maximumHeight.isFinite else { return natural }
        return min(natural, max(0, maximumHeight))
    }

    public static func effectiveVerticalScrollerSide(
        edge: ScrollerEdge,
        layoutDirection: NSUserInterfaceLayoutDirection,
    ) -> HorizontalEdge {
        switch (edge, layoutDirection) {
            case (.automatic, .leftToRight), (.opposite, .rightToLeft): .trailing
            case (.automatic, .rightToLeft), (.opposite, .leftToRight): .leading
            @unknown default: .trailing
        }
    }

    public static func clipFrame(
        in bounds: CGRect,
        insets: NSEdgeInsets,
        scrollerWidth: CGFloat,
        scrollerChrome: ScrollerChrome,
        scrollerEdge: ScrollerEdge,
        layoutDirection: NSUserInterfaceLayoutDirection,
        hasVerticalScroller: Bool,
        hasHorizontalScroller: Bool,
        indicatorInsets: NSEdgeInsets,
    ) -> (clipFrame: CGRect, verticalScrollerFrame: CGRect?, horizontalScrollerFrame: CGRect?) {
        let contentBox = CGRect(
            x: bounds.minX + insets.left,
            y: bounds.minY + insets.top,
            width: max(0, bounds.width - insets.left - insets.right),
            height: max(0, bounds.height - insets.top - insets.bottom),
        )
        let reservedWidth: CGFloat = hasVerticalScroller && scrollerChrome == .system ? scrollerWidth : 0
        let reservedHeight: CGFloat = hasHorizontalScroller && scrollerChrome == .system ? scrollerWidth : 0
        let side = effectiveVerticalScrollerSide(edge: scrollerEdge, layoutDirection: layoutDirection)

        let clipOriginX = side == .leading ? contentBox.minX + reservedWidth : contentBox.minX
        let clipFrame = CGRect(
            x: clipOriginX,
            y: contentBox.minY,
            width: max(0, contentBox.width - reservedWidth),
            height: max(0, contentBox.height - reservedHeight),
        )

        let verticalFrame: CGRect? =
            if hasVerticalScroller, scrollerChrome != .hidden, scrollerWidth > 0 {
                CGRect(
                    x: side == .leading ? contentBox.minX + indicatorInsets.left : contentBox.maxX - scrollerWidth - indicatorInsets.right,
                    y: contentBox.minY + indicatorInsets.top,
                    width: scrollerWidth,
                    height: max(0, contentBox.height - reservedHeight - indicatorInsets.top - indicatorInsets.bottom),
                )
            } else {
                nil
            }

        let horizontalFrame: CGRect? =
            if hasHorizontalScroller, scrollerChrome != .hidden, scrollerWidth > 0 {
                CGRect(
                    x: clipFrame.minX + indicatorInsets.left,
                    y: contentBox.maxY - scrollerWidth - indicatorInsets.bottom,
                    width: max(0, clipFrame.width - indicatorInsets.left - indicatorInsets.right),
                    height: scrollerWidth,
                )
            } else {
                nil
            }

        return (clipFrame, verticalFrame, horizontalFrame)
    }

    public static func normalizedAnchor(
        origin: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize,
    ) -> CGPoint {
        let scrollableX = max(0, contentSize.width - viewportSize.width)
        let scrollableY = max(0, contentSize.height - viewportSize.height)
        return CGPoint(
            x: scrollableX > 0 ? min(max(origin.x / scrollableX, 0), 1) : 0,
            y: scrollableY > 0 ? min(max(origin.y / scrollableY, 0), 1) : 0,
        )
    }

    public static func restoredOrigin(
        anchor: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize,
    ) -> CGPoint {
        let scrollableX = max(0, contentSize.width - viewportSize.width)
        let scrollableY = max(0, contentSize.height - viewportSize.height)
        return CGPoint(
            x: (scrollableX * min(max(anchor.x, 0), 1)).rounded(),
            y: (scrollableY * min(max(anchor.y, 0), 1)).rounded(),
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ScrollToken: Sendable {
    private let generation = Atomic<UInt64>(0)
    private let pendingTarget = Mutex<ScrollTargetOffset?>(nil)
    private let observers = Mutex<[UUID: @MainActor @Sendable () -> Void]>([:])

    public init() {}

    public var currentGeneration: UInt64 {
        generation.load(ordering: .acquiring)
    }

    public func scrollTo(_ target: ScrollTargetOffset) {
        pendingTarget.withLock { slot in
            slot = target
        }
        generation.wrappingAdd(1, ordering: .releasing)
        let activeObservers = observers.withLock { entries in Array(entries.values) }
        guard !activeObservers.isEmpty else { return }
        Task { @MainActor in
            for observer in activeObservers {
                observer()
            }
        }
    }

    public func consume(lastObserved: inout UInt64) -> ScrollTargetOffset? {
        let latest = generation.load(ordering: .acquiring)
        guard latest != lastObserved else { return nil }
        lastObserved = latest
        return pendingTarget.withLock { slot in slot.take() }
    }

    func addObserver(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID {
        let id = UUID()
        observers.withLock { entries in
            entries[id] = handler
        }
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.withLock { entries in
            _ = entries.removeValue(forKey: id)
        }
    }
}

@MainActor
public final class OverlayScroller: NSScroller {
    // --- [STATE]

    public var chrome: ScrollerChrome = .system {
        didSet {
            if chrome != oldValue {
                isHidden = chrome == .hidden
                needsDisplay = true
            }
        }
    }

    public var flashesOnHover = true
    public var palette: ScrollerPalette? {
        didSet {
            if palette != oldValue { needsDisplay = true }
        }
    }

    public private(set) var isLiveScrolling = false {
        didSet {
            if isLiveScrolling != oldValue { needsDisplay = true }
        }
    }
    private var isPointerHovered = false
    private var hoverArea: NSTrackingArea?

    public override static var isCompatibleWithOverlayScrollers: Bool { true }

    // --- [LIFECYCLE]

    isolated deinit {
        if let hoverArea { removeTrackingArea(hoverArea) }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        guard chrome != .hidden else {
            hoverArea = nil
            return
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        hoverArea = area
    }

    // --- [EVENTS]

    public override func mouseEntered(with event: NSEvent) {
        isPointerHovered = true
        if flashesOnHover, !isLiveScrolling {
            alphaValue = 1
            needsDisplay = true
        }
        super.mouseEntered(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        isPointerHovered = false
        if flashesOnHover, !isLiveScrolling {
            needsDisplay = true
        }
        super.mouseExited(with: event)
    }

    public override func trackKnob(with event: NSEvent) {
        isLiveScrolling = true
        defer { isLiveScrolling = false }
        super.trackKnob(with: event)
    }

    // --- [DRAWING]

    public override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        let enclosingStyle = (unsafe superview as? NSScrollView)?.scrollerStyle ?? .legacy
        guard chrome == .system, enclosingStyle == .legacy || isPointerHovered || isLiveScrolling else { return }
        if let palette, let nsColor = NSColor(cgColor: palette.track.withAlpha(0.35).cgColor) {
            nsColor.setFill()
            slotRect.fill()
        } else {
            super.drawKnobSlot(in: slotRect, highlight: flag)
        }
    }

    public override func drawKnob() {
        guard chrome != .hidden else { return }
        guard let palette else {
            super.drawKnob()
            return
        }
        let knobRect = rect(for: .knob)
        guard !knobRect.isEmpty else { return }
        let inset = chrome == .overlayNoSlot ? 2.0 : 1.5
        let pillRect = knobRect.insetBy(dx: inset, dy: inset)
        let radius = min(pillRect.width, pillRect.height) * 0.5
        let alpha: CGFloat =
            switch (chrome, isPointerHovered || isLiveScrolling) {
                case (.overlayNoSlot, false): 0.45
                case (.overlayNoSlot, true): 0.82
                case (.system, false): 0.6
                case (.system, true): 0.9
                case (.hidden, _): 0.0
            }
        let baseColor = isPointerHovered || isLiveScrolling ? palette.knobHover : palette.knob
        guard let color = NSColor(cgColor: baseColor.withAlpha(Double(alpha)).cgColor) else {
            super.drawKnob()
            return
        }
        color.setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius).fill()
    }
}

@MainActor
public final class InsetClipView: NSClipView {
    public var frameInsets = NSEdgeInsets() {
        didSet {
            if frameInsets.top != oldValue.top
                || frameInsets.left != oldValue.left
                || frameInsets.bottom != oldValue.bottom
                || frameInsets.right != oldValue.right
            {
                needsLayout = true
            }
        }
    }

    public var elasticity: ScrollElasticity = .automatic

    public override var isFlipped: Bool { true }

    public override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        let constrained = super.constrainBoundsRect(proposedBounds)
        guard let documentSize = documentView?.frame.size else { return constrained }
        return ScrollHostLayout.clampedBoundsRect(constrained, documentSize: documentSize, elasticity: elasticity)
    }
}

@MainActor
public final class NativeScrollView: NSScrollView {
    // --- [STATE]

    public var style: ScrollViewportStyle = .default {
        didSet {
            if style != oldValue { applyStyle() }
        }
    }

    public var scrollerPalette: ScrollerPalette? {
        didSet {
            overlayVerticalScroller.palette = scrollerPalette
            overlayHorizontalScroller.palette = scrollerPalette
        }
    }

    public var leadingAccessoryView: NSView? {
        didSet { replaceAccessory(oldValue, with: leadingAccessoryView) }
    }

    public var trailingAccessoryView: NSView? {
        didSet { replaceAccessory(oldValue, with: trailingAccessoryView) }
    }

    public var topAccessoryView: NSView? {
        didSet { replaceAccessory(oldValue, with: topAccessoryView) }
    }

    public var bottomAccessoryView: NSView? {
        didSet { replaceAccessory(oldValue, with: bottomAccessoryView) }
    }

    public var sizesDocumentToViewport = false
    public let insetClipView = InsetClipView()
    public let overlayVerticalScroller = OverlayScroller()
    public let overlayHorizontalScroller = OverlayScroller()

    private weak var observedWindow: NSWindow?
    private var windowObserverToken: WindowObservationToken?
    private var observedScrollToken: (token: ScrollToken, id: UUID)?
    private var liveResizeAnchor: CGPoint?
    private var lastObservedTokenGeneration: UInt64 = 0
    private var isTiling = false

    public init(style: ScrollViewportStyle = .default) {
        self.style = style
        super.init(frame: .zero)
        configure()
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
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
        applyStyle()
    }

    private func applyStyle() {
        hasVerticalScroller = style.axes.contains(.vertical)
        hasHorizontalScroller = style.axes.contains(.horizontal)
        scrollerStyle = style.preferredAppKitScrollerStyle()
        autohidesScrollers = style.scrollerChrome != .system
        verticalScrollElasticity = style.elasticity == .clamped ? .none : .allowed
        horizontalScrollElasticity = style.elasticity == .clamped ? .none : .allowed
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
        guard oldView !== newView else { return }
        oldView?.removeFromSuperview()
        if let newView {
            addSubview(newView)
        }
        insetClipView.frameInsets = accessoryInsets()
        tile()
    }

    private func accessoryInsets() -> NSEdgeInsets {
        let left = style.floatingAccessories.contains(.leadingGutter) ? (leadingAccessoryView?.fittingSize.width ?? 0) : 0
        let right = style.floatingAccessories.contains(.trailingMinimap) ? (trailingAccessoryView?.fittingSize.width ?? 0) : 0
        let top = style.floatingAccessories.contains(.topHeader) ? (topAccessoryView?.fittingSize.height ?? 0) : 0
        let bottom = style.floatingAccessories.contains(.bottomFooter) ? (bottomAccessoryView?.fittingSize.height ?? 0) : 0
        return NSEdgeInsets(top: top, left: left, bottom: bottom, right: right)
    }

    // --- [LAYOUT]

    public override var intrinsicContentSize: NSSize {
        guard style.sizing.fitsContent, let documentSize = documentView?.fittingSize else {
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
        let insets = accessoryInsets()
        let height = ScrollHostLayout.fittedHeight(
            contentHeight: documentSize.height,
            maximumHeight: style.sizing.maxHeight,
            verticalInsets: insets.top + insets.bottom,
        )
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    public override func tile() {
        guard !isTiling else { return }
        isTiling = true
        defer { isTiling = false }

        let previousOrigin = insetClipView.bounds.origin
        let hadDocument = documentView != nil
        super.tile()
        let insets = accessoryInsets()
        insetClipView.frameInsets = insets
        layoutAccessories(in: bounds, insets: insets)

        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
        let indicatorInsets = NSEdgeInsets(
            top: style.indicatorInsets.top,
            left: style.indicatorInsets.leading,
            bottom: style.indicatorInsets.bottom,
            right: style.indicatorInsets.trailing,
        )
        let baseLayout = ScrollHostLayout.clipFrame(
            in: bounds,
            insets: insets,
            scrollerWidth: scrollerWidth,
            scrollerChrome: style.scrollerChrome,
            scrollerEdge: style.scrollerEdge,
            layoutDirection: userInterfaceLayoutDirection,
            hasVerticalScroller: hasVerticalScroller,
            hasHorizontalScroller: hasHorizontalScroller,
            indicatorInsets: indicatorInsets,
        )
        syncDocumentFrame(to: baseLayout.clipFrame.size)
        let docSize = documentView?.frame.size ?? .zero
        let needsVertical = hasVerticalScroller && style.scrollerChrome != .hidden && (!autohidesScrollers || docSize.height > baseLayout.clipFrame.height + 0.5)
        let needsHorizontal = hasHorizontalScroller && style.scrollerChrome != .hidden && (!autohidesScrollers || docSize.width > baseLayout.clipFrame.width + 0.5)
        let resolved =
            needsVertical == hasVerticalScroller && needsHorizontal == hasHorizontalScroller
            ? baseLayout
            : ScrollHostLayout.clipFrame(
                in: bounds,
                insets: insets,
                scrollerWidth: scrollerWidth,
                scrollerChrome: style.scrollerChrome,
                scrollerEdge: style.scrollerEdge,
                layoutDirection: userInterfaceLayoutDirection,
                hasVerticalScroller: needsVertical,
                hasHorizontalScroller: needsHorizontal,
                indicatorInsets: indicatorInsets,
            )

        if insetClipView.frame != resolved.clipFrame {
            insetClipView.frame = resolved.clipFrame
        }
        if hadDocument, liveResizeAnchor == nil, insetClipView.bounds.origin != previousOrigin {
            let restored = insetClipView.constrainBoundsRect(CGRect(origin: previousOrigin, size: resolved.clipFrame.size)).origin
            if insetClipView.bounds.origin != restored {
                insetClipView.setBoundsOrigin(restored)
                reflectScrolledClipView(insetClipView)
            }
        }
        if let vFrame = resolved.verticalScrollerFrame {
            overlayVerticalScroller.frame = vFrame
            overlayVerticalScroller.isHidden = !needsVertical
        } else {
            overlayVerticalScroller.isHidden = true
        }
        if let hFrame = resolved.horizontalScrollerFrame {
            overlayHorizontalScroller.frame = hFrame
            overlayHorizontalScroller.isHidden = !needsHorizontal
        } else {
            overlayHorizontalScroller.isHidden = true
        }
    }

    private func syncDocumentFrame(to clipSize: CGSize) {
        guard sizesDocumentToViewport, let documentView, clipSize.width > 0 || clipSize.height > 0 else { return }
        if !style.axes.contains(.horizontal), abs(documentView.frame.width - clipSize.width) > 0.5 {
            documentView.frame = CGRect(origin: .zero, size: CGSize(width: max(0, clipSize.width), height: documentView.frame.height))
        }
        let fitting = documentView.fittingSize
        let targetWidth = style.axes.contains(.horizontal) ? max(clipSize.width, fitting.width) : clipSize.width
        let targetHeight = style.axes.contains(.vertical) ? max(0, fitting.height) : clipSize.height
        let targetSize = CGSize(width: max(0, targetWidth), height: max(0, targetHeight))
        if documentView.frame.origin != .zero || documentView.frame.size != targetSize {
            documentView.frame = CGRect(origin: .zero, size: targetSize)
        }
    }

    private func layoutAccessories(in bounds: CGRect, insets: NSEdgeInsets) {
        if let topAccessoryView, insets.top > 0 {
            topAccessoryView.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: insets.top)
        }
        if let bottomAccessoryView, insets.bottom > 0 {
            bottomAccessoryView.frame = CGRect(x: bounds.minX, y: bounds.maxY - insets.bottom, width: bounds.width, height: insets.bottom)
        }
        let midHeight = max(0, bounds.height - insets.top - insets.bottom)
        if let leadingAccessoryView, insets.left > 0 {
            leadingAccessoryView.frame = CGRect(x: bounds.minX, y: bounds.minY + insets.top, width: insets.left, height: midHeight)
        }
        if let trailingAccessoryView, insets.right > 0 {
            trailingAccessoryView.frame = CGRect(x: bounds.maxX - insets.right, y: bounds.minY + insets.top, width: insets.right, height: midHeight)
        }
    }

    // --- [WINDOW_OBSERVER]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) {
            detachWindowObserver()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachWindowObserver()
    }

    private func attachWindowObserver() {
        detachWindowObserver()
        guard let window = unsafe self.window else { return }
        observedWindow = window
        let observer = WindowObserver.for(window)
        windowObserverToken = observer.addHandler { [weak self] event, _ in
            self?.handleWindowEvent(event)
        }
    }

    private func handleWindowEvent(_ event: WindowEvent) {
        guard style.preservesPositionOnLiveResize else { return }
        switch event {
            case .liveResizeBegan:
                guard let docSize = documentView?.frame.size else { return }
                liveResizeAnchor = ScrollHostLayout.normalizedAnchor(
                    origin: insetClipView.bounds.origin,
                    contentSize: docSize,
                    viewportSize: insetClipView.bounds.size,
                )
            case .resized, .liveResizeEnded:
                guard let anchor = liveResizeAnchor, let docSize = documentView?.frame.size else { return }
                let restored = ScrollHostLayout.restoredOrigin(
                    anchor: anchor,
                    contentSize: docSize,
                    viewportSize: insetClipView.bounds.size,
                )
                insetClipView.scroll(to: restored)
                reflectScrolledClipView(insetClipView)
                if event == .liveResizeEnded { liveResizeAnchor = nil }
            default:
                break
        }
    }

    private func detachWindowObserver() {
        if let observedWindow, let windowObserverToken, let observer = WindowObserver.existing(for: observedWindow) {
            observer.removeHandler(windowObserverToken)
        }
        windowObserverToken = nil
        observedWindow = nil
        liveResizeAnchor = nil
    }

    // --- [SCROLL_TOKEN_AND_WHEEL]

    public func attachToken(_ token: ScrollToken?) {
        if observedScrollToken?.token !== token {
            detachScrollToken()
            if let token {
                let observerID = token.addObserver { [weak self, weak token] in
                    self?.consumeToken(token)
                }
                observedScrollToken = (token, observerID)
            }
        }
        consumeToken(token)
    }

    private func detachScrollToken() {
        if let observedScrollToken {
            observedScrollToken.token.removeObserver(observedScrollToken.id)
        }
        observedScrollToken = nil
    }

    public func consumeToken(_ token: ScrollToken?) {
        guard let token, let target = token.consume(lastObserved: &lastObservedTokenGeneration),
            let documentView
        else { return }
        let docBounds = documentView.bounds
        let viewportSize = insetClipView.bounds.size
        let destination: CGPoint =
            switch target {
                case .top: CGPoint(x: insetClipView.bounds.origin.x, y: 0)
                case .bottom: CGPoint(x: insetClipView.bounds.origin.x, y: max(0, docBounds.height - viewportSize.height))
                case .leading: CGPoint(x: 0, y: insetClipView.bounds.origin.y)
                case .trailing: CGPoint(x: max(0, docBounds.width - viewportSize.width), y: insetClipView.bounds.origin.y)
                case .point(let point): point
                case .rect(let rect):
                    CGPoint(x: min(max(0, rect.minX), max(0, docBounds.width - viewportSize.width)), y: min(max(0, rect.minY), max(0, docBounds.height - viewportSize.height)))
            }
        insetClipView.scroll(to: ScrollHostLayout.clampedBoundsRect(CGRect(origin: destination, size: viewportSize), documentSize: docBounds.size, elasticity: style.elasticity).origin)
        reflectScrolledClipView(insetClipView)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard style.forwardsUnhandledWheelEvents else {
            super.scrollWheel(with: event)
            return
        }
        if !canScroll(event), let nextResponder = unsafe nextResponder {
            nextResponder.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }

    private func canScroll(_ event: NSEvent) -> Bool {
        guard let docSize = documentView?.frame.size else { return false }
        let visible = insetClipView.bounds
        let verticalScrollable = style.axes.contains(.vertical) && docSize.height > visible.height + 0.5
        let horizontalScrollable = style.axes.contains(.horizontal) && docSize.width > visible.width + 0.5
        let dominantVertical = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
        if dominantVertical {
            guard verticalScrollable else { return false }
            let atTop = visible.minY <= 0.5 && event.scrollingDeltaY > 0
            let atBottom = visible.maxY >= docSize.height - 0.5 && event.scrollingDeltaY < 0
            return !atTop && !atBottom
        }
        guard horizontalScrollable else { return false }
        let atStart = visible.minX <= 0.5 && event.scrollingDeltaX > 0
        let atEnd = visible.maxX >= docSize.width - 0.5 && event.scrollingDeltaX < 0
        return !atStart && !atEnd
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ScrollHost<
    Content: View,
    LeadingGutter: View,
    TrailingAccessory: View,
    Header: View,
    Footer: View,
>: View {
    private let style: ScrollViewportStyle
    private let token: ScrollToken?
    private let content: Content
    private let leadingGutter: LeadingGutter
    private let trailingAccessory: TrailingAccessory
    private let header: Header
    private let footer: Footer

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        style: ScrollViewportStyle = .default,
        token: ScrollToken? = nil,
        @ContentBuilder content: () -> Content,
        @ContentBuilder leadingGutter: () -> LeadingGutter = { EmptyView() },
        @ContentBuilder trailingAccessory: () -> TrailingAccessory = { EmptyView() },
        @ContentBuilder header: () -> Header = { EmptyView() },
        @ContentBuilder footer: () -> Footer = { EmptyView() },
    ) {
        self.style = style
        self.token = token
        self.content = content()
        self.leadingGutter = leadingGutter()
        self.trailingAccessory = trailingAccessory()
        self.header = header()
        self.footer = footer()
    }

    public var body: some View {
        let palette = ScrollerPalette(theme: theme, colorScheme: colorScheme, contrast: contrast)
        ScrollHostRepresentable(
            style: style,
            palette: palette,
            token: token,
            content: content,
            leadingGutter: leadingGutter,
            trailingAccessory: trailingAccessory,
            header: header,
            footer: footer,
        )
        .scrollEdgeEffectStyle(style.edgeFadeStyle?.swiftUIStyle ?? .automatic, for: style.edgeFadeStyle == nil ? [] : .vertical)
    }
}

private struct ScrollHostRepresentable<
    Content: View,
    LeadingGutter: View,
    TrailingAccessory: View,
    Header: View,
    Footer: View,
>: NSViewRepresentable {
    let style: ScrollViewportStyle
    let palette: ScrollerPalette
    let token: ScrollToken?
    let content: Content
    let leadingGutter: LeadingGutter
    let trailingAccessory: TrailingAccessory
    let header: Header
    let footer: Footer

    func makeCoordinator() -> Coordinator {
        Coordinator(
            document: NSHostingView(rootView: content),
            leading: style.floatingAccessories.contains(.leadingGutter) ? NSHostingView(rootView: leadingGutter) : nil,
            trailing: style.floatingAccessories.contains(.trailingMinimap) ? NSHostingView(rootView: trailingAccessory) : nil,
            top: style.floatingAccessories.contains(.topHeader) ? NSHostingView(rootView: header) : nil,
            bottom: style.floatingAccessories.contains(.bottomFooter) ? NSHostingView(rootView: footer) : nil,
        )
    }

    func makeNSView(context: Context) -> NativeScrollView {
        let scrollView = NativeScrollView(style: style)
        scrollView.sizesDocumentToViewport = true
        scrollView.scrollerPalette = palette
        let coordinator = context.coordinator
        coordinator.document.sizingOptions = [.intrinsicContentSize]
        scrollView.documentView = coordinator.document
        scrollView.leadingAccessoryView = coordinator.leading
        scrollView.trailingAccessoryView = coordinator.trailing
        scrollView.topAccessoryView = coordinator.top
        scrollView.bottomAccessoryView = coordinator.bottom
        scrollView.attachToken(token)
        return scrollView
    }

    func updateNSView(_ scrollView: NativeScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.document.rootView = content
        coordinator.document.sizingOptions = [.intrinsicContentSize]
        scrollView.leadingAccessoryView = coordinator.sync(
            &coordinator.leading,
            enabled: style.floatingAccessories.contains(.leadingGutter),
            rootView: leadingGutter,
        )
        scrollView.trailingAccessoryView = coordinator.sync(
            &coordinator.trailing,
            enabled: style.floatingAccessories.contains(.trailingMinimap),
            rootView: trailingAccessory,
        )
        scrollView.topAccessoryView = coordinator.sync(
            &coordinator.top,
            enabled: style.floatingAccessories.contains(.topHeader),
            rootView: header,
        )
        scrollView.bottomAccessoryView = coordinator.sync(
            &coordinator.bottom,
            enabled: style.floatingAccessories.contains(.bottomFooter),
            rootView: footer,
        )
        scrollView.style = style
        scrollView.scrollerPalette = palette
        if style.sizing.fitsContent {
            scrollView.invalidateIntrinsicContentSize()
        }
        scrollView.attachToken(token)
    }

    static func dismantleNSView(_ scrollView: NativeScrollView, coordinator _: Void) {
        scrollView.attachToken(nil)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeScrollView, context _: Context) -> CGSize? {
        guard style.sizing.fitsContent else { return nil }
        if let proposedWidth = proposal.width, !style.axes.contains(.horizontal), let document = nsView.documentView {
            let insets = nsView.insetClipView.frameInsets
            let contentWidth = max(0, proposedWidth - insets.left - insets.right)
            if abs(document.frame.width - contentWidth) > 0.5 {
                document.frame = CGRect(origin: .zero, size: CGSize(width: contentWidth, height: document.frame.height))
            }
        }
        let intrinsic = nsView.intrinsicContentSize
        let width = proposal.width ?? nsView.documentView?.fittingSize.width ?? 0
        return CGSize(width: max(0, width), height: intrinsic.height)
    }

    @MainActor
    final class Coordinator {
        let document: NSHostingView<Content>
        var leading: NSHostingView<LeadingGutter>?
        var trailing: NSHostingView<TrailingAccessory>?
        var top: NSHostingView<Header>?
        var bottom: NSHostingView<Footer>?

        init(
            document: NSHostingView<Content>,
            leading: NSHostingView<LeadingGutter>?,
            trailing: NSHostingView<TrailingAccessory>?,
            top: NSHostingView<Header>?,
            bottom: NSHostingView<Footer>?,
        ) {
            self.document = document
            self.leading = leading
            self.trailing = trailing
            self.top = top
            self.bottom = bottom
        }

        func sync<V: View>(
            _ slot: inout NSHostingView<V>?,
            enabled: Bool,
            rootView: V,
        ) -> NSHostingView<V>? {
            guard enabled else {
                slot = nil
                return nil
            }
            if let existing = slot {
                existing.rootView = rootView
                return existing
            }
            let created = NSHostingView(rootView: rootView)
            slot = created
            return created
        }
    }
}
