public import AppKit
public import CoreTransferable
public import Motion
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
                switch isVertical {
                    case true:
                        CGRect(
                            x: first.maxX - inset,
                            y: bounds.minY,
                            width: max(Self.hitSlopWidth, second.minX - first.maxX + Self.hitSlopWidth),
                            height: bounds.height,
                        )
                    case false:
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
        guard event.clickCount == 2 else {
            super.mouseDown(with: event)
            return
        }
        onDoubleClickDivider?()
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
    private static var defaultViewFrame: NSRect { NSRect(x: 0, y: 0, width: 640, height: 480) }
    private static var minimumPaneThickness: CGFloat { 80 }
    private static var defaultEqualizeDuration: TimeInterval { 0.20 }

    public private(set) var tree: SplitTree<PaneID>
    public private(set) var liveHosts: [PaneID: NSHostingController<Content>] = [:]
    public var decisionHooks: SplitPaneDecisionHooks<PaneID>?
    public var onTreeChanged: (@MainActor (SplitTree<PaneID>) -> Void)?
    public var onEqualize: (@MainActor () -> Void)?

    fileprivate var contentBuilder: @MainActor (PaneID) -> Content
    private var containerStackView: NSStackView?
    private var rootSplitController: NSSplitViewController?
    private var topAccessoryViews: [NSViewController] = []
    private var bottomAccessoryViews: [NSViewController] = []
    private var equalizePacer: FramePacer?
    private var motionPolicy: MotionPolicy = .system
    private var needsInitialSplitLayout = false
    private var isApplyingSplitPositions = false

    public init(
        tree: SplitTree<PaneID>,
        @ContentBuilder content: @escaping @MainActor (PaneID) -> Content,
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
        equalizePacer?.stop()
    }

    public override func loadView() {
        view = NSView(frame: Self.defaultViewFrame)
        rebuildHierarchy()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        guard needsInitialSplitLayout, !isApplyingSplitPositions else { return }
        needsInitialSplitLayout = false
        guard equalizePacer == nil else { return }
        applySplitPositions()
    }

    public func applyTree(_ updated: SplitTree<PaneID>, motionPolicy: MotionPolicy = .system) {
        self.motionPolicy = motionPolicy
        guard updated != tree else {
            if motionPolicy == .disabled, equalizePacer != nil {
                cancelEqualizeAnimation()
                applySplitPositions()
            }
            return
        }
        let sameTopology = tree.hasSameTopology(as: updated)
        cancelEqualizeAnimation()
        tree = updated
        if !sameTopology {
            let panes = Set(updated.leaves)
            liveHosts = liveHosts.filter { entry in panes.contains(entry.key) }
        }
        guard isViewLoaded else { return }
        switch sameTopology {
            case true: applySplitPositions()
            case false: rebuildHierarchy()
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
        let original = tree
        let equalized = tree.equalized()
        guard equalized != original || equalizePacer == nil || !animated else { return }
        cancelEqualizeAnimation()
        tree = equalized
        if isViewLoaded {
            let screen =
                equalized != original && animated && motionPolicy != .disabled && rootSplitController != nil
                ? ((unsafe view.window)?.screen ?? NSScreen.main)
                : nil
            switch screen {
                case let screen?:
                    let duration = motionPolicy == .reduced ? MotionScale.reducedDuration : Self.defaultEqualizeDuration
                    let pacer = FramePacer { [weak self] tick in
                        guard let self else { return }
                        let progress = min(max(tick.elapsed / duration, 0), 1)
                        applySplitPositions(from: original, progress: SurfaceTransitionCurve.easeOut.sample(progress))
                        if progress >= 1 { cancelEqualizeAnimation() }
                    }
                    equalizePacer = pacer
                    pacer.attach(to: screen)
                case nil:
                    applySplitPositions()
            }
        }
        onTreeChanged?(equalized)
    }

    private func cancelEqualizeAnimation() {
        equalizePacer?.stop()
        equalizePacer = nil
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
        isApplyingSplitPositions = true
        defer {
            isApplyingSplitPositions = false
            applySplitPositions()
        }
        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        rootSplitController = nil

        let contentController =
            tree.zoomedPane.flatMap { zoomed in tree.contains(zoomed) ? hostController(for: zoomed) : nil }
            ?? buildNodeController(for: tree.root)

        rootSplitController = contentController as? NSSplitViewController
        layoutContainerStack(top: topAccessoryViews, center: contentController, bottom: bottomAccessoryViews)
        needsInitialSplitLayout = true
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
                let firstController = buildNodeController(for: split.first)
                let secondController = buildNodeController(for: split.second)
                let firstItem = NSSplitViewItem(viewController: firstController)
                let secondItem = NSSplitViewItem(viewController: secondController)
                firstItem.minimumThickness = Self.minimumPaneThickness
                secondItem.minimumThickness = Self.minimumPaneThickness
                controller.addSplitViewItem(firstItem)
                controller.addSplitViewItem(secondItem)

                controller.onDidResizeSubviews = { [weak self, id = split.id, axis = split.axis] resizedSplitView in
                    self?.handleSplitDidResize(resizedSplitView, id: id, axis: axis)
                }
                return controller
        }
    }

    private func applySplitPositions(from original: SplitTree<PaneID>? = nil, progress: Double = 1) {
        guard let rootSplitController, !isApplyingSplitPositions else { return }
        isApplyingSplitPositions = true
        defer { isApplyingSplitPositions = false }

        func position(
            _ node: SplitTree<PaneID>.Node,
            previous: SplitTree<PaneID>.Node?,
            controller: NSViewController,
            size: CGSize,
        ) {
            guard case .split(let split) = node,
                let controller = controller as? NSSplitViewController,
                controller.splitViewItems.count == 2
            else { return }
            let splitView = controller.splitView
            let (startRatio, previousFirst, previousSecond): (Double, SplitTree<PaneID>.Node?, SplitTree<PaneID>.Node?) =
                switch previous {
                    case .split(let start): (start.ratio, start.first, start.second)
                    case nil, .empty, .leaf: (split.ratio, nil, nil)
                }
            let ratio = startRatio + (split.ratio - startRatio) * progress
            let extent = split.axis == .horizontal ? size.width : size.height
            let available = max(0, extent - splitView.dividerThickness)
            guard available > 0 else { return }
            let firstExtent = available * CGFloat(ratio)
            splitView.setPosition(firstExtent, ofDividerAt: 0)
            let firstController = controller.splitViewItems[0].viewController
            let secondController = controller.splitViewItems[1].viewController
            let (firstSize, secondSize): (CGSize, CGSize) =
                switch split.axis {
                    case .horizontal: (CGSize(width: firstExtent, height: size.height), CGSize(width: available - firstExtent, height: size.height))
                    case .vertical: (CGSize(width: size.width, height: firstExtent), CGSize(width: size.width, height: available - firstExtent))
                }
            let actualFirstSize = firstController.view.frame.size
            let actualSecondSize = secondController.view.frame.size
            position(split.first, previous: previousFirst, controller: firstController, size: actualFirstSize.width > 0 && actualFirstSize.height > 0 ? actualFirstSize : firstSize)
            position(split.second, previous: previousSecond, controller: secondController, size: actualSecondSize.width > 0 && actualSecondSize.height > 0 ? actualSecondSize : secondSize)
        }
        let size = rootSplitController.splitView.bounds.size
        position(tree.root, previous: original?.root, controller: rootSplitController, size: size.width > 0 && size.height > 0 ? size : view.bounds.size)
    }

    private func handleSplitDidResize(_ splitView: NSSplitView, id: UUID, axis: LayoutAxis) {
        guard !isApplyingSplitPositions, !needsInitialSplitLayout, equalizePacer == nil,
            let firstView = splitView.subviews.first
        else { return }
        let extent = axis == .horizontal ? splitView.bounds.width : splitView.bounds.height
        let available = extent - splitView.dividerThickness
        guard available > 0 else { return }
        let firstExtent = axis == .horizontal ? firstView.frame.width : firstView.frame.height
        let nextTree = tree.resizing(splitID: id, ratio: Double(firstExtent / available))
        guard nextTree != tree else { return }
        tree = nextTree
        onTreeChanged?(nextTree)
    }

    private func layoutContainerStack(
        top: [NSViewController],
        center: NSViewController,
        bottom: [NSViewController],
    ) {
        let stack =
            containerStackView
            ?? {
                let created = NSStackView()
                created.orientation = .vertical
                created.spacing = 0
                created.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(created)
                NSLayoutConstraint.activate([
                    created.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    created.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    created.topAnchor.constraint(equalTo: view.topAnchor),
                    created.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
                containerStackView = created
                return created
            }()

        for arranged in stack.arrangedSubviews {
            stack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        for item in top + [center] + bottom {
            addChild(item)
            stack.addArrangedSubview(item.view)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WorkbenchHostView<PaneID: Hashable & Sendable, Content: View>: NSViewControllerRepresentable {
    @Environment(\.motionPolicy) private var motionPolicy

    @Binding public var tree: SplitTree<PaneID>
    public let content: @MainActor (PaneID) -> Content

    public init(
        tree: Binding<SplitTree<PaneID>>,
        @ContentBuilder content: @escaping @MainActor (PaneID) -> Content,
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
        controller.onTreeChanged = { next in
            tree = next
        }
        let paneIDs = Set(tree.leaves)
        let retainedHosts = controller.liveHosts.filter { entry in paneIDs.contains(entry.key) }
        controller.contentBuilder = content
        controller.applyTree(tree, motionPolicy: motionPolicy)
        for (paneID, host) in retainedHosts {
            host.rootView = content(paneID)
        }
    }
}
