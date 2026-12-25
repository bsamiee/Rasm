internal import Algorithms
internal import AppKit
internal import Desktop
internal import Foundation
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private final class WorkbenchDividerSplitView: NSSplitView, NSGestureRecognizerDelegate {
    struct DividerState: Equatable {
        let extent: CGFloat
        let collapsedIndex: Int?
    }

    var onReset: (@MainActor () -> Bool)?
    var onCommit: (@MainActor (DividerState) -> Void)?
    var dividerState: (@MainActor () -> DividerState?)?
    var accessibilityStepFraction: CGFloat = WorkbenchMetrics.standard.dividerAccessibilityStep
    private var tracking: (initial: DividerState, collapsedIndex: Int?)?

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
        setAccessibilityHelp(String(localized: "Windowing.SplitDivider.Hint", bundle: .module))
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "Reset split", bundle: .module)) { [weak self] in self?.onReset?() ?? false }])
    }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool { ownsDivider(at: event.locationInWindow) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool { ownsDivider(at: convert(touch.location(in: self), to: nil)) }

    private func ownsDivider(at location: NSPoint) -> Bool { unsafe superview.map { hitTest($0.convert(location, from: nil)) === self } ?? false }

    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { other.view === self }

    @objc private func resetDivider() { _ = onReset?() }

    @objc private func trackDivider(_ press: NSPressGestureRecognizer) {
        switch press.state {
        case .began: tracking = dividerState?().map { ($0, $0.collapsedIndex) }
        case .ended, .cancelled: _ = commitChange(from: tracking.take()?.initial)
        default: break
        }
    }

    func resizeDuringTracking() {
        switch (tracking, dividerState?()) {
        case (let before?, let after?) where before.collapsedIndex != after.collapsedIndex:
            tracking?.collapsedIndex = after.collapsedIndex
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        default: break
        }
    }

    override func accessibilityPerformIncrement() -> Bool { adjustByAccessibility(1) }

    override func accessibilityPerformDecrement() -> Bool { adjustByAccessibility(-1) }

    private func adjustByAccessibility(_ direction: CGFloat) -> Bool {
        switch dividerState?() {
        case let state? where tracking == nil:
            let amount = max(1, (isVertical ? bounds.width : bounds.height) * accessibilityStepFraction)
            setPosition(state.extent + amount * direction, ofDividerAt: 0)
            return commitChange(from: state)
        default: return false
        }
    }

    private func commitChange(from previous: DividerState?) -> Bool {
        switch (previous, dividerState?()) {
        case (let before?, let after?) where before != after:
            onCommit?(after)
            return true
        default: return false
        }
    }
}

private final class WorkbenchNodeSplitController: NSSplitViewController {
    let divider = WorkbenchDividerSplitView()
    private let axis: LayoutAxis
    private var dividerHitHalo: CGFloat = 0

    init(axis: LayoutAxis, metrics: WorkbenchMetrics, items: [NSSplitViewItem]) {
        self.axis = axis
        super.init(nibName: nil, bundle: nil)
        divider.isVertical = axis == .horizontal
        divider.dividerStyle = .thin
        divider.installGestures()
        divider.dividerState = { [weak self] in self?.dividerState }
        splitView = divider
        splitViewItems = items
        updateMetrics(metrics)
    }

    required init?(coder _: NSCoder) { nil }

    var availableExtent: CGFloat { max(0, divider.bounds.size[keyPath: axis.lanes.length] - divider.dividerThickness) }

    private var dividerState: WorkbenchDividerSplitView.DividerState? {
        splitViewItems.first.map { first in .init(extent: first.viewController.view.frame.size[keyPath: axis.lanes.length], collapsedIndex: splitViewItems.firstIndex(where: \.isCollapsed)) }
    }

    func updateMetrics(_ metrics: WorkbenchMetrics) {
        dividerHitHalo = metrics.dividerHitHalo
        divider.accessibilityStepFraction = metrics.dividerAccessibilityStep
    }

    func prefer(_ ratio: Double) { zip(splitViewItems, [ratio, 1 - ratio]).forEach { item, share in item.preferredThicknessFraction = share } }

