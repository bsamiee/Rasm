internal import AppKit
internal import CasePathsCore
internal import Color
internal import ColorUI
internal import Desktop
internal import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class WorkbenchHosts<Pane: Hashable> {
    var neighbor: ((Pane, MoveCommandDirection) -> Pane?)?
    var requestFocus: ((Pane) -> Void)?
}

private final class WorkbenchContainerView: NSView {
    var onAttach: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAttach?(unsafe window)
    }
}

final class WorkbenchSplitViewController<Pane: Hashable & Sendable, Content: View>: NSViewController {
    fileprivate struct Look: Equatable {
        var sizes: [Pane: WorkbenchPaneSize] = [:]
        var divider = SplitDividerStyle()
    }

    private(set) var tree: SplitTree<Pane>
    private(set) var liveHosts: [Pane: NSHostingController<HostedContent<Content>>] = [:]
    var onTreeChanged: (@MainActor (SplitTree<Pane>) -> Void)?

    fileprivate var contentBuilder: @MainActor (Pane) -> Content
    fileprivate var environment: EnvironmentValues
    fileprivate private(set) lazy var focus = WorkbenchPaneFocus<Pane> { [weak self] in
        self?.liveHosts.compactMapValues { host in host.isViewLoaded ? host.view : nil } ?? [:]
    } whenSettled: { [weak self] in
        self?.needsInitialLayout == false
    }

    fileprivate var look = Look() { didSet { applySplitPositions(refreshing: look) } }
    private var rootController: NSViewController?
    private var animation: FramePacer?
    private var renderActivity = RenderActivity.active
    private var needsInitialLayout = false
    private var isPositioning = false
    private var windowObservation: WindowObservation?

