internal import AppKit
internal import Color
internal import ColorUI
internal import Desktop
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct SplitDividerStyle: Equatable {
    var metrics = WorkbenchMetrics.Divider()
    var resting: PerceptualColor?
    var active: PerceptualColor?
    var locale = Locale.current
}

final class SplitDividerView: NSSplitView, NSGestureRecognizerDelegate {
    struct Placement: Equatable {
        let extent: CGFloat
        let collapsedIndex: Int?
    }

    struct Actions {
        let placement: @MainActor () -> Placement?
        let restore: @MainActor (Placement) -> Void
        let reset: @MainActor () -> Void
        let commit: @MainActor (Placement) -> Void
    }

    var actions: Actions?
    var style = SplitDividerStyle() {
        didSet {
            needsDisplay = true
            followPointer()
            describe()
        }
    }
    private var pull: (initial: Placement, collapsedIndex: Int?)? { didSet { needsDisplay = true } }
    private var pointedArea: NSTrackingArea?
    private var isPointed = false { didSet { needsDisplay = needsDisplay || isPointed != oldValue } }

    override var dividerColor: NSColor { (isPointed || pull != nil ? style.active : style.resting)?.nsColor ?? super.dividerColor }

    // --- [GESTURES]

    func installGestures() {
        let press = NSPressGestureRecognizer(target: self, action: #selector(trackDivider(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = .greatestFiniteMagnitude
        let reset = NSClickGestureRecognizer(target: self, action: #selector(resetDivider))
        reset.numberOfClicksRequired = 2
        [press, reset].forEach { recognizer in
            recognizer.delegate = self
            recognizer.delaysPrimaryMouseButtonEvents = false
            addGestureRecognizer(recognizer)
        }
        describe()
    }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool { ownsDivider(at: event.locationInWindow) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool { ownsDivider(at: convert(touch.location(in: self), to: nil)) }

    private func ownsDivider(at location: NSPoint) -> Bool { unsafe superview.map { hitTest($0.convert(location, from: nil)) === self } ?? false }

    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { other.view === self }

    @objc private func resetDivider() { actions?.reset() }

    @objc private func trackDivider(_ press: NSPressGestureRecognizer) {
        switch press.state {
        case .began: pull = actions?.placement().map { ($0, $0.collapsedIndex) }
        case .ended: commit(from: pull.take()?.initial)
        case .cancelled, .failed: restore(pull.take()?.initial)
        default: ()
        }
    }

    private func restore(_ initial: Placement?) {
        switch initial {
        case let initial?: actions?.restore(initial)
        case nil: ()
        }
    }

    @discardableResult private func commit(from previous: Placement?) -> Bool {
        switch (previous, actions?.placement()) {
        case (let before?, let after?) where before != after:
            actions?.commit(after)
            return true
        case (_, _): return false
        }
    }

    func dividerMoved() {
        followPointer()
        switch (pull, actions?.placement()) {
        case (let before?, let after?) where before.collapsedIndex != after.collapsedIndex:
            pull?.collapsedIndex = after.collapsedIndex
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case (_, _): ()
        }
    }

    // --- [POINTER]

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        followPointer()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isPointed = isPointed || event.trackingArea === pointedArea
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isPointed = isPointed && event.trackingArea !== pointedArea
    }

    private var grabArea: NSRect {
        let edge = arrangedSubviews.map { view in isVertical ? view.frame.maxX : view.frame.maxY }.min() ?? 0
        let (start, length) = (edge - style.metrics.halo, dividerThickness + 2 * style.metrics.halo)
        return isVertical ? NSRect(x: start, y: 0, width: length, height: bounds.height) : NSRect(x: 0, y: start, width: bounds.width, height: length)
    }

    private func followPointer() {
        let area = grabArea
        switch pointedArea?.rect {
        case area: ()
        case .some, nil: track(area)
        }
    }

    private func track(_ area: NSRect) {
        isPointed = (unsafe window).map { window in window.isKeyWindow && area.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        trackingAreas.filter { $0 === pointedArea }.forEach(removeTrackingArea)
        let next = NSTrackingArea(rect: area, options: [.activeInKeyWindow, .mouseEnteredAndExited, .enabledDuringMouseDrag, isPointed ? .assumeInside : []], owner: self, userInfo: nil)
        addTrackingArea(next)
        pointedArea = next
    }

    // --- [ACCESSIBILITY]

    private func describe() {
        let reset = LocalizedStringResource.resetSplit.resolved(in: style.locale)
        setAccessibilityHelp(LocalizedStringResource("Windowing.SplitDivider.Hint", bundle: .module).resolved(in: style.locale))
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: reset) { [weak self] in
                MainActor.assumeIsolated {
                    self?.actions?.reset()
                    return self?.actions != nil
                }
            }
        ])
    }

