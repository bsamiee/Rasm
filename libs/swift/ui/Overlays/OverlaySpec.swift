public import AppKit
public import Appearance
public import CasePaths
public import Foundation
public import Motion
public import Pointer
public import QuartzCore
public import SwiftUI
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlayBand: Int, Comparable, CaseIterable, Hashable, Sendable {
    case background = 0
    case floating = 1
    case backdrop = 2
    case modal = 3
    case popover = 4
    case toast = 5
    case hud = 6
    case tooltip = 7
    case notch = 8

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum OverlayLane: String, CaseIterable, Codable, Hashable, Sendable {
    case drawer
    case sheet
    case dialog
    case popover
    case tooltip
    case toast
    case banner
    case commandPalette
    case hud
    case floatingPanel
    case notch

    public var defaults: (band: OverlayBand, backend: OverlayBackend, queue: OverlayQueue, placement: OverlayPlacement) {
        switch self {
            case .drawer:
                (.modal, .inWindow, .oneByOneWaitFinish, .bottom)
            case .sheet:
                (.modal, .inWindow, .oneByOneWaitFinish, .center)
            case .dialog:
                (.modal, .inWindow, .oneByOneWaitFinish, .center)
            case .popover:
                (.popover, .inWindow, .oneByOne, .top)
            case .tooltip:
                (.tooltip, .panel(.tooltip), .oneByOne, .top)
            case .toast:
                (.toast, .inWindow, .multiple(capacity: 3, order: .fifo), .bottomTrailing)
            case .banner:
                (.toast, .inWindow, .multiple(capacity: 3, order: .fifo), .top)
            case .commandPalette:
                (.modal, .inWindow, .oneByOneWaitFinish, .center)
            case .hud:
                (.hud, .panel(.hud), .priorityClaims(capacity: 1), .top)
            case .floatingPanel:
                (.floating, .panel(.launcher), .multiple(capacity: 2, order: .lifo), .center)
            case .notch:
                (.notch, .notch(NotchGeometry()), .priorityClaims(capacity: 1), .top)
        }
    }

    public var defaultBand: OverlayBand { defaults.band }
    public var defaultBackend: OverlayBackend { defaults.backend }
    public var defaultQueue: OverlayQueue { defaults.queue }
    public var defaultPlacement: OverlayPlacement { defaults.placement }
}

public enum OverlayBackend: Equatable, Sendable {
    case inWindow
    case panel(PanelArchetype, placement: PanelPlacement? = nil)
    case notch(NotchGeometry, bleed: CGFloat = 0)
}

public enum OverlayPlacement: Equatable, Hashable, CaseIterable, Sendable {
    case topLeading
    case top
    case topTrailing
    case leading
    case center
    case trailing
    case bottomLeading
    case bottom
    case bottomTrailing

    public var alignment: Alignment {
        switch self {
            case .topLeading: .topLeading
            case .top: .top
            case .topTrailing: .topTrailing
            case .leading: .leading
            case .center: .center
            case .trailing: .trailing
            case .bottomLeading: .bottomLeading
            case .bottom: .bottom
            case .bottomTrailing: .bottomTrailing
        }
    }

    public var panelAnchorEdge: PanelAnchorEdge {
        switch self {
            case .topLeading, .top, .topTrailing: .top
            case .bottomLeading, .bottom, .bottomTrailing, .center: .bottom
            case .leading: .leading
            case .trailing: .trailing
        }
    }
}

public enum OverlayDisplayOrder: Equatable, Hashable, Sendable {
    case fifo
    case lifo
    case priority
}

public enum OverlayQueue: Equatable, Hashable, Sendable {
    case oneByOne
    case oneByOneWaitFinish
    case multiple(capacity: Int, order: OverlayDisplayOrder = .fifo)
    case priorityClaims(capacity: Int = 1)

    public var capacity: Int {
        switch self {
            case .oneByOne, .oneByOneWaitFinish: 1
            case .multiple(let capacity, _), .priorityClaims(let capacity): max(1, capacity)
        }
    }

    public var waitsForDepartureFinish: Bool {
        self == .oneByOneWaitFinish
    }

    public var preemptsLowerPriority: Bool {
        if case .priorityClaims = self { return true }
        return false
    }

    public var displayOrder: OverlayDisplayOrder {
        switch self {
            case .oneByOne, .oneByOneWaitFinish, .priorityClaims: .priority
            case .multiple(_, let order): order
        }
    }
}

public enum OverlayMaterialPreset: Equatable, Hashable, Sendable {
    case regular
    case clear
    case opaque(Palette.Role = .overlay)

    public var surfaceTier: SurfaceTier {
        switch self {
            case .regular: .panel
            case .clear: .clearPanel
            case .opaque(let role): .opaque(role)
        }
    }
}

public enum OverlayReplacementTransition: Equatable, Hashable, Sendable {
    case crossfade
    case slide(edge: Edge, offset: CGFloat = 16)
    case scaleFade(scale: CGFloat = 0.94, anchor: UnitPoint = .center, blur: CGFloat = 0)
    case materialize
    case instant

    public func policyTransition(policy: MotionPolicy, fallback: MotionFallback = .fade) -> some Transition {
        OverlayTransitionBody(kind: self, policy: policy, fallback: fallback)
    }
}

public enum OverlayCloseReason: Equatable, Hashable, Sendable {
    case programmatic
    case escape
    case backdropTap
    case gesture
    case timeout
    case replaced
    case resignedKey
    case outsideClick
    case invalidated
    case ownerReleased
    case withdrawn

    public var endReason: OverlayEndReason {
        switch self {
            case .programmatic, .escape, .backdropTap, .gesture, .resignedKey, .outsideClick:
                .dismissed
            case .timeout:
                .timedOut
            case .replaced:
                .replaced
            case .invalidated:
                .invalidated
            case .ownerReleased:
                .ownerReleased
            case .withdrawn:
                .withdrawn
        }
    }

    public var allowsVeto: Bool {
        switch self {
            case .programmatic, .escape, .backdropTap, .gesture, .resignedKey, .outsideClick:
                true
            case .timeout, .replaced, .invalidated, .ownerReleased, .withdrawn:
                false
        }
    }
}

public enum OverlayCloseDecision: Equatable, Hashable, Sendable {
    case allow
    case refuse
}

public typealias OverlayCloseVeto = @MainActor @Sendable (OverlayCloseReason) async -> OverlayCloseDecision

public enum OverlayEndReason: Equatable, Hashable, Sendable {
    case dismissed
    case replaced
    case replacementUnavailable
    case timedOut
    case invalidated
    case ownerReleased
    case withdrawn
}

@CasePathable
public enum OverlayLifecyclePhase: Equatable, Sendable {
    case queued
    case presenting
    case presented
    case awaitingCloseVeto(OverlayCloseReason)
    case dismissing(OverlayEndReason)
    case finished(OverlayEndReason)

    public var isLive: Bool {
        switch self {
            case .presenting, .presented, .awaitingCloseVeto: true
            case .queued, .dismissing, .finished: false
        }
    }

    public var isActiveOrDeparting: Bool {
        switch self {
            case .presenting, .presented, .awaitingCloseVeto, .dismissing: true
            case .queued, .finished: false
        }
    }
}

@CasePathable
public enum OverlayOutcome<Output: Sendable>: Sendable {
    case completed(Output)
    case ended(OverlayEndReason)

    public var value: Output? {
        if case .completed(let value) = self { return value }
        return nil
    }

    public var endReason: OverlayEndReason? {
        if case .ended(let reason) = self { return reason }
        return nil
    }
}

extension OverlayOutcome: Equatable where Output: Equatable {}

public enum OverlayReplacementMode: Equatable, Hashable, Sendable {
    case required(UUID)
    case preferred(UUID)

    public var targetID: UUID {
        switch self {
            case .required(let id), .preferred(let id): id
        }
    }

    public func retargeted(to id: UUID) -> Self {
        switch self {
            case .required: .required(id)
            case .preferred: .preferred(id)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlayLayout: Equatable, Hashable, Sendable {
    public var band: OverlayBand?
    public var placement: OverlayPlacement
    public var maxWidth: CGFloat?
    public var maxHeight: CGFloat?
    public var panelSize: CGSize?

    public init(
        band: OverlayBand? = nil,
        placement: OverlayPlacement = .center,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        panelSize: CGSize? = nil,
    ) {
        self.band = band
        self.placement = placement
        self.maxWidth = maxWidth.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.maxHeight = maxHeight.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.panelSize = panelSize
    }
}

public struct OverlayBackdrop: Equatable, Sendable {
    public static let standard = Self()

    public let elevation: Elevation.Level
    public let role: Palette.Role
    public let material: OverlayMaterialPreset?
    public let animation: Animation?
    public let motionFallback: MotionFallback

    public init(
        elevation: Elevation.Level = .modal,
        role: Palette.Role = .scrim,
        material: OverlayMaterialPreset? = nil,
        animation: Animation? = MotionScale.standard.animation(for: .snappy),
        motionFallback: MotionFallback = .fade,
    ) {
        self.elevation = elevation
        self.role = role
        self.material = material
        self.animation = animation
        self.motionFallback = motionFallback
    }
}

public enum OverlayInteraction: Equatable, Sendable {
    case nonmodal
    case passive
    case modal(backdrop: OverlayBackdrop = .standard, dismissOnBackdrop: Bool = true)

    public var isModal: Bool {
        if case .modal = self { return true }
        return false
    }

    public var acceptsInput: Bool {
        if case .passive = self { return false }
        return true
    }
}

public struct OverlayGesture: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case dragDismiss(edge: Edge, threshold: CGFloat, configuration: Drag.Configuration)
        case wheelDismiss(axis: Axis, threshold: CGFloat)
    }

    public let kind: Kind

    public init(_ kind: Kind) {
        self.kind = kind
    }

    public static func dragDismiss(
        edge: Edge,
        threshold: CGFloat = 44,
        minimumDistance: CGFloat = 4,
    ) -> Self {
        let axisLock: Drag.AxisLock =
            switch edge {
                case .top, .bottom: .vertical
                case .leading, .trailing: .horizontal
            }
        return Self(
            .dragDismiss(
                edge: edge,
                threshold: threshold.isFinite && threshold > 0 ? threshold : 44,
                configuration: Drag.Configuration(minimumDistance: minimumDistance, axisLock: axisLock, isCancellableByScrollGesture: true, cancelsOnEscape: true),
            )
        )
    }

    public static func wheelDismiss(axis: Axis = .vertical, threshold: CGFloat = 44) -> Self {
        Self(.wheelDismiss(axis: axis, threshold: threshold.isFinite && threshold > 0 ? threshold : 44))
    }
}

public struct OverlayDescriptor<Output: Sendable>: Sendable {
    public var lane: OverlayLane
    public var band: OverlayBand
    public var backend: OverlayBackend
    public var layout: OverlayLayout
    public var priority: Int
    public var delay: Duration
    public var debounce: Duration
    public var debounceKey: String?
    public var refillDelay: Duration
    public var queue: OverlayQueue
    public var timeout: Duration?
    public var interaction: OverlayInteraction
    public var allowsInteractiveDismissal: Bool
    public var requiresTwoStageEscape: Bool
    public var transition: OverlayReplacementTransition
    public var gesture: OverlayGesture?
    public var announcement: AttributedString?
    public var closeVeto: OverlayCloseVeto?
    public var panelProfileOverride: PanelProfile?

    public init(
        lane: OverlayLane = .toast,
        band: OverlayBand? = nil,
        backend: OverlayBackend? = nil,
        layout: OverlayLayout? = nil,
        placement: OverlayPlacement? = nil,
        priority: Int = 0,
        delay: Duration = .zero,
        debounce: Duration = .zero,
        debounceKey: String? = nil,
        refillDelay: Duration = .zero,
        queue: OverlayQueue? = nil,
        timeout: Duration? = nil,
        interaction: OverlayInteraction? = nil,
        allowsInteractiveDismissal: Bool = true,
        requiresTwoStageEscape: Bool = false,
        transition: OverlayReplacementTransition = .crossfade,
        gesture: OverlayGesture? = nil,
        announcement: AttributedString? = nil,
        closeVeto: OverlayCloseVeto? = nil,
        panelProfileOverride: PanelProfile? = nil,
    ) {
        let defaults = lane.defaults
        let resolvedBand = band ?? layout?.band ?? defaults.band
        let resolvedPlacement = placement ?? layout?.placement ?? defaults.placement
        let resolvedInteraction =
            interaction
            ?? switch lane {
                case .drawer, .sheet, .dialog, .commandPalette: .modal()
                case .tooltip: .passive
                case .popover, .toast, .banner, .hud, .floatingPanel, .notch: .nonmodal
            }
        self.lane = lane
        self.band = resolvedBand
        self.backend = backend ?? defaults.backend
        self.layout = OverlayLayout(
            band: resolvedBand,
            placement: resolvedPlacement,
            maxWidth: layout?.maxWidth,
            maxHeight: layout?.maxHeight,
            panelSize: layout?.panelSize,
        )
        self.priority = priority
        self.delay = max(.zero, delay)
        self.debounce = max(.zero, debounce)
        self.debounceKey = debounceKey
        self.refillDelay = max(.zero, refillDelay)
        self.queue = queue ?? defaults.queue
        self.timeout = timeout.map { duration in max(.zero, duration) }
        self.interaction = resolvedInteraction
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.transition = transition
        self.gesture = gesture
        self.announcement = announcement
        self.closeVeto = closeVeto
        self.panelProfileOverride = panelProfileOverride
    }
}

public struct OverlayInstant: Comparable, Hashable, Sendable {
    public let offset: Duration

    public init(offset: Duration = .zero) {
        self.offset = offset
    }

    public func advanced(by duration: Duration) -> Self {
        Self(offset: offset + duration)
    }

    public func duration(to other: Self) -> Duration {
        other.offset - offset
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.offset < rhs.offset
    }
}

public struct OverlayClock: Sendable {
    public static let continuous = Self(ContinuousClock.continuous)

    private let readElapsed: @Sendable () -> Duration
    private let suspendUntilElapsed: @Sendable (Duration) async throws -> Void

    public init<C: Clock<Duration>>(_ clock: C) {
        let epoch = clock.now
        self.readElapsed = { epoch.duration(to: clock.now) }
        self.suspendUntilElapsed = { target in
            try await clock.sleep(until: epoch.advanced(by: target), tolerance: nil)
        }
    }

    public var now: OverlayInstant {
        OverlayInstant(offset: readElapsed())
    }

    public func sleep(for duration: Duration) async throws {
        try await sleep(until: now.advanced(by: max(.zero, duration)))
    }

    public func sleep(until deadline: OverlayInstant) async throws {
        try await suspendUntilElapsed(deadline.offset)
    }
}

public struct OverlayConfirmConfiguration: Sendable {
    public let title: LocalizedStringResource
    public let message: LocalizedStringResource?
    public let confirmLabel: LocalizedStringResource
    public let cancelLabel: LocalizedStringResource
    public let isDestructive: Bool
    public let lane: OverlayLane
    public let requiresTwoStageEscape: Bool

    public init(
        _ title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        confirmLabel: LocalizedStringResource = LocalizedStringResource("Confirm", bundle: .module),
        cancelLabel: LocalizedStringResource = LocalizedStringResource("Cancel", bundle: .module),
        isDestructive: Bool = false,
        lane: OverlayLane = .dialog,
        requiresTwoStageEscape: Bool = false,
    ) {
        self.title = title
        self.message = message
        self.confirmLabel = confirmLabel
        self.cancelLabel = cancelLabel
        self.isDestructive = isDestructive
        self.lane = lane
        self.requiresTwoStageEscape = requiresTwoStageEscape
    }
}

public struct OverlayPromptConfiguration: Sendable {
    public let title: LocalizedStringResource
    public let message: LocalizedStringResource?
    public let placeholder: LocalizedStringResource?
    public let initialText: String
    public let submitLabel: LocalizedStringResource
    public let cancelLabel: LocalizedStringResource
    public let lane: OverlayLane

    public init(
        _ title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        placeholder: LocalizedStringResource? = nil,
        initialText: String = "",
        submitLabel: LocalizedStringResource = LocalizedStringResource("OK", bundle: .module),
        cancelLabel: LocalizedStringResource = LocalizedStringResource("Cancel", bundle: .module),
        lane: OverlayLane = .dialog,
    ) {
        self.title = title
        self.message = message
        self.placeholder = placeholder
        self.initialText = initialText
        self.submitLabel = submitLabel
        self.cancelLabel = cancelLabel
        self.lane = lane
    }
}

public struct OverlayChoiceConfiguration<Item: Identifiable & Sendable>: Sendable {
    public let title: LocalizedStringResource
    public let items: [Item]
    public let lane: OverlayLane

    public init(
        _ title: LocalizedStringResource,
        items: [Item],
        lane: OverlayLane = .commandPalette,
    ) {
        self.title = title
        self.items = items
        self.lane = lane
    }
}

public struct OverlayHUDConfiguration: Sendable {
    public let title: LocalizedStringResource
    public let subtitle: LocalizedStringResource?
    public let systemImage: String?
    public let duration: Duration
    public let priority: Int
    public let lane: OverlayLane

    public init(
        _ title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil,
        systemImage: String? = nil,
        duration: Duration = .seconds(1.5),
        priority: Int = 0,
        lane: OverlayLane = .hud,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.duration = max(.zero, duration)
        self.priority = priority
        self.lane = lane
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class OverlayFrameClock {
    public typealias FrameHandler = @MainActor (_ frameDuration: TimeInterval) -> Void

    private var displayLink: CADisplayLink?
    private var proxy: DisplayLinkProxy?
    private let onFrame: FrameHandler
    public private(set) var lastFrameDuration: TimeInterval = 0
    public private(set) var activity: RenderActivity = .active

    public init(onFrame: @escaping FrameHandler) {
        self.onFrame = onFrame
    }

    isolated deinit {
        stop()
    }

    public func attach(to view: NSView) {
        install { target, selector in
            view.displayLink(target: target, selector: selector)
        }
    }

    public func attach(to screen: NSScreen) {
        install { target, selector in
            screen.displayLink(target: target, selector: selector)
        }
    }

    public func updateActivity(_ activity: RenderActivity) {
        guard self.activity != activity else { return }
        self.activity = activity
        applyActivity()
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        proxy = nil
    }

    private func install(_ makeLink: (DisplayLinkProxy, Selector) -> CADisplayLink) {
        stop()
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.step(link)
        }
        let link = makeLink(proxy, #selector(DisplayLinkProxy.tick(_:)))
        self.proxy = proxy
        self.displayLink = link
        applyActivity()
        link.add(to: .main, forMode: .common)
    }

    private func step(_ link: CADisplayLink) {
        guard !activity.isPaused else { return }
        let duration = max(0, link.targetTimestamp - link.timestamp)
        lastFrameDuration = duration
        onFrame(duration)
    }

    private func applyActivity() {
        guard let displayLink else { return }
        displayLink.isPaused = activity.isPaused
        guard let hz = activity.effectiveHz else {
            displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            return
        }
        guard hz > 0 else { return }
        let clamped = Float(hz)
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: min(clamped, 80), maximum: clamped, preferred: clamped)
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    private let onTick: @MainActor (CADisplayLink) -> Void

    init(onTick: @escaping @MainActor (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct OverlayTransitionBody: Transition, Sendable {
    let kind: OverlayReplacementTransition
    let policy: MotionPolicy
    let fallback: MotionFallback

    func body(content: Content, phase: TransitionPhase) -> some View {
        switch kind {
            case .crossfade:
                OpacityTransition()
                    .respectingPolicy(policy, fallback: fallback)
                    .apply(content: content, phase: phase)
            case .slide(let edge, let offset):
                SlideFadeTransition(edge: edge, offset: offset)
                    .respectingPolicy(policy, fallback: fallback)
                    .apply(content: content, phase: phase)
            case .scaleFade(let scale, let anchor, let blur):
                ScaleFadeTransition(scale: scale, anchor: anchor, blur: blur)
                    .respectingPolicy(policy, fallback: fallback)
                    .apply(content: content, phase: phase)
            case .materialize:
                GlassMaterializeTransition()
                    .respectingPolicy(policy, fallback: fallback)
                    .apply(content: content, phase: phase)
            case .instant:
                content
        }
    }
}