    init(tree: SplitTree<Pane>, environment: EnvironmentValues = EnvironmentValues(), @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.tree = tree
        self.environment = environment
        contentBuilder = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { animation?.stop() }

    private var rootSplit: SplitBranchController? { rootController as? SplitBranchController }

    // --- [MOUNTING]

    override func loadView() {
        let root = WorkbenchContainerView(frame: NSRect(origin: .zero, size: environment.theme.panels.fallbackSize))
        root.onAttach = { [weak self] window in self?.attach(to: window) }
        view = root
        rebuildHierarchy()
    }

    fileprivate func retire() {
        (animation, windowObservation, onTreeChanged) = (nil, nil, nil)
        focus.detach()
        bridge([], to: nil)
        (view as? WorkbenchContainerView)?.onAttach = nil
        rootSplit?.disconnect()
    }

    private func attach(to window: NSWindow?) {
        switch window {
        case let window?:
            windowObservation = WindowObservation(for: window) { [weak self] event, state in
                switch event {
                case .becameKey, .didEndSheet: self?.focus.schedule()
                case .willClose, .miniaturized: self?.settle()
                case .changedOcclusion where state.isOccluded: self?.settle()
                default: return
                }
            }
        case nil:
            windowObservation = nil
            settle()
        }
        focus.attach(to: window)
    }

    // --- [HIERARCHY]

    private func rebuildHierarchy() {
        animation = nil
        rootController?.view.removeFromSuperview()
        rootSplit?.disconnect()
        rootController?.removeFromParent()
        let root: NSViewController = tree.zoomedPane.map(hostController) ?? buildNode(tree.root)
        addChild(root)
        root.view.translatesAutoresizingMaskIntoConstraints = true
        root.view.autoresizingMask = [.width, .height]
        root.view.frame = view.bounds
        view.addSubview(root.view)
        rootController = root
        needsInitialLayout = true
    }

    private func buildNode(_ node: SplitTree<Pane>.Node) -> NSViewController {
        switch node {
        case .empty: NSHostingController(rootView: SwiftUI.Color.clear)
        case .leaf(let pane): hostController(for: pane)
        case .split(let split): buildSplit(split)
        }
    }

    private func buildSplit(_ split: SplitTree<Pane>.Split) -> SplitBranchController {
        let items = SplitTree<Pane>.Branch.allCases.map { branch in
            let node = split[branch]
            let item = NSSplitViewItem(viewController: buildNode(node))
            update(item, for: node)
            return item
        }
        return SplitBranchController(
            axis: split.axis, style: look.divider, items: items, reset: { [weak self, id = split.id] in self?.equalizeSplitSizes(id) },
            commit: { [weak self, id = split.id] controller, placement in self?.commitDivider(id, at: placement, in: controller) })
    }

    private func update(_ item: NSSplitViewItem, for node: SplitTree<Pane>.Node) {
        func thickness(_ value: CGFloat?) -> CGFloat { value.flatMap { $0.isFinite ? max(0, $0) : nil } ?? NSSplitViewItem.unspecifiedDimension }
        let size = node.leaf.flatMap { look.sizes[$0] } ?? WorkbenchPaneSize()
        let priority = size.holdingPriority.rawValue
        item.assign(thickness(size.thickness?.lowerBound), to: \.minimumThickness)
        item.assign(thickness(size.thickness?.upperBound), to: \.maximumThickness)
        item.assign(thickness(size.automaticMaximum), to: \.automaticMaximumThickness)
        let holding: NSLayoutConstraint.Priority = priority.isFinite ? .init(rawValue: priority[within: 1...NSLayoutConstraint.Priority.required.rawValue]) : .defaultLow
        item.assign(holding, to: \.holdingPriority)
        item.assign(size.isCollapsible, to: \.canCollapse)
        item.assign(size.collapsesWithWindow ?? size.isCollapsible, to: \.canCollapseFromWindowResize)
        item.assign(size.isSpringLoaded ?? size.isCollapsible, to: \.isSpringLoaded)
    }

    // --- [HOSTS]

    func hostController(for pane: Pane) -> NSHostingController<HostedContent<Content>> {
        liveHosts[pane]
            ?? {
                let host = NSHostingController(rootView: HostedContent(contentBuilder(pane), environment: environment))
                host.sizingOptions = []
                host.sceneBridgingOptions = []
                liveHosts[pane] = host
                return host
            }()
    }

    fileprivate func refreshVisibleHosts(bridging options: NSHostingSceneBridgingOptions, of active: Pane?, transaction: Transaction) {
        tree.visiblePanes.forEach { pane in liveHosts[pane]?.rootView.update(contentBuilder(pane), environment: environment, transaction: transaction) }
        bridge(options, to: active)
    }

    private func bridge(_ options: NSHostingSceneBridgingOptions, to active: Pane?) { liveHosts.forEach { pane, host in host.assign(pane == active ? options : [], to: \.sceneBridgingOptions) } }

    fileprivate func neighbor(of pane: Pane, toward direction: MoveCommandDirection) -> Pane? {
        let frames = OrderedDictionary(uniqueKeysWithValues: tree.visiblePanes.compactMap { candidate in frame(of: candidate).map { (candidate, $0) } })
        return frames[pane] == nil ? tree.neighbor(of: pane, direction: direction) : SplitTree.neighbor(of: pane, direction: direction, in: frames)
    }

    private func frame(of pane: Pane) -> CGRect? {
        liveHosts[pane].flatMap { host in host.isViewLoaded ? host.view : nil }.flatMap { view in
            let frame = view.convert(view.bounds, to: nil)
            return focus.window != nil && (unsafe view.window) === focus.window && !view.isHiddenOrHasHiddenAncestor && !frame.isEmpty
                ? CGRect(x: frame.minX, y: -frame.maxY, width: frame.width, height: frame.height) : nil
        }
    }

    // --- [LAYOUT]

    func applyTree(_ updated: SplitTree<Pane>, animated: Bool = false, onChange: (@MainActor (SplitTree<Pane>) -> Void)? = nil) {
        switch updated {
        case tree where environment.motionPolicy == .disabled: settle()
        case tree: return
        default:
            replaceTree(with: updated, animated: animated)
            onChange?(updated)
        }
    }

    func equalizeSplitSizes(_ splitID: SplitTree<Pane>.Split.ID? = nil, animated: Bool = true) { applyTree(tree.equalized(splitID), animated: animated, onChange: onTreeChanged) }

    override func viewDidLayout() {
        super.viewDidLayout()
        let initial = needsInitialLayout && animation == nil && !isPositioning && rootSplit?.splitView.bounds.isEmpty != true
        needsInitialLayout = needsInitialLayout && !(initial && (rootSplit == nil || applySplitPositions()))
        focus.layoutChanged()
    }

    fileprivate func updateActivity(_ activity: RenderActivity) {
        renderActivity = activity
        switch activity {
        case .paused: settle()
        case .active, .throttled: animation?.activity = activity
        }
    }

    private func replaceTree(with next: SplitTree<Pane>, animated: Bool) {
        let previous = tree
        let keepsHierarchy = previous.hasSameTopology(as: next)
        let retained = Set(next.leaves)
        animation = nil
        focus.retain(retained, visible: next.visiblePanes, keepsHierarchy: keepsHierarchy)
        tree = next
        Set(liveHosts.keys).subtracting(retained).forEach { pane in liveHosts.removeValue(forKey: pane)?.assign([], to: \.sceneBridgingOptions) }
        switch (isViewLoaded, keepsHierarchy) {
        case (true, true): resolvePositions(from: previous, animated: animated)
        case (true, false): rebuildHierarchy()
        case (false, _): return
        }
    }

    @discardableResult private func settle() -> Bool { animation.take() != nil && applySplitPositions() }

    private func resolvePositions(from previous: SplitTree<Pane>, animated: Bool) {
        let (motion, motionPolicy) = (environment.theme.motion, environment.motionPolicy)
        let duration = motionPolicy == .reduced ? motion.reducedDuration : look.divider.metrics.duration(or: motion.panelOpenDuration)
        switch animated && motionPolicy != .disabled && !renderActivity.isPaused && duration > 0 ? (unsafe view.window)?.screen : nil {
        case let screen?:
            let pacer = FramePacer(activity: renderActivity) { [weak self] tick in
                let progress = (tick.elapsed / duration)[within: 0...1]
                self?.applySplitPositions(from: previous, progress: motion.decelerateCurve.value(at: progress))
                self?.animation = progress >= 1 ? nil : self?.animation
            }
            animation = pacer
            pacer.attach(to: .screen(screen))
        case nil: applySplitPositions()
        }
    }

    @discardableResult private func applySplitPositions(from previous: SplitTree<Pane>? = nil, progress: Double = 1, refreshing look: Look? = nil) -> Bool {
        func position(_ split: SplitTree<Pane>.Split, previous: SplitTree<Pane>.Node?, in host: SplitBranchController) {
            let prior = previous?.split.flatMap { $0.id == split.id ? $0 : nil }
            let start = prior?.ratio ?? split.ratio
            let branches = zip(host.splitViewItems, SplitTree<Pane>.Branch.allCases)
            host.divider.assign(look?.divider, to: \.style)
            branches.lazy.filter { _ in look != nil }.forEach { item, branch in self.update(item, for: split[branch]) }
            host.position(at: start + (split.ratio - start) * progress, collapsing: split.collapsedBranch.flatMap { SplitTree<Pane>.Branch.allCases.firstIndex(of: $0) })
            host.prefer(split.ratio)
            branches.compactMap { item, branch in (item.viewController as? SplitBranchController).flatMap { child in split[branch].split.map { ($0, prior?[branch], child) } } }.forEach {
                split, previous, child in position(split, previous: previous, in: child)
            }
        }
        switch (rootSplit, tree.root.split) {
        case (let controller?, let root?) where !isPositioning:
            isPositioning = true
            position(root, previous: previous?.root, in: controller)
            isPositioning = false
            return true
        case (_, _): return false
        }
    }

    private func commitDivider(_ splitID: SplitTree<Pane>.Split.ID, at placement: SplitDividerView.Placement, in controller: SplitBranchController) {
        let available = controller.availableExtent
        let ratio = available > 0 ? placement.extent / available : 0
        let branches = SplitTree<Pane>.Branch.allCases
        let collapsed = placement.collapsedIndex.flatMap { branches.indices.contains($0) ? branches[$0] : nil }
        let ready = available > 0 && !isPositioning && !needsInitialLayout
        switch ready ? tree.resizing(splitID: splitID, ratio: ratio, collapsedBranch: collapsed) : tree {
        case tree: return
        case let next:
            animation = nil
            tree = next
            defer { onTreeChanged?(next) }
            switch (collapsed, ratio) {
            case (.some, _): return
            case (nil, SplitTree<Pane>.ratioLimits): controller.prefer(ratio)
            case (nil, _): applySplitPositions()
            }
        }
    }
}

struct WorkbenchRepresentable<Pane: Hashable & Sendable, Content: View>: NSViewControllerRepresentable {
    let tree: SplitTree<Pane>
    let activePane: Pane?
    let sizes: [Pane: WorkbenchPaneSize]
    let hostsTabs: Bool
    let hosts: WorkbenchHosts<Pane>
    let onUpdate: @MainActor () -> Void
    let onTreeChanged: @MainActor (SplitTree<Pane>) -> Void
    let onFocusChanged: @MainActor (Pane) -> Void
    let content: @MainActor (Pane) -> Content

