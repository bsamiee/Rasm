public import AppKit
public import CoreTransferable
public import Motion
internal import QuartzCore
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public enum WorkbenchStrings: Sendable {
    public static var loading: String { String(localized: "Loading", bundle: .module) }
    public static var closeTab: String { String(localized: "Close Tab", bundle: .module) }
    public static var renameTab: String { String(localized: "Rename Tab…", bundle: .module) }
    public static var pinned: String { String(localized: "Pinned", bundle: .module) }
    public static var unsavedChanges: String { String(localized: "Unsaved Changes", bundle: .module) }
    public static var collapseFirstPane: String { String(localized: "Collapse first pane", bundle: .module) }
    public static var restoreFirstPane: String { String(localized: "Restore first pane", bundle: .module) }
    public static var resetSplit: String { String(localized: "Reset split", bundle: .module) }
    public static var splitDividerHint: String { String(localized: "Windowing.SplitDivider.Hint", bundle: .module) }

    public static func closeNamed(_ name: String) -> String {
        String(localized: "Close \(name)", bundle: .module)
    }

    public static func renameNamed(_ name: String) -> String {
        String(localized: "Rename \(name)", bundle: .module)
    }

    public static func numberedWindow(_ number: Int) -> String {
        String(localized: "Window \(Int64(number))", bundle: .module)
    }
}

public enum SplitDropZone: Hashable, Sendable {
    case leading
    case trailing
    case top
    case bottom
    case center

    public static let minimumEdgeFraction: CGFloat = 0.05
    public static let maximumEdgeFraction: CGFloat = 0.45
    public static let defaultEdgeFraction: CGFloat = 0.25

    public var placement: SplitPlacement? {
        switch self {
            case .leading: .leading
            case .trailing: .trailing
            case .top: .top
            case .bottom: .bottom
            case .center: nil
        }
    }

    public static func resolve(
        point: CGPoint,
        in bounds: CGRect,
        edgeFraction: CGFloat = defaultEdgeFraction,
    ) -> Self {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return .center }
        let nx = (point.x - bounds.minX) / bounds.width
        let ny = (point.y - bounds.minY) / bounds.height
        let band = min(max(edgeFraction, Self.minimumEdgeFraction), Self.maximumEdgeFraction)

        return switch (nx, ny) {
            case (..<band, _): .leading
            case ((1 - band)..., _): .trailing
            case (_, ..<band): .top
            case (_, (1 - band)...): .bottom
            default: .center
        }
    }
}

public struct SplitDropPayload: Codable, Hashable, Sendable, Transferable {
    public let paneIdentifier: String

    public init(paneIdentifier: String) {
        self.paneIdentifier = paneIdentifier
    }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

extension ContainerValues {
    @Entry public var paneTitle: String?
    @Entry public var paneIconSystemName: String?
    @Entry public var isPaneDirty = false
    @Entry public var isPanePinned = false
    @Entry public var paneCloseVeto = false
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WorkbenchDividerSplitView: NSSplitView {
    public static let hitSlopWidth: CGFloat = 7

    public var onDoubleClickDivider: (@MainActor () -> Void)?

    public override var dividerThickness: CGFloat {
        1
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = unsafe convert(point, from: superview)
        let inset = Self.hitSlopWidth * 0.5
        let subviewRects = subviews.map(\.frame)
        let nearDivider = zip(subviewRects, subviewRects.dropFirst()).contains { first, second in
            let dividerRect: CGRect =
                if isVertical {
                    CGRect(
                        x: first.maxX - inset,
                        y: bounds.minY,
                        width: max(Self.hitSlopWidth, second.minX - first.maxX + Self.hitSlopWidth),
                        height: bounds.height,
                    )
                } else {
                    CGRect(
                        x: bounds.minX,
                        y: first.maxY - inset,
                        width: bounds.width,
                        height: max(Self.hitSlopWidth, second.minY - first.maxY + Self.hitSlopWidth),
                    )
                }
            return dividerRect.contains(local)
        }
        return nearDivider ? self : super.hitTest(point)
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickDivider?()
        } else {
            super.mouseDown(with: event)
        }
    }
}

@MainActor
public final class SettingsTabViewController: NSTabViewController {
    public var onDisappear: (@MainActor () -> Void)?

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        onDisappear?()
    }
}

