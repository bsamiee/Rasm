internal import Algorithms
public import AppKit
internal import ConcurrencyExtras
internal import CoreTransferable
internal import Desktop
internal import Encoding
public import Foundation
internal import Logging
internal import OrderedCollections
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

enum SplitDropZone: Hashable, CaseIterable, Sendable {
    case leading
    case trailing
    case top
    case bottom
    case center

    static let edgeFractionRange: ClosedRange<CGFloat> = 0.05...0.45

    var placement: SplitPlacement? {
        switch self {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        case .center: nil
        }
    }

    var menuTitle: LocalizedStringResource {
        switch self {
        case .leading: LocalizedStringResource("Leading", bundle: .module)
        case .trailing: LocalizedStringResource("Trailing", bundle: .module)
        case .top: LocalizedStringResource("Above", bundle: .module)
        case .bottom: LocalizedStringResource("Below", bundle: .module)
        case .center: LocalizedStringResource("Swap", bundle: .module)
        }
    }

    static func clampedEdgeFraction(_ fraction: CGFloat) -> CGFloat {
        fraction.isFinite ? min(max(fraction, edgeFractionRange.lowerBound), edgeFractionRange.upperBound) : WorkbenchMetrics.standard.dropZoneEdgeFraction
    }

    static func resolve(point: CGPoint, in bounds: CGRect, edgeFraction: CGFloat = WorkbenchMetrics.standard.dropZoneEdgeFraction) -> Self {
        let horizontal = (point.x - bounds.minX) / bounds.width
        let vertical = (point.y - bounds.minY) / bounds.height
        let band = clampedEdgeFraction(edgeFraction)
        return switch (bounds.contains(point), horizontal, vertical) {
        case (true, ..<band, _): .leading
        case (true, (1 - band)..., _): .trailing
        case (true, _, ..<band): .top
        case (true, _, (1 - band)...): .bottom
        default: .center
        }
    }

    @MainActor static func resolve(_ session: DropSession, layoutDirection: LayoutDirection, edgeFraction: CGFloat = WorkbenchMetrics.standard.dropZoneEdgeFraction) -> Self {
        let point = session.location
        let size = session.size
        let x = layoutDirection == .rightToLeft ? size.width - point.x : point.x
        return resolve(point: CGPoint(x: x, y: point.y), in: CGRect(origin: .zero, size: size), edgeFraction: edgeFraction)
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

enum WorkbenchStrings {
    static var loading: LocalizedStringResource { LocalizedStringResource("Loading", bundle: .module) }

    static func closeNamed(_ name: String) -> LocalizedStringResource { LocalizedStringResource("Close \(name)", bundle: .module) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WorkbenchMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var headerHorizontalPadding: CGFloat?
    public var headerVerticalPadding: CGFloat?
    public var headerItemSpacing: CGFloat?
    public var headerLabelSpacing: CGFloat?
    public var tabBarHorizontalPadding: CGFloat?
    public var tabSpacing: CGFloat?
    public var tabHorizontalPadding: CGFloat?
    public var tabVerticalPadding: CGFloat?
    public var tabContentSpacing: CGFloat?
    public var tabLabelSpacing: CGFloat?
    public var tabCornerRadius: CGFloat?
    public var trailingDropTargetWidth: CGFloat?
    public var dropZoneEdgeFraction: CGFloat
    public var dropPreviewOpacity: Double?
    public var dividerHitHalo: CGFloat
    public var dividerAccessibilityStep: CGFloat
    public var splitResizeDuration: TimeInterval?

    public init(
        headerHorizontalPadding: CGFloat? = nil, headerVerticalPadding: CGFloat? = nil, headerItemSpacing: CGFloat? = nil, headerLabelSpacing: CGFloat? = nil, tabBarHorizontalPadding: CGFloat? = nil,
        tabSpacing: CGFloat? = nil, tabHorizontalPadding: CGFloat? = nil, tabVerticalPadding: CGFloat? = nil, tabContentSpacing: CGFloat? = nil, tabLabelSpacing: CGFloat? = nil,
        tabCornerRadius: CGFloat? = nil, trailingDropTargetWidth: CGFloat? = nil, dropZoneEdgeFraction: CGFloat = 0.25, dropPreviewOpacity: Double? = nil, dividerHitHalo: CGFloat = 3,
        dividerAccessibilityStep: CGFloat = 0.05, splitResizeDuration: TimeInterval? = nil
    ) {
        self.headerHorizontalPadding = Self.sanitizedMetric(headerHorizontalPadding)
        self.headerVerticalPadding = Self.sanitizedMetric(headerVerticalPadding)
        self.headerItemSpacing = Self.sanitizedMetric(headerItemSpacing)
        self.headerLabelSpacing = Self.sanitizedMetric(headerLabelSpacing)
        self.tabBarHorizontalPadding = Self.sanitizedMetric(tabBarHorizontalPadding)
        self.tabSpacing = Self.sanitizedMetric(tabSpacing)
        self.tabHorizontalPadding = Self.sanitizedMetric(tabHorizontalPadding)
        self.tabVerticalPadding = Self.sanitizedMetric(tabVerticalPadding)
        self.tabContentSpacing = Self.sanitizedMetric(tabContentSpacing)
        self.tabLabelSpacing = Self.sanitizedMetric(tabLabelSpacing)
        self.tabCornerRadius = Self.sanitizedMetric(tabCornerRadius)
        self.trailingDropTargetWidth = Self.sanitizedMetric(trailingDropTargetWidth)
        self.dropZoneEdgeFraction = dropZoneEdgeFraction.isFinite ? min(max(dropZoneEdgeFraction, SplitDropZone.edgeFractionRange.lowerBound), SplitDropZone.edgeFractionRange.upperBound) : 0.25
        self.dropPreviewOpacity = dropPreviewOpacity.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.dividerHitHalo = dividerHitHalo.isFinite && dividerHitHalo >= 0 ? dividerHitHalo : 3
        self.dividerAccessibilityStep = dividerAccessibilityStep.isFinite ? min(max(dividerAccessibilityStep, 0.01), 0.5) : 0.05
        self.splitResizeDuration = splitResizeDuration.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }

    private static func sanitizedMetric(_ value: CGFloat?) -> CGFloat? { value.flatMap { metric in metric.isFinite && metric >= 0 ? metric : nil } }
}

public struct PanelSize: Equatable, Sendable {
    private static let keepsWidthHoldingPriority: Float = NSLayoutConstraint.Priority.defaultLow.rawValue + 10

    fileprivate let minimum: CGFloat
    fileprivate let maximum: CGFloat
    fileprivate let isCollapsible: Bool
    fileprivate let holdingPriority: Float?

    public static func range(_ range: ClosedRange<CGFloat>, isCollapsible: Bool = false, keepsWidth: Bool = false, holdingPriority: Float? = nil) -> Self {
        let priority =
            holdingPriority.flatMap { priority in priority.isFinite ? min(max(1, priority), NSLayoutConstraint.Priority.required.rawValue) : nil }
            ?? (keepsWidth ? Self.keepsWidthHoldingPriority : nil)
        return Self(
            minimum: range.lowerBound.isFinite ? max(0, range.lowerBound) : NSSplitViewItem.unspecifiedDimension,
            maximum: range.upperBound.isFinite ? max(0, range.upperBound) : NSSplitViewItem.unspecifiedDimension, isCollapsible: isCollapsible, holdingPriority: priority)
    }
}

struct PanelDescriptor: Sendable {
    var title: LocalizedStringResource
    var systemImage: String?
    var size: PanelSize?
    var isDirty = false
    var isPinned = false
    var closePrompt: LocalizedStringResource?
    var shouldClose: (@MainActor @Sendable () async -> Bool)?

    @MainActor func permitsClose(confirm: (LocalizedStringResource) async -> Bool) async -> Bool {
        let confirmed: Bool =
            switch (isPinned, closePrompt) {
            case (true, _): false
            case (false, let prompt?): await confirm(prompt)
            case (false, nil): true
            }
        return switch (confirmed, shouldClose) {
        case (true, let shouldClose?): await shouldClose()
        case (true, nil): true
        case (false, _): false
        }
    }
}

struct SplitDropPayload: Codable, Identifiable, Sendable, Transferable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: .data) }
}