    func makeNSViewController(context: Context) -> WorkbenchSplitViewController<Pane, Content> {
        let controller = WorkbenchSplitViewController(tree: tree, environment: context.environment, content: content)
        hosts.neighbor = { [weak controller] pane, direction in controller?.neighbor(of: pane, toward: direction) }
        hosts.requestFocus = { [weak controller] pane in controller?.focus.request(pane) }
        return controller
    }

    func updateNSViewController(_ controller: WorkbenchSplitViewController<Pane, Content>, context: Context) {
        let environment = context.environment
        let (theme, transaction) = (environment.theme, context.transaction)
        let configuration = environment.workbenchConfiguration
        let requested = configuration.sceneBridging
        let resting = configuration.dividerColor ?? theme.colors[.border]
        let active = environment.suppressesPointerHover ? resting : configuration.activeDividerColor ?? theme.colors[.borderAccent]
        onUpdate()
        controller.onTreeChanged = onTreeChanged
        controller.focus.onChange = onFocusChanged
        controller.contentBuilder = content
        controller.environment = environment
        controller.environment.workbenchConfiguration.sceneBridging = hostsTabs ? requested : []
        controller.updateActivity(environment.renderActivity)
        controller.assign(
            .init(
                sizes: sizes,
                divider: SplitDividerStyle(
                    metrics: environment.workbenchMetrics.divider, dividerStyle: configuration.dividerStyle, feedback: configuration.dividerFeedback, help: configuration.dividerHelp,
                    resting: resting.color(in: environment), active: active.color(in: environment), locale: environment.locale)), to: \.look)
        controller.applyTree(tree, animated: transaction.animation != nil && !transaction.disablesAnimations)
        controller.refreshVisibleHosts(bridging: hostsTabs ? [] : requested, of: activePane, transaction: transaction)
        controller.focus.request(activePane)
    }