    func position(at ratio: Double, collapsing branch: Int?) {
        let first = splitViewItems[0]
        let second = splitViewItems[1]
        let collapseFirst = branch == 0 && first.canCollapse
        let collapseSecond = branch == 1 && second.canCollapse
        let ordered = collapseFirst ? [(second, false), (first, true)] : [(first, false), (second, collapseSecond)]
        ordered.forEach { item, collapsed in item.isCollapsed = collapsed }

        let available = availableExtent
        switch (available, collapseFirst, collapseSecond) {
        case (0, _, _), (_, true, _), (_, _, true): break
        default:
            let unspecified = NSSplitViewItem.unspecifiedDimension
            let nativeMinimum = divider.minPossiblePositionOfDivider(at: 0)
            let nativeMaximum = divider.maxPossiblePositionOfDivider(at: 0)
            let firstMinimum = first.minimumThickness == unspecified ? 0 : first.minimumThickness
            let secondMinimum = second.minimumThickness == unspecified ? 0 : second.minimumThickness
            let firstMaximum = first.maximumThickness == unspecified ? .infinity : first.maximumThickness
            let secondMaximum = second.maximumThickness == unspecified ? .infinity : second.maximumThickness
            let lower = max(nativeMinimum, firstMinimum, available - secondMaximum)
            let upper = min(nativeMaximum, firstMaximum, available - secondMinimum)
            let proposed = available * ratio
            let target = lower <= upper ? min(max(proposed, lower), upper) : min(max(proposed, nativeMinimum), nativeMaximum)
            let current = first.viewController.view.frame.size[keyPath: axis.lanes.length]
            (target == current ? nil : divider)?.setPosition(target, ofDividerAt: 0)
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        divider.resizeDuringTracking()
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let effective = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        return effective.insetBy(dx: splitView.isVertical ? -dividerHitHalo : 0, dy: splitView.isVertical ? 0 : -dividerHitHalo)
    }
}

private final class WorkbenchContainerView: NSView {
    var onAttach: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAttach?(unsafe window)
    }
}

final class WorkbenchSplitViewController<Pane: Hashable & Sendable, Content: View>: NSViewController {
    private final class Responder {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    private(set) var tree: SplitTree<Pane>
    private(set) var liveHosts: [Pane: NSHostingController<Content>] = [:]
    var onTreeChanged: (@MainActor (SplitTree<Pane>) -> Void)?
    var onFocusChanged: (@MainActor (Pane) -> Void)?

    fileprivate var contentBuilder: @MainActor (Pane) -> Content
    private let initialSize: CGSize
    private var sizes: [Pane: PanelSize] = [:]
    private var accessories: (top: [NSViewController], bottom: [NSViewController]) = ([], [])
    private var stack: NSStackView?
    private var rootController: NSViewController?
    private var animation: FramePacer?
    private var motionPolicy: Motion.Policy = .system
    private var motion = Motion()
    private var metrics: WorkbenchMetrics = .standard
    private var renderActivity: RenderActivity = .active
    private var staleHiddenHosts: Set<Pane> = []
    private var needsInitialLayout = false
    private var isPositioning = false
    private weak var attachedWindow: NSWindow?
    private var responderObservation: NSKeyValueObservation?
    private var windowObservation: WindowObservation?
    private var focusTask: Task<Void, Never>?
    private var pendingFocus: Pane?
    fileprivate private(set) var requestedFocus: Pane?
    private var reportedFocus: Pane?

    private var paneResponders: [Pane: Responder] = [:]

    init(tree: SplitTree<Pane>, initialSize: CGSize = PanelMetrics().fallbackSize, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.tree = tree
        self.initialSize = initialSize
        contentBuilder = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit {
        animation?.stop()
        focusTask?.cancel()
    }

    private var rootSplit: WorkbenchNodeSplitController? { rootController as? WorkbenchNodeSplitController }

    // --- [HIERARCHY]

    override func loadView() {
        let root = WorkbenchContainerView(frame: NSRect(origin: .zero, size: initialSize))
        root.onAttach = { [weak self] window in self?.attach(to: window) }
        view = root
        let container = NSStackView()
        container.orientation = .vertical
        container.distribution = .fill
        container.spacing = 0
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor), container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        stack = container
        rebuildHierarchy()
    }

    fileprivate func configure(sizes: [Pane: PanelSize], top: [NSViewController], bottom: [NSViewController], motion: Motion, metrics: WorkbenchMetrics) {
        let resized = self.sizes != sizes
        let reordered = top != accessories.top || bottom != accessories.bottom
        let chromeChanged = self.metrics != metrics
        self.sizes = sizes
        accessories = (top, bottom)
        self.motion = motion
        self.metrics = metrics
        switch (reordered, stack) {
        case (true, .some): updateAccessories()
        default: ()
        }
        switch (rootSplit, resized, chromeChanged) {
        case (let split?, true, _), (let split?, false, true):
            updateBranches(split, in: tree.root, sizes: resized ? sizes : nil, metrics: chromeChanged ? metrics : nil)
            (resized ? self : nil)?.applySplitPositions()
        default: break
        }
    }