extension ContainerValues {
    @Entry var workbenchPanel: PanelDescriptor?
    @Entry fileprivate var workbenchPaneID: ConcurrencyExtras.AnyHashableSendable?
}

extension CommandID {
    fileprivate static let closePane: Self = "interface.workbench.close"
    fileprivate static let zoomPane: Self = "interface.workbench.zoom"
    fileprivate static let equalizePanes: Self = "interface.workbench.equalize"
    fileprivate static let undoLayout: Self = "interface.workbench.undo-layout"
    fileprivate static let redoLayout: Self = "interface.workbench.redo-layout"
    fileprivate static let resetLayout: Self = "interface.workbench.reset-layout"
    fileprivate static let previousPane: Self = "interface.workbench.previous"
    fileprivate static let nextPane: Self = "interface.workbench.next"
}

// --- [SERVICES] ------------------------------------------------------------------------

private let workbenchLogger = Logger(label: "Interface.Workbench")

@MainActor private final class WorkbenchDividerSplitView: NSSplitView, NSGestureRecognizerDelegate {
    var onDoubleClick: (@MainActor () -> Void)?
    var onDragFinished: (@MainActor (DividerState) -> Void)?
    var dividerState: (@MainActor () -> DividerState?)?
    var accessibilityStepFraction: CGFloat = WorkbenchMetrics.standard.dividerAccessibilityStep
    private var tracking: (initial: DividerState, latest: DividerState)?

    struct DividerState: Equatable {
        let extent: CGFloat
        let collapsedIndex: Int?
    }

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

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        unsafe superview.map { hitTest($0.convert(event.locationInWindow, from: nil)) === self } ?? false
    }

    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { other.view === self }

    @objc private func resetDivider() { onDoubleClick?() }

    @objc private func trackDivider(_ press: NSPressGestureRecognizer) {
        switch press.state {
        case .began: tracking = dividerState?().map { ($0, $0) }
        case .ended, .cancelled:
            let before = tracking.take()?.initial
            switch dividerState?() {
            case let current? where before != nil && current != before: onDragFinished?(current)
            default: break
            }
        default: break
        }
    }

    override func accessibilityPerformIncrement() -> Bool { adjustByAccessibility(1) }

    override func accessibilityPerformDecrement() -> Bool { adjustByAccessibility(-1) }

    func resizeDuringTracking() {
        switch (tracking?.latest, dividerState?()) {
        case (let before?, let after?) where before.collapsedIndex != after.collapsedIndex:
            tracking?.latest = after
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        default: break
        }
    }

    private func adjustByAccessibility(_ direction: CGFloat) -> Bool {
        switch dividerState?() {
        case let state? where tracking == nil:
            let amount = max(1, (isVertical ? bounds.width : bounds.height) * accessibilityStepFraction)
            setPosition(state.extent + amount * direction, ofDividerAt: 0)
            switch dividerState?() {
            case let after? where after != state:
                onDragFinished?(after)
                return true
            default: return false
            }
        default: return false
        }
    }
}

@MainActor private final class WorkbenchNodeSplitController: NSSplitViewController {
    var dividerHitHalo: CGFloat = WorkbenchMetrics.standard.dividerHitHalo

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        (splitView as? WorkbenchDividerSplitView)?.resizeDuringTracking()
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let effective = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        return effective.insetBy(dx: splitView.isVertical ? -dividerHitHalo : 0, dy: splitView.isVertical ? 0 : -dividerHitHalo)
    }
}

@MainActor private final class WorkbenchContainerView: NSView {
    var onAttach: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAttach?(unsafe window)
    }
}