    static func dismantleNSViewController(_ controller: WorkbenchSplitViewController<Pane, Content>, coordinator _: Void) { controller.retire() }
}

@MainActor private final class WorkbenchPaneFocus<Pane: Hashable & Sendable> {
    private struct Responder { weak var view: NSView? }

    var onChange: (@MainActor (Pane) -> Void)?
    private(set) weak var window: NSWindow?
    private(set) var requested: Pane?
    private let roots: @MainActor () -> [Pane: NSView]
    private let isSettled: @MainActor () -> Bool
    private var pending: Pane?
    private var reported: Pane?
    private var remembered: [Pane: Responder] = [:]
    private var responderObservation: NSKeyValueObservation?
    private var task: Task<Void, any Error>?

    init(roots: @escaping @MainActor () -> [Pane: NSView], whenSettled isSettled: @escaping @MainActor () -> Bool) { (self.roots, self.isSettled) = (roots, isSettled) }

    isolated deinit { task?.cancel() }

    // --- [REQUESTS]

    func attach(to window: NSWindow?) {
        self.window = window
        responderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.schedule() } }
        schedule()
    }

    func detach() {
        task.take()?.cancel()
        (window, responderObservation, onChange, pending) = (nil, nil, nil, nil)
    }

    func request(_ pane: Pane?) {
        let changed = exchange(&requested, with: pane) != pane
        pending = changed ? pane : pending
        schedule(when: changed)
    }

    func retain(_ panes: Set<Pane>, visible: [Pane], keepsHierarchy: Bool) {
        pending = (pending ?? (keepsHierarchy ? nil : focused(in: roots()))).flatMap { pane in visible.contains(pane) ? pane : nil }
        remembered = remembered.filter { pane, _ in panes.contains(pane) }
    }

    func layoutChanged() { schedule(when: pending != nil) }

    func schedule(when requested: Bool = true) { task = task ?? (requested && window != nil ? Task.queued { [weak self] in self?.reconcile() } : nil) }

    // --- [RESOLUTION]

    private func reconcile() {
        task = nil
        let roots = roots()
        let focusedPane = focused(in: roots)
        let current: Pane?
        switch (window, pending, pending.flatMap { roots[$0] }) {
        case (let window?, let pane?, let root?) where isSettled() && FocusTrap.inputWindow(for: root) === window:
            current = focusedPane == pane || restore(pane, in: root, of: window) ? pane : focused(in: roots)
            pending = current == nil ? pane : nil
        default: current = focusedPane
        }
        (current ?? requested).flatMap { roots[$0] }.map(Self.tabSlots)?.forEach { slot in slot.scheduleFocus() }
        switch current {
        case let pane? where window?.isKeyWindow == true && window?.attachedSheet == nil && pending == nil && (pane != reported || pane != requested):
            reported = pane
            onChange?(pane)
        default: return
        }
    }

    private func restore(_ pane: Pane, in root: NSView, of window: NSWindow) -> Bool {
        FocusTrap.restoreResponder(remembered[pane]?.view, inside: root, in: window) || Self.tabSlots(in: root).contains { slot in slot.focusContent(in: window) }
            || FocusTrap.focusInitialTarget(inside: root, in: window) || (root.acceptsFirstResponder && FocusTrap.focus(root, in: window))
    }

    private func focused(in roots: [Pane: NSView]) -> Pane? {
        FocusRestoreStack.unwrapResponder(window?.firstResponder).flatMap { responder in
            roots.first { _, root in responder === root || responder.isDescendant(of: root) }.map { pane, _ in
                remembered[pane] = Responder(view: responder)
                return pane
            }
        }
    }

    private static func tabSlots(in root: NSView) -> some Sequence<WorkbenchTabSlotView> {
        FocusTrap.views(in: root, stoppingAt: { $0 is WorkbenchTabSlotView }).lazy.compactMap { $0 as? WorkbenchTabSlotView }
    }
}