@MainActor
private final class WorkbenchNodeSplitViewController: NSSplitViewController {
    var onDidResizeSubviews: (@MainActor (NSSplitView) -> Void)?

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        onDidResizeSubviews?(splitView)
    }
}

@MainActor
public final class WorkbenchSplitViewController<PaneID: Hashable & Sendable, Content: View>: NSViewController {
    private struct SplitLayoutRecord {
        let splitID: UUID
        let axis: SplitAxis
        let ratio: Double
        weak var splitView: NSSplitView?
    }

    private static var defaultViewFrame: NSRect { NSRect(x: 0, y: 0, width: 640, height: 480) }
    private static var minimumPaneThickness: CGFloat { 80 }
    private static var defaultEqualizeDuration: TimeInterval { 0.20 }
    private static var minimumAnimationDuration: TimeInterval { 0.001 }

    public private(set) var tree: SplitTree<PaneID>
    public private(set) var liveHosts: [PaneID: NSHostingController<Content>] = [:]
    public var decisionHooks: SplitPaneDecisionHooks<PaneID, PaneID>?
    public var onTreeChanged: (@MainActor (SplitTree<PaneID>) -> Void)?
    public var onEqualize: (@MainActor () -> Void)?

    private let contentBuilder: @MainActor (PaneID) -> Content
    private var containerStackView: NSStackView?
    private var rootSplitController: NSSplitViewController?
    private var splitRecords: [SplitLayoutRecord] = []
    private var topAccessoryViews: [NSViewController] = []
    private var bottomAccessoryViews: [NSViewController] = []
    private var equalizeDisplayLink: CADisplayLink?
    private var equalizeStartTime: CFTimeInterval = 0
    private var equalizeDuration: TimeInterval = defaultEqualizeDuration
    private var equalizeAnimationTargets: [(splitView: NSSplitView, startPosition: CGFloat, endPosition: CGFloat)] = []
    private var motionPolicy: MotionPolicy = .system
    private var needsInitialSplitLayout = false
    private var isApplyingSplitPositions = false

    public init(
        tree: SplitTree<PaneID>,
        @ViewBuilder content: @escaping @MainActor (PaneID) -> Content,
    ) {
        self.tree = tree
        self.contentBuilder = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        cancelEqualizeAnimation()
    }

    public override func loadView() {
        view = NSView(frame: Self.defaultViewFrame)
        rebuildHierarchy()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        guard needsInitialSplitLayout else { return }
        needsInitialSplitLayout = false
        applySplitPositions()
    }

    public func applyTree(_ updated: SplitTree<PaneID>, motionPolicy: MotionPolicy = .system) {
        self.motionPolicy = motionPolicy
        guard updated != tree else { return }
        tree = updated
        liveHosts = liveHosts.filter { entry in updated.contains(entry.key) }
        if isViewLoaded {
            rebuildHierarchy()
        }
    }

    @discardableResult
    public func requestSplit(
        _ newPane: PaneID,
        relativeTo target: PaneID,
        placement: SplitPlacement,
        ratio: Double = 0.5,
    ) -> Bool {
        if let shouldSplit = decisionHooks?.shouldSplitPane, !shouldSplit(target, placement) {
            return false
        }
        return commitTreeChange(tree.inserting(newPane, relativeTo: target, placement: placement, ratio: ratio))
    }

    @discardableResult
    public func requestClose(_ pane: PaneID) async -> Bool {
        if let shouldClose = decisionHooks?.shouldClosePane {
            let allowed = await shouldClose(pane)
            guard allowed else { return false }
        }
        return commitTreeChange(tree.removing(pane))
    }

    private func commitTreeChange(_ next: SplitTree<PaneID>) -> Bool {
        guard next != tree else { return false }
        applyTree(next, motionPolicy: motionPolicy)
        onTreeChanged?(next)
        return true
    }

    public func hostController(for paneID: PaneID) -> NSHostingController<Content> {
        if let existing = liveHosts[paneID] {
            existing.rootView = contentBuilder(paneID)
            return existing
        }
        let host = NSHostingController(rootView: contentBuilder(paneID))
        host.sizingOptions = []
        liveHosts[paneID] = host
        return host
    }