    private func rebuildHierarchy() {
        stopAnimation()
        switch rootController {
        case let root?:
            root.view.removeFromSuperview()
            switch rootSplit {
            case let split?: detachItems(from: split)
            case nil: break
            }
            root.removeFromParent()
        case nil: break
        }
        rootController = tree.zoomedPane.map(hostController) ?? buildNode(tree.root)
        updateAccessories()
        needsInitialLayout = true
    }

    private func buildNode(_ node: SplitTree<Pane>.Node) -> NSViewController {
        switch node {
        case .empty: NSViewController()
        case .leaf(let pane): hostController(for: pane)
        case .split(let split): buildSplit(split)
        }
    }

    private func buildSplit(_ split: SplitTree<Pane>.Split) -> WorkbenchNodeSplitController {
        let items = [split.first, split.second].map { node in
            let item = NSSplitViewItem(viewController: buildNode(node))
            update(item, for: node, sizes: sizes)
            return item
        }
        let controller = WorkbenchNodeSplitController(axis: split.axis, metrics: metrics, items: items)
        controller.divider.onReset = { [weak self] in
            switch self {
            case let host?:
                host.equalizeSplitSizes(split.id)
                return true
            case nil: return false
            }
        }
        controller.divider.onCommit = { [weak self, weak controller] state in
            switch (self, controller) {
            case (let host?, let controller?): host.commitDivider(splitID: split.id, state: state, in: controller)
            default: break
            }
        }
        return controller
    }

    private func detachItems(from controller: NSSplitViewController) {
        controller.splitViewItems.forEach { item in
            switch item.viewController as? NSSplitViewController {
            case let split?: detachItems(from: split)
            case nil: break
            }
            controller.removeSplitViewItem(item)
        }
    }

    private func updateAccessories() {
        switch (stack, rootController) {
        case (let stack?, let layout?):
            let arranged = (accessories.top + [layout] + accessories.bottom).uniqued(on: ObjectIdentifier.init).filter { child in child.parent == nil || child.parent === self }
            let retained = Set(arranged.map(ObjectIdentifier.init))
            children.filter { child in !retained.contains(ObjectIdentifier(child)) }.forEach { child in
                child.view.removeFromSuperview()
                child.removeFromParent()
            }
            arranged.enumerated().forEach { index, child in
                let view = child.view
                let current = stack.arrangedSubviews
                switch (child.parent, current.indices.contains(index) && current[index] === view) {
                case (nil, _):
                    addChild(child)
                    view.translatesAutoresizingMaskIntoConstraints = false
                    stack.insertArrangedSubview(view, at: index)
                    view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                case (.some, false): stack.insertArrangedSubview(view, at: index)
                case (.some, true): break
                }
            }
        default: break
        }
    }

    func hostController(for pane: Pane) -> NSHostingController<Content> {
        switch liveHosts[pane] {
        case let host?:
            switch staleHiddenHosts.remove(pane) {
            case .some: host.rootView = contentBuilder(pane)
            case nil: break
            }
            return host
        case nil: return createHost(for: pane)
        }
    }

    private func createHost(for pane: Pane) -> NSHostingController<Content> {
        let host = NSHostingController(rootView: contentBuilder(pane))
        host.sizingOptions = []
        liveHosts[pane] = host
        return host
    }

    fileprivate func refreshVisibleHosts() {
        let visible = Set(tree.visiblePanes)
        liveHosts.forEach { pane, host in
            switch visible.contains(pane) ? Optional(pane) : nil {
            case let shown?:
                staleHiddenHosts.remove(shown)
                host.rootView = contentBuilder(shown)
            case nil: staleHiddenHosts.insert(pane)
            }
        }
    }

    // --- [FOCUS]

    fileprivate func requestFocus(_ pane: Pane?) {
        requestedFocus = pane
        pendingFocus = pane
        scheduleFocus()
    }