private struct SplitDividerStyle: Equatable {
    var metrics = WorkbenchMetrics.Divider()
    var dividerStyle: NSSplitView.DividerStyle = .thin
    var feedback: NSHapticFeedbackManager.FeedbackPattern?
    var help: LocalizedStringResource?
    var resting: PerceptualColor?
    var active: PerceptualColor?
    var locale = Locale.current
}

private final class SplitDividerView: NSSplitView, NSGestureRecognizerDelegate {
    struct Placement: Equatable {
        let extent: CGFloat
        let collapsedIndex: Int?
    }

    fileprivate weak var branch: SplitBranchController?

    var style = SplitDividerStyle() {
        didSet {
            assign(style.dividerStyle, to: \.dividerStyle)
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
    }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool { ownsDivider(at: event.locationInWindow) }
    func gestureRecognizer(_: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool { ownsDivider(at: convert(touch.location(in: self), to: nil)) }
    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { other.view === self }

    func dividerMoved() {
        followPointer()
        let after = branch?.placement
        let changed = pull != nil && after != nil && pull?.collapsedIndex != after?.collapsedIndex
        pull?.collapsedIndex = after?.collapsedIndex
        switch (pull, after, style.feedback) {
        case (.some, .some, let pattern?) where changed: NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        default: return
        }
    }

    private func ownsDivider(at location: NSPoint) -> Bool { unsafe superview.map { hitTest($0.convert(location, from: nil)) === self } ?? false }

    @objc private func resetDivider() { branch?.reset() }

    @objc private func trackDivider(_ press: NSPressGestureRecognizer) {
        switch press.state {
        case .began: pull = branch?.placement.map { ($0, $0.collapsedIndex) }
        case .ended: commit(from: pull.take()?.initial)
        case .cancelled, .failed:
            let previous = pull.take()?.initial
            branch?.restore(previous)
        default: return
        }
    }

    @discardableResult private func commit(from previous: Placement?) -> Bool {
        switch (branch, previous, branch?.placement) {
        case (let branch?, let before?, let after?) where before != after:
            branch.commit(branch, after)
            return true
        default: return false
        }
    }

    // --- [POINTER]

    private var grabArea: NSRect {
        let axis: Axis = isVertical ? .horizontal : .vertical
        let edge = arrangedSubviews.lazy.map { view in view.frame.origin[axis] + view.frame.size[axis] }.min() ?? 0
        let (start, length) = (edge - style.metrics.halo, dividerThickness + 2 * style.metrics.halo)
        let (x, y) = axis.oriented(start, 0)
        let (width, height) = axis.oriented(length, bounds.size[axis.dimensions.cross])
        return NSRect(x: x, y: y, width: width, height: height)
    }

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

    private func followPointer() {
        let area = grabArea
        pointedArea =
            pointedArea.flatMap { $0.rect == area ? $0 : nil }
            ?? {
                isPointed = (unsafe window).map { window in window.isKeyWindow && area.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
                trackingAreas.filter { $0 === pointedArea }.forEach(removeTrackingArea)
                let next = NSTrackingArea(rect: area, options: [.activeInKeyWindow, .mouseEnteredAndExited, .enabledDuringMouseDrag, isPointed ? .assumeInside : []], owner: self, userInfo: nil)
                addTrackingArea(next)
                return next
            }()
    }

    // --- [ACCESSIBILITY]

    override func accessibilityPerformIncrement() -> Bool { adjustByAccessibility(1) }
    override func accessibilityPerformDecrement() -> Bool { adjustByAccessibility(-1) }

    private func describe() {
        let reset = LocalizedStringResource.resetSplit.resolved(in: style.locale)
        setAccessibilityHelp((style.help ?? LocalizedStringResource("Windowing.SplitDivider.Hint", bundle: .module)).resolved(in: style.locale))
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: reset) { [weak self] in MainActor.assumeIsolated { self?.branch?.reset() != nil } }])
    }

