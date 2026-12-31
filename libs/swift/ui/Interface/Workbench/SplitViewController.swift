internal import AppKit
internal import CasePathsCore
internal import Color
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
    struct Look: Equatable {
        var sizes: [Pane: WorkbenchPaneSize] = [:]
        var motion = Motion()
        var divider = SplitDividerStyle()
    }

    private(set) var tree: SplitTree<Pane>
    private(set) var liveHosts: [Pane: NSHostingController<HostedContent<Content>>] = [:]
    var onTreeChanged: (@MainActor (SplitTree<Pane>) -> Void)?

    fileprivate var contentBuilder: @MainActor (Pane) -> Content
    fileprivate var environment = EnvironmentValues()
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

    init(tree: SplitTree<Pane>, initialSize: CGSize = PanelMetrics().fallbackSize, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.tree = tree
        self.initialSize = initialSize
        contentBuilder = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { animation?.stop() }

    private var rootSplit: SplitBranchController? { rootController as? SplitBranchController }

    // --- [LIFECYCLE]

    override func loadView() {
        let root = WorkbenchContainerView(frame: NSRect(origin: .zero, size: initialSize))
        root.onAttach = { [weak self] window in self?.attach(to: window) }
        view = root
        rebuildHierarchy()
    }

    private func attach(to window: NSWindow?) {
        switch window {
        case .some: ()
        case nil: animation = nil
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

    fileprivate func retire() {
        (animation, windowObservation, onTreeChanged) = (nil, nil, nil)
        focus.detach()
        bridge([], to: nil)
        (view as? WorkbenchContainerView)?.onAttach = nil
        rootSplit?.disconnect()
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
        let controller = SplitBranchController(axis: split.axis, style: look.divider, items: items)
        controller.connect(reset: { [weak self] in self?.equalizeSplitSizes(split.id) }, commit: { [weak self] controller, placement in self?.commitDivider(split.id, at: placement, in: controller) })
        return controller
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
            let wanted = pane == active ? options : []
            host.sceneBridgingOptions = host.sceneBridgingOptions == wanted ? host.sceneBridgingOptions : wanted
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

    private func replaceTree(with next: SplitTree<Pane>, animated: Bool) {
        let previous = tree
        let keepsHierarchy = previous.hasSameTopology(as: next)
        let retained = Set(next.leaves)
        animation = nil
        focus.retain(retained, visible: next.visiblePanes, keepsHierarchy: keepsHierarchy)
        tree = next
        liveHosts = liveHosts.filter { pane, _ in retained.contains(pane) }
        switch (isViewLoaded, keepsHierarchy) {
        case (true, true): resolvePositions(from: previous, animated: animated)
        case (true, false): rebuildHierarchy()
        case (false, _): ()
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

    private func placeInitially() {
        needsInitialLayout = false
        applySplitPositions()
    }

    fileprivate func updateActivity(_ activity: RenderActivity) {
        renderActivity = activity
        switch activity {
        case .paused: settle()
        case .active, .throttled: animation?.activity = activity
        }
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
        let controller = WorkbenchSplitViewController(tree: tree, initialSize: context.environment.theme.panels.fallbackSize, content: content)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry fileprivate var workbenchDividerColors: (resting: AdaptiveColor?, active: AdaptiveColor?) = (nil, nil)
    @Entry var workbenchSceneBridging: NSHostingSceneBridgingOptions = []
}

extension View {
    public func workbenchDividers(_ resting: AdaptiveColor? = nil, active: AdaptiveColor? = nil) -> some View { environment(\.workbenchDividerColors, (resting, active)) }

    public func workbenchSceneBridging(_ options: NSHostingSceneBridgingOptions) -> some View { environment(\.workbenchSceneBridging, options) }
}