    private func attach(to window: NSWindow?) {
        attachedWindow = window
        switch window {
        case nil: stopAnimation()
        case .some: break
        }
        responderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.scheduleFocus() } }
        windowObservation = window.map { window in
            WindowObservation(for: window) { [weak self] event, state in
                switch event {
                case .becameKey, .didEndSheet: self?.scheduleFocus()
                case .willClose, .miniaturized: self?.stopAnimation()
                case .changedOcclusion where state.isOccluded: self?.stopAnimation()
                default: break
                }
            }
        }
        scheduleFocus()
    }

    private func scheduleFocus() {
        switch (focusTask, attachedWindow) {
        case (nil, .some): focusTask = Task { @MainActor [weak self] in self?.reconcileFocus() }
        default: break
        }
    }

    private func reconcileFocus() {
        defer { focusTask = nil }
        let responder = currentResponder()
        switch (attachedWindow, pendingFocus, needsInitialLayout) {
        case (let window?, let pane?, false) where window.isKeyWindow && window.attachedSheet == nil:
            let root = liveHosts[pane].map(\.view)
            switch root {
            case let root? where (unsafe root.window === window) && !root.isHiddenOrHasHiddenAncestor && !root.bounds.isEmpty:
                let restored =
                    responder == pane || FocusTrap.restoreResponder(paneResponders[pane]?.view, inside: root, in: window) || tabSlots(in: root).contains { slot in slot.focusContent(in: window) }
                    || FocusTrap.focusInitialTarget(inside: root, in: window) || (root.acceptsFirstResponder && FocusTrap.focus(root, in: window))
                pendingFocus = restored || currentResponder() != nil ? nil : pane
            default: break
            }
        default: break
        }
        let focused = currentResponder()
        switch (focused ?? requestedFocus).flatMap({ pane in liveHosts[pane] }) {
        case let host?: tabSlots(in: host.view).forEach { slot in slot.scheduleFocus() }
        case nil: break
        }
        switch (attachedWindow?.isKeyWindow, attachedWindow?.attachedSheet, pendingFocus, focused) {
        case (true?, nil, nil, let pane?) where pane != reportedFocus || pane != requestedFocus:
            reportedFocus = pane
            onFocusChanged?(pane)
        default: break
        }
    }

    private func currentResponder() -> Pane? {
        let match = FocusRestoreStack.unwrapResponder(attachedWindow?.firstResponder).flatMap { responder in
            liveHosts.first { _, host in host.isViewLoaded && (responder === host.view || responder.isDescendant(of: host.view)) }.map { pane, _ in (pane: pane, responder: responder) }
        }
        switch match {
        case let found?:
            switch paneResponders[found.pane]?.view {
            case let remembered? where remembered === found.responder: break
            default: paneResponders[found.pane] = Responder(found.responder)
            }
            return found.pane
        case nil: return nil
        }
    }

    private func tabSlots(in root: NSView) -> some Sequence<WorkbenchTabSlotView> {
        sequence(state: [root]) { pending -> NSView? in
            pending.popLast().map { view in
                switch view {
                case is WorkbenchTabSlotView: break
                default: pending.append(contentsOf: view.subviews.reversed())
                }
                return view
            }
        }.lazy.compactMap { $0 as? WorkbenchTabSlotView }
    }

    fileprivate func neighbor(of pane: Pane, toward direction: MoveCommandDirection) -> Pane? {
        let frames = OrderedDictionary(
            uniqueKeysWithValues: tree.visiblePanes.compactMap { candidate -> (Pane, CGRect)? in
                switch (liveHosts[candidate], attachedWindow) {
                case (let host?, let window?) where host.isViewLoaded:
                    let view = host.view
                    let frame = view.convert(view.bounds, to: nil)
                    return (unsafe view.window === window) && !view.isHiddenOrHasHiddenAncestor && !frame.isEmpty
                        ? (candidate, CGRect(x: frame.minX, y: -frame.maxY, width: frame.width, height: frame.height)) : nil
                default: return nil
                }
            })
        return switch frames[pane] {
        case .some: SplitTree.neighbor(of: pane, direction: direction, in: frames)
        case nil: tree.neighbor(of: pane, direction: direction)
        }
    }

    // --- [LAYOUT]

    func applyTree(_ updated: SplitTree<Pane>, motionPolicy: Motion.Policy = .system, animated: Bool = false) {
        self.motionPolicy = motionPolicy
        let previous = tree
        switch (updated == previous ? nil : updated, motionPolicy, animation) {
        case (nil, .disabled, .some):
            stopAnimation()
            applySplitPositions()
        case (nil, _, _): break
        case (let next?, _, _):
            stopAnimation()
            let keepsHierarchy = previous.hasSameTopology(as: next)
            let visible = next.visiblePanes
            pendingFocus = (pendingFocus ?? (keepsHierarchy ? nil : currentResponder())).flatMap { pane in visible.contains(pane) ? pane : nil }
            tree = next
            let retained = Set(next.leaves)
            liveHosts = liveHosts.filter { pane, _ in retained.contains(pane) }
            staleHiddenHosts = staleHiddenHosts.intersection(retained)
            paneResponders = paneResponders.filter { pane, _ in retained.contains(pane) }
            switch (isViewLoaded, keepsHierarchy) {
            case (true, true): resolvePositions(from: previous, animated: animated)
            case (true, false): rebuildHierarchy()
            case (false, _): break
            }
        }
    }

    func equalizeSplitSizes(_ splitID: UUID? = nil, animated: Bool = true) {
        let next = tree.equalized(splitID)
        switch next == tree {
        case false:
            applyTree(next, motionPolicy: motionPolicy, animated: animated)
            onTreeChanged?(next)
        case true: ()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        switch (needsInitialLayout, isPositioning, animation, rootSplit?.splitView.bounds.isEmpty) {
        case (true, false, nil, false?), (true, false, nil, nil):
            needsInitialLayout = false
            applySplitPositions()
        default: break
        }
        switch pendingFocus {
        case .some: scheduleFocus()
        case nil: break
        }
    }

    fileprivate func updateActivity(_ activity: RenderActivity) {
        renderActivity = activity
        switch activity {
        case .paused:
            switch animation {
            case .some:
                stopAnimation()
                applySplitPositions()
            case nil: break
            }
        case .active, .throttled: animation?.updateActivity(activity)
        }
    }

    private func resolvePositions(from previous: SplitTree<Pane>, animated: Bool) {
        let duration = motionPolicy == .reduced ? motion.reducedDuration : (metrics.splitResizeDuration ?? motion.panelOpenDuration)
        let curve = motion.decelerateCurve
        let screen = animated && motionPolicy != .disabled && !renderActivity.isPaused && duration > 0 ? (unsafe view.window)?.screen : nil
        switch screen {
        case let screen?:
            let pacer = FramePacer(activity: renderActivity) { [weak self] tick in
                let progress = min(max(tick.elapsed / duration, 0), 1)
                self?.applySplitPositions(from: previous, progress: curve.value(at: progress))
                switch progress {
                case 1...: self?.stopAnimation()
                default: break
                }
            }
            animation = pacer
            pacer.attach(to: screen)
        case nil: applySplitPositions()
        }
    }

    private func stopAnimation() {
        animation?.stop()
        animation = nil
    }

    private func applySplitPositions(from previous: SplitTree<Pane>? = nil, progress: Double = 1) {
        switch (rootSplit, isPositioning) {
        case (let controller?, false):
            isPositioning = true
            position(tree.root, previous: previous?.root, in: controller, progress: progress)
            isPositioning = false
        default: break
        }
    }

    private func position(_ node: SplitTree<Pane>.Node, previous: SplitTree<Pane>.Node?, in controller: NSViewController, progress: Double) {
        switch (node, controller as? WorkbenchNodeSplitController) {
        case (.split(let split), let host?):
            let prior: SplitTree<Pane>.Split? =
                switch previous {
                case .split(let node) where node.id == split.id: node
                default: nil
                }
            let collapsed: Int? =
                switch split.collapsedBranch {
                case .first: 0
                case .second: 1
                case nil: nil
                }
            let start = prior?.ratio ?? split.ratio
            host.position(at: start + (split.ratio - start) * progress, collapsing: collapsed)
            host.prefer(split.ratio)
            position(split.first, previous: prior?.first, in: host.splitViewItems[0].viewController, progress: progress)
            position(split.second, previous: prior?.second, in: host.splitViewItems[1].viewController, progress: progress)
        default: break
        }
    }

    private func updateBranches(_ controller: WorkbenchNodeSplitController, in node: SplitTree<Pane>.Node, sizes: [Pane: PanelSize]?, metrics: WorkbenchMetrics?) {
        switch node {
        case .split(let split):
            metrics.map(controller.updateMetrics) ?? ()
            zip(controller.splitViewItems, [split.first, split.second]).forEach { item, child in
                sizes.map { update(item, for: child, sizes: $0) } ?? ()
                (item.viewController as? WorkbenchNodeSplitController).map { nested in updateBranches(nested, in: child, sizes: sizes, metrics: metrics) } ?? ()
            }
        case .empty, .leaf: break
        }
    }

    private func update(_ item: NSSplitViewItem, for node: SplitTree<Pane>.Node, sizes: [Pane: PanelSize]) {
        let size =
            switch node {
            case .leaf(let pane): sizes[pane]
            case .split, .empty: nil as PanelSize?
            }
        item.minimumThickness = size?.minimum ?? NSSplitViewItem.unspecifiedDimension
        item.maximumThickness = size?.maximum ?? NSSplitViewItem.unspecifiedDimension
        item.holdingPriority = size?.holdingPriority.map(NSLayoutConstraint.Priority.init(rawValue:)) ?? .defaultLow
        item.canCollapse = size?.isCollapsible ?? false
        item.canCollapseFromWindowResize = size?.collapsesWithWindow ?? item.canCollapse
        item.isSpringLoaded = item.canCollapse
    }

    private func commitDivider(splitID: UUID, state: WorkbenchDividerSplitView.DividerState, in controller: WorkbenchNodeSplitController) {
        let available = controller.availableExtent
        let collapsed: SplitTree<Pane>.Branch? =
            switch state.collapsedIndex {
            case 0: .first
            case 1: .second
            default: nil
            }
        switch (available, isPositioning, needsInitialLayout) {
        case (0..., false, false) where available > 0:
            let ratio = state.extent / available
            let next = tree.resizing(splitID: splitID, ratio: ratio, collapsedBranch: collapsed)
            switch next == tree {
            case false:
                stopAnimation()
                tree = next
                switch collapsed {
                case nil where !SplitTree<Pane>.ratioLimits.contains(ratio): applySplitPositions()
                case nil: controller.prefer(ratio)
                case .first, .second: break
                }
                onTreeChanged?(next)
            case true: ()
            }
        default: break
        }
    }
}