    private func adjustByAccessibility(_ direction: CGFloat) -> Bool {
        switch (branch, branch?.placement, pull) {
        case (let branch?, let before?, nil):
            let extent = before.extent + max(1, branch.availableExtent * style.metrics.step) * direction
            setPosition(extent, ofDividerAt: 0)
            return commit(from: before)
        default: return false
        }
    }
}

private final class SplitBranchController: NSSplitViewController {
    let divider = SplitDividerView()
    private var axis: LayoutAxis { divider.isVertical ? .horizontal : .vertical }
    fileprivate let reset: @MainActor () -> Void
    fileprivate let commit: @MainActor (SplitBranchController, SplitDividerView.Placement) -> Void

    init(
        axis: LayoutAxis, style: SplitDividerStyle, items: [NSSplitViewItem], reset: @escaping @MainActor () -> Void,
        commit: @escaping @MainActor (SplitBranchController, SplitDividerView.Placement) -> Void
    ) {
        self.reset = reset
        self.commit = commit
        super.init(nibName: nil, bundle: nil)
        divider.branch = self
        divider.isVertical = axis == .horizontal
        divider.style = style
        divider.installGestures()
        splitView = divider
        splitViewItems = items
    }

    required init?(coder _: NSCoder) { nil }

    var availableExtent: CGFloat { max(0, divider.bounds.size[keyPath: axis.length] - divider.dividerThickness) }
    private var firstExtent: CGFloat { splitViewItems.first?.viewController.view.frame.size[keyPath: axis.length] ?? 0 }
    fileprivate var placement: SplitDividerView.Placement? { splitViewItems.isEmpty ? nil : .init(extent: firstExtent, collapsedIndex: splitViewItems.firstIndex(where: \.isCollapsed)) }