@MainActor final class WorkbenchSplitViewController<Pane: Hashable & Sendable, Content: View>: NSViewController {
    // --- [STATE]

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
    private var rootSplit: NSSplitViewController? { rootController as? NSSplitViewController }
    private var animation: FramePacer?
    private var motionPolicy: MotionPolicy = .system
    private var motion: MotionScale = .standard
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

    private final class Responder {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    private var paneResponders: [Pane: Responder] = [:]

    init(tree: SplitTree<Pane>, initialSize: CGSize = PanelMetrics.standard.fallbackSize, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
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

    override func viewDidLayout() {
        super.viewDidLayout()
        switch (needsInitialLayout, isPositioning, animation, rootSplit?.splitView.bounds.isEmpty) {
        case (true, false, nil, false?), (true, false, nil, nil):
            needsInitialLayout = false
            applySplitPositions()
        default: break
        }
        scheduleFocus()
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

    private func createHost(for pane: Pane) -> NSHostingController<Content> {
        let host = NSHostingController(rootView: contentBuilder(pane))
        host.sizingOptions = []
        liveHosts[pane] = host
        return host
    }

    fileprivate func configure(sizes: [Pane: PanelSize], top: [NSViewController], bottom: [NSViewController], motion: MotionScale = .standard, metrics: WorkbenchMetrics = .standard) {
        let resized = self.sizes != sizes
        let reordered = top != accessories.top || bottom != accessories.bottom
        let chromeChanged = self.metrics != metrics
        self.sizes = sizes
        accessories = (top, bottom)
        self.motion = motion
        self.metrics = metrics
        switch reordered ? stack : nil {
        case .some: updateAccessories()
        case nil: break
        }
        switch resized ? rootSplit : nil {
        case let split?:
            updateSizes(in: split, for: tree.root)
            applySplitPositions()
        case nil: break
        }
        switch chromeChanged ? rootSplit : nil {
        case let split?: updateChromeMetrics(in: split)
        case nil: break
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

    private func detachItems(from controller: NSSplitViewController) {
        controller.splitViewItems.forEach { item in
            switch item.viewController as? NSSplitViewController {
            case let split?: detachItems(from: split)
            case nil: break
            }
            controller.removeSplitViewItem(item)
        }
    }

    private func buildNode(_ node: SplitTree<Pane>.Node) -> NSViewController {
        switch node {
        case .empty: NSViewController()
        case .leaf(let pane): hostController(for: pane)
        case .split(let split): buildSplit(split)
        }
    }

    private func buildSplit(_ split: SplitTree<Pane>.Split) -> NSSplitViewController {
        let controller = WorkbenchNodeSplitController()
        controller.dividerHitHalo = metrics.dividerHitHalo
        let divider = WorkbenchDividerSplitView()
        divider.installGestures()
        divider.accessibilityStepFraction = metrics.dividerAccessibilityStep
        divider.isVertical = split.axis == .horizontal
        divider.dividerStyle = .thin
        divider.setAccessibilityHelp(String(localized: "Windowing.SplitDivider.Hint", bundle: .module))
        divider.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: String(localized: "Reset split", bundle: .module)) { [weak self] in
                switch self {
                case let host?:
                    host.equalizeSplitSizes()
                    return true
                case nil: return false
                }
            }
        ])
        divider.onDoubleClick = { [weak self] in self?.equalizeSplitSizes() }
        divider.dividerState = { [weak controller] in
            controller.flatMap { controller in
                controller.splitViewItems.first.map { first in
                    WorkbenchDividerSplitView.DividerState(
                        extent: first.viewController.view.frame.size[keyPath: split.axis.lanes.length], collapsedIndex: controller.splitViewItems.firstIndex(where: \.isCollapsed))
                }
            }
        }
        divider.onDragFinished = { [weak self, weak divider] state in
            switch (self, divider) {
            case (let host?, let view?): host.commitDivider(splitID: split.id, axis: split.axis, state: state, in: view)
            default: break
            }
        }
        controller.splitView = divider
        [split.first, split.second].forEach { child in
            let item = NSSplitViewItem(viewController: buildNode(child))
            update(item, for: child)
            controller.addSplitViewItem(item)
        }
        return controller
    }

    private func updateChromeMetrics(in controller: NSSplitViewController) {
        (controller as? WorkbenchNodeSplitController)?.dividerHitHalo = metrics.dividerHitHalo
        (controller.splitView as? WorkbenchDividerSplitView)?.accessibilityStepFraction = metrics.dividerAccessibilityStep
        controller.splitViewItems.forEach { item in
            switch item.viewController as? NSSplitViewController {
            case let nested?: updateChromeMetrics(in: nested)
            case nil: break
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
                @MainActor func containsFocus() -> Bool { FocusTrap.containsResponder(window.firstResponder, inside: root) }
                @MainActor func restoreRemembered() -> Bool {
                    switch paneResponders[pane]?.view {
                    case let view? where (view === root || view.isDescendant(of: root)) && FocusRestoreStack.canRestore(view, in: window): window.makeFirstResponder(view) && containsFocus()
                    default: false
                    }
                }
                let restored =
                    responder == pane || restoreRemembered() || tabSlots(in: root).contains { slot in slot.focusContent(in: window) }
                    || (FocusTrap.focusInitialTarget(inside: root, in: window) && containsFocus()) || (root.acceptsFirstResponder && window.makeFirstResponder(root) && containsFocus())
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

    private func tabSlots(in root: NSView) -> [WorkbenchTabSlotView] { (root as? WorkbenchTabSlotView).map { [$0] } ?? root.subviews.flatMap(tabSlots(in:)) }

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

    func applyTree(_ updated: SplitTree<Pane>, motionPolicy: MotionPolicy = .system, animated: Bool = false) {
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

    func equalizeSplitSizes(animated: Bool = true) {
        let next = tree.equalized()
        switch next == tree ? nil : next {
        case let updated?:
            applyTree(updated, motionPolicy: motionPolicy, animated: animated)
            onTreeChanged?(updated)
        case nil: break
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

    private func update(_ item: NSSplitViewItem, for node: SplitTree<Pane>.Node) {
        let size =
            switch node {
            case .leaf(let pane): sizes[pane]
            case .split, .empty: nil as PanelSize?
            }
        item.minimumThickness = size?.minimum ?? NSSplitViewItem.unspecifiedDimension
        item.maximumThickness = size?.maximum ?? NSSplitViewItem.unspecifiedDimension
        item.holdingPriority = size?.holdingPriority.map(NSLayoutConstraint.Priority.init(rawValue:)) ?? .defaultLow
        item.canCollapse = size?.isCollapsible ?? false
    }

    private func updateSizes(in controller: NSSplitViewController, for node: SplitTree<Pane>.Node) {
        switch node {
        case .split(let split):
            zip(controller.splitViewItems, [split.first, split.second]).forEach { item, child in
                update(item, for: child)
                switch item.viewController as? NSSplitViewController {
                case let nested?: updateSizes(in: nested, for: child)
                case nil: break
                }
            }
        case .empty, .leaf: break
        }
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
        switch (node, controller as? NSSplitViewController) {
        case (.split(let split), let host?) where host.splitViewItems.count == 2:
            let first = host.splitViewItems[0]
            let second = host.splitViewItems[1]
            switch split.collapsedBranch {
            case .first:
                second.isCollapsed = false
                first.isCollapsed = first.canCollapse
            case .second:
                first.isCollapsed = false
                second.isCollapsed = second.canCollapse
            case nil:
                first.isCollapsed = false
                second.isCollapsed = false
            }

            let (start, priorFirst, priorSecond): (Double, SplitTree<Pane>.Node?, SplitTree<Pane>.Node?) =
                switch previous {
                case .split(let prior) where prior.id == split.id: (prior.ratio, prior.first, prior.second)
                default: (split.ratio, nil, nil)
                }
            let divider = host.splitView
            let available = max(0, divider.bounds.size[keyPath: split.axis.lanes.length] - divider.dividerThickness)
            switch (available, first.isCollapsed, second.isCollapsed) {
            case (0, _, _), (_, true, _), (_, _, true): break
            default:
                let proposed = available * (start + (split.ratio - start) * progress)
                let nativeMinimum = divider.minPossiblePositionOfDivider(at: 0)
                let nativeMaximum = divider.maxPossiblePositionOfDivider(at: 0)
                let firstMinimum = first.minimumThickness == NSSplitViewItem.unspecifiedDimension ? 0 : first.minimumThickness
                let secondMinimum = second.minimumThickness == NSSplitViewItem.unspecifiedDimension ? 0 : second.minimumThickness
                let firstMaximum = first.maximumThickness == NSSplitViewItem.unspecifiedDimension ? .infinity : first.maximumThickness
                let secondMaximum = second.maximumThickness == NSSplitViewItem.unspecifiedDimension ? .infinity : second.maximumThickness
                let lower = max(nativeMinimum, firstMinimum, available - secondMaximum)
                let upper = min(nativeMaximum, firstMaximum, available - secondMinimum)
                let position = lower <= upper ? min(max(proposed, lower), upper) : min(max(proposed, nativeMinimum), nativeMaximum)
                let currentExtent = first.viewController.view.frame.size[keyPath: split.axis.lanes.length]
                switch position == currentExtent ? nil : position {
                case let target?: divider.setPosition(target, ofDividerAt: 0)
                case nil: break
                }
            }
            position(split.first, previous: priorFirst, in: first.viewController, progress: progress)
            position(split.second, previous: priorSecond, in: second.viewController, progress: progress)
        default: break
        }
    }

    private func commitDivider(splitID: UUID, axis: LayoutAxis, state: WorkbenchDividerSplitView.DividerState, in splitView: NSSplitView) {
        let available = splitView.bounds.size[keyPath: axis.lanes.length] - splitView.dividerThickness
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
            switch next == tree ? nil : next {
            case let updated?:
                stopAnimation()
                tree = updated
                switch collapsed {
                case nil where !SplitTree<Pane>.ratioLimits.contains(ratio): applySplitPositions()
                default: break
                }
                onTreeChanged?(updated)
            case nil: break
            }
        default: break
        }
    }
}

@MainActor final class WorkbenchWindow<Pane> {
    weak var window: NSWindow?
    var neighbor: ((Pane, MoveCommandDirection) -> Pane?)?
    var requestFocus: ((Pane) -> Void)?

    func confirmClose(_ prompt: LocalizedStringResource, overlays: OverlayController?) async -> Bool {
        switch (overlays, window) {
        case (let overlays?, _):
            let confirmation = await Result { () async throws(CancellationError) in try await overlays.confirm(OverlayConfirmConfiguration(prompt)) }
            return switch confirmation {
            case .success(let confirmed): confirmed == true
            case .failure: false
            }
        case (nil, let window?):
            let alert = NSAlert()
            alert.messageText = String(localized: prompt)
            alert.addButton(withTitle: String(localized: "Close", bundle: .module))
            alert.addButton(withTitle: String(localized: "Cancel", bundle: .module))
            return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
        case (nil, nil): return false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var workbenchMetrics = WorkbenchMetrics.standard }

extension View {
    public func panel(
        _ title: LocalizedStringResource, systemImage: String? = nil, size: PanelSize? = nil, isDirty: Bool = false, isPinned: Bool = false, closePrompt: LocalizedStringResource? = nil,
        shouldClose: (@MainActor @Sendable () async -> Bool)? = nil
    ) -> some View {
        containerValue(\.workbenchPanel, PanelDescriptor(title: title, systemImage: systemImage, size: size, isDirty: isDirty, isPinned: isPinned, closePrompt: closePrompt, shouldClose: shouldClose))
    }

    public func workbenchMetrics(_ metrics: WorkbenchMetrics) -> some View { environment(\.workbenchMetrics, metrics) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Workbench<Pane: Hashable & Sendable, Content: View>: View {
    // --- [CONFIGURATION]

    private struct Persistence {
        let decode: (Data) -> WorkbenchWindowState<Pane>?
        let encode: (WorkbenchWindowState<Pane>) -> Data?
    }

    private struct Entry: Identifiable {
        let id: Pane
        let content: Subview
        let descriptor: PanelDescriptor?
    }

    private struct LayoutAdmission: Equatable {
        let panes: Set<Pane>
        let collapsible: Set<Pane>
        let desired: WorkbenchWindowState<Pane>

        func apply(_ tree: SplitTree<Pane>) -> SplitTree<Pane> { tree.retaining(panes.contains).admittingCollapse(where: collapsible.contains) }
    }

    private let layout: Binding<SplitTree<Pane>>?
    private let windowState: Binding<WorkbenchWindowState<Pane>>?
    private let standard: SplitTree<Pane>?
    private let panes: [Pane]
    private let persistence: Persistence?
    private let visibilityID: ((Pane) -> CommandID?)?
    private let content: @MainActor (Pane) -> Content
    private var canSplit: @MainActor (Pane, SplitPlacement) -> Bool = { _, _ in true }
    private var restoreLayout: (@MainActor (NavigationDirection, WorkbenchWindowState<Pane>) -> WorkbenchWindowState<Pane>)?
    private var top: [NSViewController] = []
    private var bottom: [NSViewController] = []

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @SceneStorage private var storedLayout: Data?

    @State private var history: SplitTreeHistory<Pane>
    @State private var hydrated = false
    @State private var activePane: Pane?
    @State private var animating: SplitTree<Pane>?
    @State private var dragSource: (id: UUID, pane: Pane)?
    @State private var closeRequest: Pane?
    @State private var closing: Set<Pane> = []
    @State private var pinned: Set<Pane> = []
    @State private var window = WorkbenchWindow<Pane>()

    public init(_ layout: Binding<SplitTree<Pane>>, panes: [Pane], historyDepth: Int = 64, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.layout = layout
        windowState = nil
        standard = nil
        self.panes = Array(OrderedSet(panes))
        persistence = nil
        visibilityID = nil
        self.content = content
        _storedLayout = SceneStorage("interface.workbench")
        _history = State(initialValue: SplitTreeHistory(initial: layout.wrappedValue, maxDepth: historyDepth))
    }

    public init(_ state: Binding<WorkbenchWindowState<Pane>>, panes: [Pane], historyDepth: Int = 64, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        layout = nil
        windowState = state
        standard = nil
        self.panes = Array(OrderedSet(panes))
        persistence = nil
        visibilityID = nil
        self.content = content
        _storedLayout = SceneStorage("interface.workbench")
        _history = State(initialValue: SplitTreeHistory(initial: state.wrappedValue.tree, maxDepth: historyDepth))
        _activePane = State(initialValue: state.wrappedValue.activePane)
    }

    public init(
        standard layout: SplitTree<Pane>, storage: String? = "interface.workbench.\(String(reflecting: Pane.self))", historyDepth: Int = 64,
        @ContentBuilder content: @escaping @MainActor (Pane) -> Content
    ) where Pane: Codable & CaseIterable {
        self.layout = nil
        windowState = nil
        standard = layout
        panes = Array(Pane.allCases)
        persistence = storage.map { _ in
            Persistence(
                decode: { data in
                    let decoded = Result { () throws(DecodingError) in try DecodingError.converting(at: []) { try JSONDecoder().decode(WorkbenchWindowState<Pane>.self, from: data) } }
                    switch decoded {
                    case .success(let state): return state
                    case .failure(let error):
                        workbenchLogger.debug("Ignored undecodable workbench layout", metadata: ["error": "\(error)"])
                        return nil
                    }
                },
                encode: { state in
                    let encoded = Result { () throws(EncodingError) in try EncodingError.converting(state, at: []) { try JSONEncoder().encode(state) } }
                    switch encoded {
                    case .success(let data): return data
                    case .failure(let error):
                        workbenchLogger.warning("Failed to encode workbench layout", metadata: ["error": "\(error)"])
                        return nil
                    }
                })
        }
        visibilityID = { pane in
            let encoded = Result { () throws(EncodingError) in try EncodingError.converting(pane, at: []) { try JSONEncoder(outputFormatting: .sortedKeys).encode([pane]) } }
            switch encoded {
            case .success(let identity): return CommandID(rawValue: "interface.workbench.visibility.\(identity.base64EncodedString())")
            case .failure(let error):
                workbenchLogger.warning("Failed to encode workbench pane visibility identity", metadata: ["error": "\(error)"])
                return nil
            }
        }
        self.content = content
        _storedLayout = SceneStorage(storage ?? "interface.workbench")
        _history = State(initialValue: SplitTreeHistory(initial: layout, maxDepth: historyDepth))
    }

    public func allowsSplit(_ policy: @escaping @MainActor (Pane, SplitPlacement) -> Bool) -> Self {
        var workbench = self
        workbench.canSplit = policy
        return workbench
    }

    func restoresLayout(_ restore: @escaping @MainActor (NavigationDirection, WorkbenchWindowState<Pane>) -> WorkbenchWindowState<Pane>) -> Self {
        var workbench = self
        workbench.restoreLayout = restore
        return workbench
    }

    public func accessories(top: [NSViewController] = [], bottom: [NSViewController] = []) -> Self {
        var workbench = self
        workbench.top = top
        workbench.bottom = bottom
        return workbench
    }

    // --- [PRESENTATION]

    public var body: some View {
        let available = Set(panes)
        let active = windowState?.wrappedValue.activePane ?? activePane ?? history.current.visiblePanes.first
        let declared = ForEach(panes, id: \.self) { pane in
            content(pane).environment(\.commandScopeDepth, pane == active ? commandScopeDepth.map { $0 + 1 } : nil).containerValue(\.workbenchPaneID, ConcurrencyExtras.AnyHashableSendable(pane))
        }
        return Group(subviews: declared) { children in mounted(children, available: available) }.onAppear {
            switch (hydrated, storedLayout.flatMap { persistence?.decode($0) }) {
            case (false, let saved?):
                history = SplitTreeHistory(initial: saved.tree.retaining(available.contains), maxDepth: history.maxDepth)
                activePane = saved.activePane
            default: break
            }
            hydrated = true
        }.observeWindow(onChange: { window.window = $0 })
    }

    private func mounted(_ children: SubviewsCollection, available: Set<Pane>) -> some View {
        let identified = children.compactMap { child -> (Pane, Entry)? in
            (child.containerValues.workbenchPaneID?.base as? Pane).map { id in (id, Entry(id: id, content: child, descriptor: child.containerValues.workbenchPanel)) }
        }
        let entries = OrderedDictionary(identified, uniquingKeysWith: { first, _ in first })
        let sizes = Dictionary(uniqueKeysWithValues: entries.compactMap { id, entry in entry.descriptor?.size.map { (id, $0) } })
        let current = WorkbenchWindowState(history.current, activePane: activePane)
        let external = windowState?.wrappedValue ?? layout.map { binding in WorkbenchWindowState(binding.wrappedValue, activePane: activePane) }
        let input = LayoutAdmission(panes: available, collapsible: Set(sizes.compactMap { id, size in size.isCollapsible ? id : nil }), desired: external ?? current)
        let tree = input.apply(input.desired.tree)
        let active = current.replacingTree(tree, activating: input.desired.activePane).activePane
        let host = WorkbenchRepresentable(
            tree: tree, activePane: active, motionPolicy: motionPolicy, renderActivity: renderActivity, motion: theme.motion, metrics: metrics, initialSize: theme.panels.fallbackSize,
            animated: animating == tree, sizes: sizes, top: top, bottom: bottom, window: window, onTreeChanged: { next in commit(next) },
            onFocusChanged: { pane in
                let current = windowState?.wrappedValue.tree ?? layout?.wrappedValue ?? history.current
                publish(history.committing(input.apply(current)), activating: pane)
            }, content: { pane in paneView(pane, entry: entries[pane], entries: entries, tree: tree, isActive: active == pane) })
        let pinned = Set(entries.values.compactMap { entry in entry.descriptor?.isPinned == true ? entry.id : nil })
        return host.commands(LocalizedStringResource("Panels", bundle: .module)) { commands(tree: tree, active: active.flatMap { entries[$0] }, entries: entries) }.onChange(of: input, initial: true) {
            _, input in
            let admitted = history.admitting(input.apply)
            let next = admitted.committing(input.apply(input.desired.tree))
            let needsPublish = next != history || active != activePane || (external != nil && external?.tree != tree)
            switch needsPublish ? next : nil {
            case let next?: publish(next, activating: input.desired.activePane)
            case nil: break
            }
        }.onChange(of: pinned, initial: true) { _, current in self.pinned = current }.task(id: closeRequest) {
            switch closeRequest {
            case let pane?:
                await close(pane, descriptor: entries[pane]?.descriptor)
                closeRequest = closeRequest == pane ? nil : closeRequest
            case nil: break
            }
        }
    }

    private func commands(tree: SplitTree<Pane>, active: Entry?, entries: OrderedDictionary<Pane, Entry>) -> [Command] {
        let activePane = active?.id
        let canClose = active.map { entry in entry.descriptor?.isPinned != true && !closing.contains(entry.id) } ?? false
        let zoomed = tree.zoomedPane != nil
        let frames = tree.settingZoom(nil).normalizedFrames()
        let zoomTitle: LocalizedStringResource = zoomed ? LocalizedStringResource("Restore Panel Layout", bundle: .module) : LocalizedStringResource("Zoom Panel", bundle: .module)

        return [
            Command(.closePane, LocalizedStringResource("Close Panel", bundle: .module), systemImage: "xmark", isEnabled: canClose) {
                switch active {
                case let entry?: await close(entry.id, descriptor: entry.descriptor)
                case nil: break
                }
            }.targeting(activePane),
            Command(.zoomPane, zoomTitle, systemImage: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", isEnabled: activePane != nil && tree.count > 1) {
                commit(history.current.settingZoom(zoomed ? nil : activePane))
            }.targeting(activePane),
            Command(.equalizePanes, LocalizedStringResource("Equalize Panels", bundle: .module), systemImage: "rectangle.split.2x1", isEnabled: tree != tree.equalized()) {
                commit(history.current.equalized(), animated: true)
            },
            Command(.undoLayout, LocalizedStringResource("Undo Layout Change", bundle: .module), systemImage: "arrow.uturn.backward", isEnabled: history.canUndo) {
                switch history.undoing() {
                case let previous?: publish(previous, traversing: .back)
                case nil: break
                }
            },
            Command(.redoLayout, LocalizedStringResource("Redo Layout Change", bundle: .module), systemImage: "arrow.uturn.forward", isEnabled: history.canRedo) {
                switch history.redoing() {
                case let next?: publish(next, traversing: .forward)
                case nil: break
                }
            },
            Command(.previousPane, LocalizedStringResource("Previous Panel", bundle: .module), isEnabled: tree.visiblePanes.count > 1) {
                publish(history, activating: history.current.orderedNeighbor(of: activePane, direction: .back))
            }.targeting(activePane),
            Command(.nextPane, LocalizedStringResource("Next Panel", bundle: .module), isEnabled: tree.visiblePanes.count > 1) {
                publish(history, activating: history.current.orderedNeighbor(of: activePane, direction: .forward))
            }.targeting(activePane)
        ]
            + (standard.map { standard in
                let canInsert = tree.isEmpty || tree.insertion(beside: activePane, allows: canSplit) != nil
                return [Command(.resetLayout, LocalizedStringResource("Reset Panel Layout", bundle: .module), systemImage: "arrow.counterclockwise", isEnabled: tree != standard) { commit(standard) }]
                    + entries.values.compactMap { entry in
                        let title = String(localized: entry.descriptor?.title ?? "\(String(describing: entry.id))")
                        let hides = tree.contains(entry.id) && frames[entry.id]?.isEmpty != true
                        let label: LocalizedStringResource = hides ? LocalizedStringResource("Hide \(title)", bundle: .module) : LocalizedStringResource("Show \(title)", bundle: .module)
                        let enabled = hides ? entry.descriptor?.isPinned != true && !closing.contains(entry.id) : tree.contains(entry.id) || canInsert
                        let hide: @MainActor @Sendable () async -> Void = { await close(entry.id, descriptor: entry.descriptor) }
                        let reveal: @MainActor @Sendable () async -> Void = { show(entry.id, beside: activePane) }
                        return visibilityID?(entry.id).map { id in Command(id, label, systemImage: entry.descriptor?.systemImage, isEnabled: enabled, action: hides ? hide : reveal).targeting(hides) }
                    }
            } ?? [])
    }

    private func paneView(_ pane: Pane, entry: Entry?, entries: OrderedDictionary<Pane, Entry>, tree: SplitTree<Pane>, isActive: Bool) -> some View {
        let descriptor = entry?.descriptor
        return WorkbenchPaneView(
            descriptor: descriptor, content: entry?.content, isActive: isActive,
            onActivate: {
                window.requestFocus?(pane)
                publish(history, activating: pane)
            }, onClose: { closeRequest = pane },
            onMoveFocus: { direction in
                switch window.neighbor?(pane, direction) {
                case let target?: publish(history, activating: target)
                case nil: break
                }
            },
            drag: {
                let id = UUID()
                dragSource = (id, pane)
                return SplitDropPayload(id: id)
            }, acceptsDrop: { id, zone in dragSource.map { source in source.id == id && canMove(source.pane, onto: pane, zone: zone, in: history.current) } ?? false },
            onDrop: { id, zone in
                switch dragSource {
                case let source? where source.id == id:
                    dragSource = nil
                    move(source.pane, onto: pane, zone: zone)
                default: break
                }
            }, destinations: tree.leaves.filter { $0 != pane }.compactMap { id in entries[id].map { entry in (id: id, title: entry.descriptor?.title ?? "\(String(describing: id))") } },
            canMove: { target, zone in canMove(pane, onto: target, zone: zone, in: history.current) }, move: { target, zone in move(pane, onto: target, zone: zone) })
    }

    // --- [LAYOUT]

    private func commit(_ next: SplitTree<Pane>, activating pane: Pane? = nil, animated: Bool = false) {
        let available = Set(panes)
        let update = history.committing(next.retaining(available.contains))
        animating = animated ? update.current : nil
        publish(update, activating: pane)
    }

    private func publish(_ next: SplitTreeHistory<Pane>, activating pane: Pane? = nil, traversing direction: NavigationDirection? = nil) {
        let proposed = WorkbenchWindowState(history.current, activePane: activePane).replacingTree(next.current, activating: pane)
        history = next
        let state = direction.flatMap { restoreLayout?($0, proposed) } ?? proposed
        activePane = state.activePane
        switch layout {
        case let binding? where binding.wrappedValue != next.current: binding.wrappedValue = next.current
        default: break
        }
        switch windowState {
        case let binding? where binding.wrappedValue != state: binding.wrappedValue = state
        default: break
        }
        switch hydrated ? persistence?.encode(state) : nil {
        case let encoded?: storedLayout = encoded
        case nil: break
        }
    }

    private func show(_ pane: Pane, beside target: Pane?) { commit(history.current.revealing(pane, beside: target, allows: canSplit), activating: pane) }

    private func canMove(_ pane: Pane, onto target: Pane, zone: SplitDropZone, in tree: SplitTree<Pane>) -> Bool {
        pane != target && tree.contains(pane) && tree.contains(target) && (zone.placement.map { canSplit(target, $0) } ?? true)
    }

    private func move(_ pane: Pane, onto target: Pane, zone: SplitDropZone) {
        let current = history.current
        let next: SplitTree<Pane>? =
            switch (canMove(pane, onto: target, zone: zone, in: current), zone.placement) {
            case (true, let placement?): current.removing(pane).inserting(pane, relativeTo: target, placement: placement)
            case (true, nil): current.swapping(pane, with: target)
            case (false, _): nil
            }
        switch next {
        case let tree?: commit(tree.revealing(pane), activating: pane)
        case nil: break
        }
    }

    private func close(_ pane: Pane, descriptor: PanelDescriptor?) async {
        switch (history.current.contains(pane), descriptor?.isPinned == true, closing.contains(pane)) {
        case (true, false, false):
            closing.insert(pane)
            defer { closing.remove(pane) }
            let permitted = await descriptor?.permitsClose { prompt in await window.confirmClose(prompt, overlays: overlays) } ?? true
            let canRemove = permitted && !Task.isCancelled && !pinned.contains(pane) && history.current.contains(pane)
            switch canRemove ? pane : nil {
            case let target?: commit(history.current.removing(target))
            case nil: break
            }
        default: break
        }
    }
}

private struct WorkbenchRepresentable<Pane: Hashable & Sendable, Content: View>: NSViewControllerRepresentable {
    let tree: SplitTree<Pane>
    let activePane: Pane?
    let motionPolicy: MotionPolicy
    let renderActivity: RenderActivity
    let motion: MotionScale
    let metrics: WorkbenchMetrics
    let initialSize: CGSize
    let animated: Bool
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
        controller.onTreeChanged = onTreeChanged
        controller.onFocusChanged = onFocusChanged
        controller.updateActivity(renderActivity)
        controller.configure(sizes: sizes, top: top, bottom: bottom, motion: motion, metrics: metrics)
        controller.requestFocus(activePane)
        return controller
    }

    func updateNSViewController(_ controller: WorkbenchSplitViewController<Pane, ScopedHostedContent<Content>>, context: Context) {
        let environment = context.environment
        controller.onTreeChanged = onTreeChanged
        controller.onFocusChanged = onFocusChanged
        controller.updateActivity(renderActivity)
        controller.contentBuilder = { pane in ScopedHostedContent(content: content(pane), environment: environment) }
        controller.applyTree(tree, motionPolicy: motionPolicy, animated: animated)
        controller.configure(sizes: sizes, top: top, bottom: bottom, motion: motion, metrics: metrics)
        controller.refreshVisibleHosts()
        let focusUpdate: Pane?? = activePane == controller.requestedFocus ? nil : .some(activePane)
        switch focusUpdate {
        case let target?: controller.requestFocus(target)
        case nil: break
        }
    }
}

private struct WorkbenchPaneView<Pane: Hashable & Sendable>: View {
    let descriptor: PanelDescriptor?
    let content: Subview?
    let isActive: Bool
    let onActivate: @MainActor () -> Void
    let onClose: @MainActor () -> Void
    let onMoveFocus: @MainActor (MoveCommandDirection) -> Void
    let drag: @MainActor () -> SplitDropPayload
    let acceptsDrop: @MainActor (UUID, SplitDropZone) -> Bool
    let onDrop: @MainActor (UUID, SplitDropZone) -> Void
    let destinations: [(id: Pane, title: LocalizedStringResource)]
    let canMove: @MainActor (Pane, SplitDropZone) -> Bool
    let move: @MainActor (Pane, SplitDropZone) -> Void

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @FocusState private var isHeaderFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            descriptor.map(header)
            Group {
                switch content {
                case let content?: content
                case nil: ProgressView(WorkbenchStrings.loading)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.focusable(interactions: .activate).focusSection().onMoveCommand(perform: onMoveFocus).modifier(
            WorkbenchZoneDrop(validate: { id, zone in id.map { acceptsDrop($0, zone) } == true }, perform: onDrop))
    }

    private func header(_ panel: PanelDescriptor) -> some View {
        let title = String(localized: panel.title)
        let isHeaderActive = isActive && appearsActive
        return HStack(spacing: metrics.headerItemSpacing ?? theme.spacing.sm) {
            Button(action: onActivate) {
                HStack(spacing: metrics.headerLabelSpacing ?? theme.spacing.xs) {
                    panel.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
                    Text(panel.title).lineLimit(1)
                    panel.isDirty ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text("Unsaved Changes", bundle: .module)) : nil
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain).focused($isHeaderFocused).focusEffectDisabled().focusVisibleRing(isFocused: isHeaderFocused).draggable(SplitDropPayload.self) { drag() }

            panel.isPinned ? Image(systemName: "pin.fill").accessibilityLabel(Text("Pinned", bundle: .module)) : nil
            panel.isPinned
                ? nil
                : Button(action: onClose) { Image(systemName: "xmark").accessibilityLabel(Text(WorkbenchStrings.closeNamed(title))) }.buttonStyle(.borderless).help(
                    Text(WorkbenchStrings.closeNamed(title)))
        }.font(theme.typography.caption).padding(.horizontal, metrics.headerHorizontalPadding ?? theme.spacing.sm).padding(.vertical, metrics.headerVerticalPadding ?? theme.spacing.xs).surface(
            .track(.bar), in: Rectangle()
        ).foregroundStyle(isHeaderActive ? theme.colors.primary : theme.colors.secondary).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity).contextMenu {
            panel.isPinned ? nil : Button(WorkbenchStrings.closeNamed(title), action: onClose)
            destinations.isEmpty
                ? nil
                : Menu(LocalizedStringResource("Move Panel", bundle: .module)) {
                    ForEach(destinations, id: \.id) { target in
                        Menu(target.title) { ForEach(SplitDropZone.allCases, id: \.self) { zone in Button(zone.menuTitle) { move(target.id, zone) }.disabled(!canMove(target.id, zone)) } }
                    }
                }
        }
    }
}

private struct SplitDropZonePreview: View {
    let zone: SplitDropZone

    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics

    var body: some View {
        let band = SplitDropZone.clampedEdgeFraction(metrics.dropZoneEdgeFraction)
        let (width, height, alignment): (CGFloat, CGFloat, Alignment) =
            switch zone {
            case .leading: (band, 1, .leading)
            case .trailing: (band, 1, .trailing)
            case .top: (1, band, .top)
            case .bottom: (1, band, .bottom)
            case .center: (1, 1, .center)
            }
        let opacity = metrics.dropPreviewOpacity ?? theme.controls.subtleOpacity
        GeometryReader { proxy in
            Rectangle().fill(theme.colors.accent.swiftUIColor.opacity(opacity)).frame(width: proxy.size.width * width, height: proxy.size.height * height).frame(
                maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct WorkbenchZoneDrop: ViewModifier {
    let validate: (UUID?, SplitDropZone) -> Bool
    let perform: (UUID, SplitDropZone) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.workbenchMetrics) private var metrics
    @State private var preview: SplitDropZone?

    func body(content: Content) -> some View {
        let edgeFraction = metrics.dropZoneEdgeFraction
        return content.contentShape(.rect).dropDestination(for: SplitDropPayload.self) { payloads, session in
            let zone = SplitDropZone.resolve(session, layoutDirection: direction, edgeFraction: edgeFraction)
            switch payloads.first?.id {
            case let id? where validate(id, zone): perform(id, zone)
            default: break
            }
            preview = nil
        }.onDropSessionUpdated { session in
            let zone = SplitDropZone.resolve(session, layoutDirection: direction, edgeFraction: edgeFraction)
            let token = session.localSession?.draggedItemIDs(for: UUID.self).first
            let next: SplitDropZone? =
                switch session.phase {
                case .entering, .active: validate(token, zone) ? zone : nil
                case .exiting, .ended, .dataTransferCompleted: nil
                @unknown default: nil
                }
            switch preview == next {
            case false: preview = next
            case true: break
            }
        }.dropConfiguration { session in
            let zone = SplitDropZone.resolve(session, layoutDirection: direction, edgeFraction: edgeFraction)
            let token = session.localSession?.draggedItemIDs(for: UUID.self).first
            return DropConfiguration(operation: validate(token, zone) ? .move : .cancel)
        }.overlay { preview.map { zone in SplitDropZonePreview(zone: zone) } }
    }
}