struct WorkbenchRepresentable<Pane: Hashable & Sendable, Content: View>: NSViewControllerRepresentable {
    let tree: SplitTree<Pane>
    let activePane: Pane?
    let motionPolicy: Motion.Policy
    let renderActivity: RenderActivity
    let motion: Motion
    let metrics: WorkbenchMetrics
    let initialSize: CGSize
    let sizes: [Pane: PanelSize]
    let top: [NSViewController]
    let bottom: [NSViewController]
    let window: WorkbenchWindow<Pane>
    let onTreeChanged: @MainActor (SplitTree<Pane>) -> Void
    let onFocusChanged: @MainActor (Pane) -> Void
    let content: @MainActor (Pane) -> Content

    func makeNSViewController(context: Context) -> WorkbenchSplitViewController<Pane, ScopedHostedContent<Content>> {
        let environment = context.environment
        let controller = WorkbenchSplitViewController(tree: tree, initialSize: initialSize) { pane in ScopedHostedContent(content: content(pane), environment: environment) }
        window.neighbor = { [weak controller] pane, direction in controller?.neighbor(of: pane, toward: direction) }
        window.requestFocus = { [weak controller] pane in controller?.requestFocus(pane) }
        updateNSViewController(controller, context: context)
        return controller
    }

    func updateNSViewController(_ controller: WorkbenchSplitViewController<Pane, ScopedHostedContent<Content>>, context: Context) {
        let environment = context.environment
        controller.onTreeChanged = onTreeChanged
        controller.onFocusChanged = onFocusChanged
        controller.updateActivity(renderActivity)
        controller.contentBuilder = { pane in ScopedHostedContent(content: content(pane), environment: environment) }
        controller.applyTree(tree, motionPolicy: motionPolicy, animated: context.transaction.animation != nil && !context.transaction.disablesAnimations)
        controller.configure(sizes: sizes, top: top, bottom: bottom, motion: motion, metrics: metrics)
        controller.refreshVisibleHosts()
        (activePane == controller.requestedFocus ? nil : controller)?.requestFocus(activePane)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FocusTrap {
    static func restoreResponder(_ responder: NSView?, inside root: NSView, in window: NSWindow) -> Bool {
        switch responder {
        case let view? where (view === root || view.isDescendant(of: root)) && FocusRestoreStack.canRestore(view, in: window):
            window.makeFirstResponder(view) && containsResponder(window.firstResponder, inside: root)
        default: false
        }
    }
}