    override func accessibilityPerformIncrement() -> Bool { adjustByAccessibility(1) }

    override func accessibilityPerformDecrement() -> Bool { adjustByAccessibility(-1) }

    private func adjustByAccessibility(_ direction: CGFloat) -> Bool {
        let before = pull == nil ? actions?.placement() : nil
        return before.map { before in
            setPosition(before.extent + max(1, (isVertical ? bounds.width : bounds.height) * style.metrics.step) * direction, ofDividerAt: 0)
            return commit(from: before)
        } ?? false
    }
}

final class SplitBranchController: NSSplitViewController {
    let divider = SplitDividerView()
    private let axis: LayoutAxis

    init(axis: LayoutAxis, style: SplitDividerStyle, items: [NSSplitViewItem]) {
        self.axis = axis
        super.init(nibName: nil, bundle: nil)
        divider.isVertical = axis == .horizontal
        divider.dividerStyle = .thin
        divider.style = style
        divider.installGestures()
        splitView = divider
        splitViewItems = items
    }

    required init?(coder _: NSCoder) { nil }

    func connect(reset: @escaping @MainActor () -> Void, commit: @escaping @MainActor (SplitBranchController, SplitDividerView.Placement) -> Void) {
        divider.actions = SplitDividerView.Actions(
            placement: { [weak self] in self?.placement }, restore: { [weak self] placement in self?.restore(placement) }, reset: reset,
            commit: { [weak self] placement in
                switch self {
                case let controller?: commit(controller, placement)
                case nil: ()
                }
            })
    }

    func disconnect() {
        divider.actions = nil
        splitViewItems.forEach { item in
            (item.viewController as? SplitBranchController)?.disconnect()
            removeSplitViewItem(item)
        }
    }

    // --- [PLACEMENT]

    var availableExtent: CGFloat { max(0, divider.bounds.size[keyPath: axis.length] - divider.dividerThickness) }

    private var firstExtent: CGFloat { splitViewItems.first?.viewController.view.frame.size[keyPath: axis.length] ?? 0 }

    private var placement: SplitDividerView.Placement? { splitViewItems.isEmpty ? nil : .init(extent: firstExtent, collapsedIndex: splitViewItems.firstIndex(where: \.isCollapsed)) }

    private func restore(_ placement: SplitDividerView.Placement) {
        collapse(placement.collapsedIndex)
        switch placement.collapsedIndex {
        case .some: ()
        case nil: divider.setPosition(placement.extent, ofDividerAt: 0)
        }
    }

    private func collapse(_ index: Int?) {
        let items = splitViewItems.enumerated().map { offset, item in (item: item, isCollapsed: offset == index && item.canCollapse) }
        items.sorted { lhs, rhs in !lhs.isCollapsed && rhs.isCollapsed }.forEach { item, isCollapsed in item.isCollapsed = isCollapsed }
    }

    func prefer(_ ratio: Double) { zip(splitViewItems, [ratio, 1 - ratio]).forEach { item, share in item.preferredThicknessFraction = share } }

    func position(at ratio: Double, collapsing index: Int?) {
        collapse(index)
        let extent = splitViewItems.contains(where: \.isCollapsed) ? nil : extent(at: ratio)
        switch extent {
        case let extent? where extent != firstExtent: divider.setPosition(extent, ofDividerAt: 0)
        case .some, nil: ()
        }
    }

    private func extent(at ratio: Double) -> CGFloat? {
        let available = availableExtent
        let limits = splitViewItems.map { item in
            let unspecified = NSSplitViewItem.unspecifiedDimension
            return (least: item.minimumThickness == unspecified ? 0 : item.minimumThickness, most: item.maximumThickness == unspecified ? .infinity : item.maximumThickness)
        }
        let native = (lower: divider.minPossiblePositionOfDivider(at: 0), upper: divider.maxPossiblePositionOfDivider(at: 0))
        return available > 0 && limits.count == 2
            ? {
                let lower = max(native.lower, limits[0].least, available - limits[1].most)
                let upper = min(native.upper, limits[0].most, available - limits[1].least)
                let (least, most) = lower <= upper ? (lower, upper) : native
                return min(max(available * ratio, least), most)
            }() : nil
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        divider.dividerMoved()
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let effective = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        let halo = divider.style.metrics.halo
        return splitView.isVertical ? effective.insetBy(dx: -halo, dy: 0) : effective.insetBy(dx: 0, dy: -halo)
    }
}