    func disconnect() {
        divider.branch = nil
        splitViewItems.forEach { item in
            (item.viewController as? SplitBranchController)?.disconnect()
            removeSplitViewItem(item)
        }
    }

    func prefer(_ ratio: CGFloat) { zip(splitViewItems, [ratio, 1 - ratio]).forEach { item, share in item.assign(share, to: \.preferredThicknessFraction) } }

    func position(at ratio: Double, collapsing index: Int?) {
        collapse(index)
        let available = availableExtent
        let items = splitViewItems
        let extent = items.count == 2 && available > 0 && !items.contains(where: \.isCollapsed) ? extent(at: ratio, in: available, items: items) : nil
        setExtent(extent)
    }

    @discardableResult private func setExtent(_ proposed: CGFloat?) -> CGFloat {
        let current = firstExtent
        switch proposed {
        case let extent? where current != extent:
            divider.setPosition(extent, ofDividerAt: 0)
            return firstExtent
        case .some, nil: return current
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        divider.dividerMoved()
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let effective = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        let axis: Axis = splitView.isVertical ? .horizontal : .vertical
        let (dx, dy) = axis.oriented(-divider.style.metrics.halo, 0)
        return effective.insetBy(dx: dx, dy: dy)
    }

    fileprivate func restore(_ placement: SplitDividerView.Placement?) {
        switch placement {
        case let previous?:
            collapse(previous.collapsedIndex)
            setExtent(previous.collapsedIndex == nil ? previous.extent : nil)
        case nil: return
        }
    }

    private func collapse(_ index: Int?) {
        let items = splitViewItems
        let target = index.flatMap { items.indices.contains($0) && items[$0].canCollapse ? items[$0] : nil }
        items.filter { $0 !== target && $0.isCollapsed }.forEach { $0.isCollapsed = false }
        target?.assign(true, to: \.isCollapsed)
    }

    private func extent(at ratio: Double, in available: CGFloat, items: [NSSplitViewItem]) -> CGFloat {
        let limits = items.map { item in
            let unspecified = NSSplitViewItem.unspecifiedDimension
            return (least: item.minimumThickness == unspecified ? 0 : item.minimumThickness, most: item.maximumThickness == unspecified ? .infinity : item.maximumThickness)
        }
        let native = (lower: divider.minPossiblePositionOfDivider(at: 0), upper: divider.maxPossiblePositionOfDivider(at: 0))
        let lower = max(native.lower, limits[0].least, available - limits[1].most)
        let upper = min(native.upper, limits[0].most, available - limits[1].least)
        let (least, most) = lower <= upper ? (lower, upper) : native
        return min(max(available * ratio, least), most)
    }
}