    public func setTopAccessories(_ controllers: [NSViewController]) {
        replaceAccessories(controllers, in: \.topAccessoryViews)
    }

    public func setBottomAccessories(_ controllers: [NSViewController]) {
        replaceAccessories(controllers, in: \.bottomAccessoryViews)
    }

    public func equalizeSplitSizes(animated: Bool = true) {
        let equalized = tree.equalized()
        tree = equalized
        onTreeChanged?(equalized)
        guard isViewLoaded else { return }

        guard animated, motionPolicy != .disabled else {
            rebuildHierarchy()
            return
        }

        equalizeDuration = motionPolicy == .reduced ? MotionScale.reducedDuration : Self.defaultEqualizeDuration
        equalizeAnimationTargets = collectSplitTargets(for: rootSplitController, node: equalized.root)
        guard !equalizeAnimationTargets.isEmpty else {
            rebuildHierarchy()
            return
        }

        equalizeDisplayLink?.invalidate()
        if let screen = (unsafe view.window)?.screen ?? NSScreen.main {
            equalizeStartTime = CACurrentMediaTime()
            let link = screen.displayLink(target: self, selector: #selector(stepEqualizeDisplayLink(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            equalizeDisplayLink = link
        } else {
            rebuildHierarchy()
        }
    }

    @objc
    private func stepEqualizeDisplayLink(_ link: CADisplayLink) {
        let progress = min(max((link.timestamp - equalizeStartTime) / max(Self.minimumAnimationDuration, equalizeDuration), 0), 1)
        let eased = SurfaceTransitionCurve.easeOut.sample(progress)
        isApplyingSplitPositions = true
        for target in equalizeAnimationTargets {
            let interpolated = target.startPosition + (target.endPosition - target.startPosition) * CGFloat(eased)
            target.splitView.setPosition(interpolated, ofDividerAt: 0)
        }
        isApplyingSplitPositions = false
        guard progress >= 1 else { return }
        cancelEqualizeAnimation()
        rebuildHierarchy()
    }

    private func cancelEqualizeAnimation() {
        equalizeDisplayLink?.invalidate()
        equalizeDisplayLink = nil
        equalizeAnimationTargets.removeAll()
    }

    private func replaceAccessories(
        _ controllers: [NSViewController],
        in storageKeyPath: ReferenceWritableKeyPath<WorkbenchSplitViewController, [NSViewController]>,
    ) {
        for existing in self[keyPath: storageKeyPath] {
            existing.view.removeFromSuperview()
            existing.removeFromParent()
        }
        self[keyPath: storageKeyPath] = controllers
        if isViewLoaded {
            rebuildHierarchy()
        }
    }

    private func rebuildHierarchy() {
        cancelEqualizeAnimation()
        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        splitRecords.removeAll()

        let contentController: NSViewController =
            if let zoomed = tree.zoomedPane, tree.contains(zoomed) {
                hostController(for: zoomed)
            } else {
                buildNodeController(for: tree.root)
            }

        rootSplitController = contentController as? NSSplitViewController
        layoutContainerStack(top: topAccessoryViews, center: contentController, bottom: bottomAccessoryViews)
        needsInitialSplitLayout = true
        applySplitPositions()
    }

    private func buildNodeController(for node: SplitTree<PaneID>.Node) -> NSViewController {
        switch node {
            case .empty:
                return NSViewController()
            case .leaf(let paneID):
                return hostController(for: paneID)
            case .split(let split):
                let controller = WorkbenchNodeSplitViewController()
                let dividerSplitView = WorkbenchDividerSplitView()
                dividerSplitView.isVertical = split.axis == .horizontal
                dividerSplitView.dividerStyle = .thin
                dividerSplitView.onDoubleClickDivider = { [weak self] in
                    self?.onEqualize?()
                    self?.equalizeSplitSizes(animated: true)
                }
                controller.splitView = dividerSplitView
                controller.onDidResizeSubviews = { [weak self] resizedSplitView in
                    self?.handleSplitDidResize(resizedSplitView)
                }

                let firstController = buildNodeController(for: split.first)
                let secondController = buildNodeController(for: split.second)
                let firstItem = NSSplitViewItem(viewController: firstController)
                let secondItem = NSSplitViewItem(viewController: secondController)
                firstItem.minimumThickness = Self.minimumPaneThickness
                secondItem.minimumThickness = Self.minimumPaneThickness
                controller.addSplitViewItem(firstItem)
                controller.addSplitViewItem(secondItem)

                splitRecords.append(
                    SplitLayoutRecord(
                        splitID: split.id,
                        axis: split.axis,
                        ratio: split.ratio,
                        splitView: dividerSplitView,
                    )
                )
                return controller
        }
    }

    private func applySplitPositions() {
        isApplyingSplitPositions = true
        defer { isApplyingSplitPositions = false }
        for record in splitRecords {
            guard let splitView = record.splitView else { continue }
            let totalExtent = record.axis == .horizontal ? splitView.bounds.width : splitView.bounds.height
            let fallbackExtent = record.axis == .horizontal ? view.bounds.width : view.bounds.height
            let resolvedExtent = totalExtent > 0 ? totalExtent : fallbackExtent
            guard resolvedExtent > 0 else { continue }
            splitView.setPosition(resolvedExtent * CGFloat(record.ratio), ofDividerAt: 0)
        }
    }

    private func handleSplitDidResize(_ splitView: NSSplitView) {
        guard !isApplyingSplitPositions, equalizeDisplayLink == nil else { return }
        guard splitView.subviews.count >= 2 else { return }
        guard let record = splitRecords.first(where: { candidate in candidate.splitView === splitView }) else { return }
        let totalExtent = record.axis == .horizontal ? splitView.bounds.width : splitView.bounds.height
        guard totalExtent > 0 else { return }
        let firstView = splitView.subviews[0]
        let firstExtent = record.axis == .horizontal ? firstView.frame.width : firstView.frame.height
        let nextTree = tree.resizing(splitID: record.splitID, ratio: Double(firstExtent / totalExtent))
        guard nextTree != tree else { return }
        tree = nextTree
        onTreeChanged?(nextTree)
    }

    private func layoutContainerStack(
        top: [NSViewController],
        center: NSViewController,
        bottom: [NSViewController],
    ) {
        let stack: NSStackView =
            if let existing = containerStackView {
                existing
            } else {
                makeContainerStackView()
            }

        for arranged in stack.arrangedSubviews {
            stack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        for item in top + [center] + bottom {
            addChild(item)
            stack.addArrangedSubview(item.view)
        }
    }

    private func makeContainerStackView() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        containerStackView = stack
        return stack
    }

    private func collectSplitTargets(
        for controller: NSViewController?,
        node: SplitTree<PaneID>.Node,
    ) -> [(splitView: NSSplitView, startPosition: CGFloat, endPosition: CGFloat)] {
        guard case .split(let split) = node,
            let splitVC = controller as? NSSplitViewController,
            splitVC.splitViewItems.count == 2
        else { return [] }

        let total = split.axis == .horizontal ? splitVC.splitView.bounds.width : splitVC.splitView.bounds.height
        let firstView = splitVC.splitViewItems[0].viewController.view
        let current = split.axis == .horizontal ? firstView.frame.width : firstView.frame.height
        let target = total * CGFloat(split.ratio)

        let childTargets =
            collectSplitTargets(for: splitVC.splitViewItems[0].viewController, node: split.first)
            + collectSplitTargets(for: splitVC.splitViewItems[1].viewController, node: split.second)
        return [(splitVC.splitView, current, target)] + childTargets
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WorkbenchHostView<PaneID: Hashable & Sendable, Content: View>: NSViewControllerRepresentable {
    @Environment(\.motionPolicy) private var motionPolicy

    @Binding public var tree: SplitTree<PaneID>
    public let content: @MainActor (PaneID) -> Content

    public init(
        tree: Binding<SplitTree<PaneID>>,
        @ViewBuilder content: @escaping @MainActor (PaneID) -> Content,
    ) {
        self._tree = tree
        self.content = content
    }

    public func makeNSViewController(context _: Context) -> WorkbenchSplitViewController<PaneID, Content> {
        let controller = WorkbenchSplitViewController(tree: tree, content: content)
        controller.onTreeChanged = { next in
            tree = next
        }
        return controller
    }

    public func updateNSViewController(
        _ controller: WorkbenchSplitViewController<PaneID, Content>,
        context _: Context,
    ) {
        controller.applyTree(tree, motionPolicy: motionPolicy)
    }
}
