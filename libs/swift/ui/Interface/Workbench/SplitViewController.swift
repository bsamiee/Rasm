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
        var motion = Motion()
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

    private let initialSize: CGSize
    private var look = Look()
    private var rootController: NSViewController?
    private var animation: FramePacer? { didSet { oldValue?.stop() } }
    private var motionPolicy = Motion.Policy.system
    private var renderActivity = RenderActivity.active
    private var needsInitialLayout = false
    private var isPositioning = false
    private var windowObservation: WindowObservation?

    init(tree: SplitTree<Pane>, environment: EnvironmentValues = EnvironmentValues(), @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.tree = tree
        self.environment = environment
        initialSize = environment.theme.panels.fallbackSize
        contentBuilder = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { animation?.stop() }

    private var rootSplit: SplitBranchController? { rootController as? SplitBranchController }

    // --- [MOUNTING]

    override func loadView() {
        let root = WorkbenchContainerView(frame: NSRect(origin: .zero, size: initialSize))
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
        case .some: ()
        case nil: settle()
        }
        windowObservation = window.map { window in
            WindowObservation(for: window) { [weak self] event, state in
                switch event {
                case .becameKey, .didEndSheet: self?.focus.schedule()
                case .willClose, .miniaturized: self?.settle()
                case .changedOcclusion where state.isOccluded: self?.settle()
                default: ()
                }
            }
        }
        focus.attach(to: window)
    }

    // --- [HIERARCHY]

    fileprivate func configure(_ next: Look) {
        let previous = look
        look = next
        switch rootSplit {
        case let split? where previous.sizes != next.sizes || previous.divider != next.divider:
            updateBranches(split, in: tree.root)
            applySplitPositions()
        case .some, nil: ()
        }
    }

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
        let items = [split.first, split.second].map { node in
            let item = NSSplitViewItem(viewController: buildNode(node))
            update(item, for: node)
            return item
        }
        return SplitBranchController(
            axis: split.axis, style: look.divider, items: items, reset: { [weak self, id = split.id] in self?.equalizeSplitSizes(id) },
            commit: { [weak self, id = split.id] controller, placement in self?.commitDivider(id, at: placement, in: controller) })
    }

    private func updateBranches(_ controller: SplitBranchController, in node: SplitTree<Pane>.Node) {
        controller.divider.style = look.divider
        switch node {
        case .split(let split):
            zip(controller.splitViewItems, [split.first, split.second]).forEach { item, child in
                update(item, for: child)
                switch item.viewController {
                case let nested as SplitBranchController: updateBranches(nested, in: child)
                default: ()
                }
            }
        case .empty, .leaf: ()
        }
    }

    private func update(_ item: NSSplitViewItem, for node: SplitTree<Pane>.Node) {
        let size = node.leaf.flatMap { pane in look.sizes[pane] }
        item.minimumThickness = size?.minimum ?? NSSplitViewItem.unspecifiedDimension
        item.maximumThickness = size?.maximum ?? NSSplitViewItem.unspecifiedDimension
        item.holdingPriority = size?.holdingPriority.map(NSLayoutConstraint.Priority.init(rawValue:)) ?? .defaultLow
        item.canCollapse = size?.isCollapsible ?? false
        item.canCollapseFromWindowResize = size?.collapsesWithWindow ?? item.canCollapse
        item.isSpringLoaded = item.canCollapse
    }

    // --- [HOSTS]

    func hostController(for pane: Pane) -> NSHostingController<HostedContent<Content>> {
        liveHosts[pane]
            ?? {
                let host = NSHostingController(rootView: HostedContent(contentBuilder(pane), environment: environment))
                host.sizingOptions = []
                liveHosts[pane] = host
                return host
            }()
    }

    fileprivate func refreshVisibleHosts(bridging options: NSHostingSceneBridgingOptions, of active: Pane?, transaction: Transaction) {
        tree.visiblePanes.forEach { pane in liveHosts[pane]?.rootView.update(contentBuilder(pane), environment: environment, transaction: transaction) }
        bridge(options, to: active)
    }

    private func bridge(_ options: NSHostingSceneBridgingOptions, to active: Pane?) {
        liveHosts.forEach { pane, host in
            switch pane == active ? options : [] {
            case host.sceneBridgingOptions: ()
            case let next: host.sceneBridgingOptions = next
            }
        }
    }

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

    func applyTree(_ updated: SplitTree<Pane>, motionPolicy: Motion.Policy = .system, animated: Bool = false) {
        self.motionPolicy = motionPolicy
        switch updated {
        case tree where motionPolicy == .disabled: settle()
        case tree: ()
        default: replaceTree(with: updated, animated: animated)
        }
    }

    func equalizeSplitSizes(_ splitID: SplitTree<Pane>.Split.ID? = nil, animated: Bool = true) {
        switch tree.equalized(splitID) {
        case tree: ()
        case let next:
            applyTree(next, motionPolicy: motionPolicy, animated: animated)
            onTreeChanged?(next)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        switch animation {
        case nil where needsInitialLayout && !isPositioning && rootSplit?.splitView.bounds.isEmpty != true: placeInitially()
        case .some, nil: ()
        }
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
        Set(liveHosts.keys).subtracting(retained).forEach { pane in liveHosts.removeValue(forKey: pane)?.sceneBridgingOptions = [] }
        switch (isViewLoaded, keepsHierarchy) {
        case (true, true): resolvePositions(from: previous, animated: animated)
        case (true, false): rebuildHierarchy()
        case (false, _): ()
        }
    }

    private func placeInitially() {
        needsInitialLayout = false
        applySplitPositions()
    }

    private func settle() {
        switch animation.take() {
        case .some: applySplitPositions()
        case nil: ()
        }
    }

    private func resolvePositions(from previous: SplitTree<Pane>, animated: Bool) {
        let motion = look.motion
        let duration = motionPolicy == .reduced ? motion.reducedDuration : look.divider.metrics.duration(or: motion.panelOpenDuration)
        switch animated && motionPolicy != .disabled && !renderActivity.isPaused && duration > 0 ? (unsafe view.window)?.screen : nil {
        case let screen?:
            let pacer = FramePacer(activity: renderActivity) { [weak self] tick in
                let progress = min(max(tick.elapsed / duration, 0), 1)
                self?.applySplitPositions(from: previous, progress: motion.decelerateCurve.value(at: progress))
                switch progress {
                case 1...: self?.animation = nil
                default: ()
                }
            }
            animation = pacer
            pacer.attach(to: screen)
        case nil: applySplitPositions()
        }
    }

    private func applySplitPositions(from previous: SplitTree<Pane>? = nil, progress: Double = 1) {
        switch rootSplit {
        case let controller? where !isPositioning:
            isPositioning = true
            position(tree.root, previous: previous?.root, in: controller, progress: progress)
            isPositioning = false
        case .some, nil: ()
        }
    }

    private func position(_ node: SplitTree<Pane>.Node, previous: SplitTree<Pane>.Node?, in controller: NSViewController, progress: Double) {
        switch (node, controller as? SplitBranchController) {
        case (.split(let split), let host?):
            let prior = previous?.split.flatMap { $0.id == split.id ? $0 : nil }
            let start = prior?.ratio ?? split.ratio
            host.position(at: start + (split.ratio - start) * progress, collapsing: split.collapsedBranch.map { $0 == .first ? 0 : 1 })
            host.prefer(split.ratio)
            zip(host.splitViewItems, [(split.first, prior?.first), (split.second, prior?.second)]).forEach { item, branch in
                position(branch.0, previous: branch.1, in: item.viewController, progress: progress)
            }
        case (_, _): ()
        }
    }

    private func commitDivider(_ splitID: SplitTree<Pane>.Split.ID, at placement: SplitDividerView.Placement, in controller: SplitBranchController) {
        let available = controller.availableExtent
        let ratio = available > 0 ? placement.extent / available : 0
        let collapsed: SplitTree<Pane>.Branch? = placement.collapsedIndex.map { $0 == 0 ? .first : .second }
        switch available > 0 && !isPositioning && !needsInitialLayout ? tree.resizing(splitID: splitID, ratio: ratio, collapsedBranch: collapsed) : tree {
        case tree: ()
        case let next:
            animation = nil
            tree = next
            switch collapsed {
            case nil where !SplitTree<Pane>.ratioLimits.contains(ratio): applySplitPositions()
            case nil: controller.prefer(ratio)
            case .first, .second: ()
            }
            onTreeChanged?(next)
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
        let requested = environment.workbenchSceneBridging
        let resting = environment.workbenchDividerColors.resting ?? theme.colors[.border]
        let active = environment.suppressesPointerHover ? resting : environment.workbenchDividerColors.active ?? theme.colors[.borderAccent]
        onUpdate()
        controller.onTreeChanged = onTreeChanged
        controller.focus.onChange = onFocusChanged
        controller.contentBuilder = content
        controller.environment = environment
        controller.environment.workbenchSceneBridging = hostsTabs ? requested : []
        controller.updateActivity(environment.renderActivity)
        controller.configure(
            .init(
                sizes: sizes, motion: theme.motion,
                divider: SplitDividerStyle(metrics: environment.workbenchMetrics.divider, resting: resting.color(in: environment), active: active.color(in: environment), locale: environment.locale)))
        controller.applyTree(tree, motionPolicy: environment.motionPolicy, animated: transaction.animation != nil && !transaction.disablesAnimations)
        controller.refreshVisibleHosts(bridging: hostsTabs ? [] : requested, of: activePane, transaction: transaction)
        switch activePane {
        case controller.focus.requested: ()
        default: controller.focus.request(activePane)
        }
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
        (requested, pending) = (pane, pane)
        schedule()
    }

    func retain(_ panes: Set<Pane>, visible: [Pane], keepsHierarchy: Bool) {
        pending = (pending ?? (keepsHierarchy ? nil : focused(in: roots()))).flatMap { pane in visible.contains(pane) ? pane : nil }
        remembered = remembered.filter { pane, _ in panes.contains(pane) }
    }

    func layoutChanged() {
        switch pending {
        case .some: schedule()
        case nil: ()
        }
    }

    func schedule() {
        task =
            task
            ?? window.map { _ in
                Task { @MainActor [weak self] in
                    try Task.checkCancellation()
                    self?.reconcile()
                }
            }
    }

    // --- [RESOLUTION]

    private func reconcile() {
        task = nil
        let roots = roots()
        let target = pending.flatMap { pane in roots[pane].map { (pane: pane, root: $0) } }
        var current = focused(in: roots)
        switch (window, target) {
        case (let window?, let target?) where isSettled() && accepts(target.root, in: window):
            let restored = current == target.pane || restore(target.pane, in: target.root, of: window)
            current = restored ? target.pane : focused(in: roots)
            pending = current == nil ? target.pane : nil
        case (_, _): ()
        }
        (current ?? requested).flatMap { roots[$0] }.map(Self.tabSlots)?.forEach { slot in slot.scheduleFocus() }
        switch current {
        case let pane? where window?.isKeyWindow == true && window?.attachedSheet == nil && pending == nil && (pane != reported || pane != requested):
            reported = pane
            onChange?(pane)
        case .some, nil: ()
        }
    }

    private func accepts(_ root: NSView, in window: NSWindow) -> Bool {
        window.isKeyWindow && window.attachedSheet == nil && (unsafe root.window) === window && !root.isHiddenOrHasHiddenAncestor && !root.bounds.isEmpty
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

    private static func tabSlots(in root: NSView) -> [WorkbenchTabSlotView] {
        sequence(state: [root]) { pending -> NSView? in
            pending.popLast().map { view in
                pending.append(contentsOf: view is WorkbenchTabSlotView ? [] : view.subviews.reversed())
                return view
            }
        }.compactMap { $0 as? WorkbenchTabSlotView }
    }
}

private struct SplitDividerStyle: Equatable {
    var metrics = WorkbenchMetrics.Divider()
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
    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { other.view === self }

    func dividerMoved() {
        followPointer()
        switch (pull, branch?.placement) {
        case (let before?, let after?) where before.collapsedIndex != after.collapsedIndex:
            pull?.collapsedIndex = after.collapsedIndex
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case (_, _): ()
        }
    }

    private func ownsDivider(at location: NSPoint) -> Bool { unsafe superview.map { hitTest($0.convert(location, from: nil)) === self } ?? false }

    @objc private func resetDivider() { branch?.reset() }

    @objc private func trackDivider(_ press: NSPressGestureRecognizer) {
        switch press.state {
        case .began: pull = branch?.placement.map { ($0, $0.collapsedIndex) }
        case .ended: commit(from: pull.take()?.initial)
        case .cancelled, .failed:
            switch pull.take()?.initial {
            case let before?: branch?.restore(before)
            case nil: ()
            }
        default: ()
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
        let edge = arrangedSubviews.map { view in isVertical ? view.frame.maxX : view.frame.maxY }.min() ?? 0
        let (start, length) = (edge - style.metrics.halo, dividerThickness + 2 * style.metrics.halo)
        return isVertical ? NSRect(x: start, y: 0, width: length, height: bounds.height) : NSRect(x: 0, y: start, width: bounds.width, height: length)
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
        switch pointedArea?.rect {
        case area: ()
        case .some, nil: track(area)
        }
    }

    private func track(_ area: NSRect) {
        isPointed = (unsafe window).map { window in window.isKeyWindow && area.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        pointedArea.map(removeTrackingArea)
        let next = NSTrackingArea(rect: area, options: [.activeInKeyWindow, .mouseEnteredAndExited, .enabledDuringMouseDrag, isPointed ? .assumeInside : []], owner: self, userInfo: nil)
        addTrackingArea(next)
        pointedArea = next
    }

    // --- [ACCESSIBILITY]

    override func accessibilityPerformIncrement() -> Bool { adjustByAccessibility(1) }
    override func accessibilityPerformDecrement() -> Bool { adjustByAccessibility(-1) }

    private func describe() {
        let reset = LocalizedStringResource.resetSplit.resolved(in: style.locale)
        setAccessibilityHelp(LocalizedStringResource("Windowing.SplitDivider.Hint", bundle: .module).resolved(in: style.locale))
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
    private let axis: LayoutAxis
    fileprivate let reset: @MainActor () -> Void
    fileprivate let commit: @MainActor (SplitBranchController, SplitDividerView.Placement) -> Void

    init(
        axis: LayoutAxis, style: SplitDividerStyle, items: [NSSplitViewItem], reset: @escaping @MainActor () -> Void,
        commit: @escaping @MainActor (SplitBranchController, SplitDividerView.Placement) -> Void
    ) {
        self.axis = axis
        self.reset = reset
        self.commit = commit
        super.init(nibName: nil, bundle: nil)
        divider.branch = self
        divider.isVertical = axis == .horizontal
        divider.dividerStyle = .thin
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

    func prefer(_ ratio: Double) { zip(splitViewItems, [ratio, 1 - ratio]).forEach { item, share in item.preferredThicknessFraction = share } }

    func position(at ratio: Double, collapsing index: Int?) {
        collapse(index)
        let extent = splitViewItems.contains(where: \.isCollapsed) ? nil : extent(at: ratio)
        switch extent {
        case let extent? where extent != firstExtent: divider.setPosition(extent, ofDividerAt: 0)
        case .some, nil: ()
        }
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

    fileprivate func restore(_ placement: SplitDividerView.Placement) {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry fileprivate var workbenchDividerColors: (resting: AdaptiveColor?, active: AdaptiveColor?) = (nil, nil)
    @Entry var workbenchSceneBridging: NSHostingSceneBridgingOptions = []
}

extension View {
    public func workbenchDividers(_ resting: AdaptiveColor? = nil, active: AdaptiveColor? = nil) -> some View { environment(\.workbenchDividerColors, (resting, active)) }

    public func workbenchSceneBridging(_ options: NSHostingSceneBridgingOptions) -> some View { environment(\.workbenchSceneBridging, options) }
}

extension FocusTrap {
    static func restoreResponder(_ responder: NSView?, inside root: NSView, in window: NSWindow) -> Bool {
        responder.map { view in
            (view === root || view.isDescendant(of: root)) && FocusRestoreStack.canRestore(view, in: window) && window.makeFirstResponder(view)
                && containsResponder(window.firstResponder, inside: root)
        } ?? false
    }
}
