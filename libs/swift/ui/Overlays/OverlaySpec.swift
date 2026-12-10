public import AppKit
public import Appearance
public import CasePaths
public import Foundation
public import Interaction
public import Motion
public import Pointer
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

    public var defaults:
        (
            band: OverlayBand,
            backend: OverlayBackend,
            queue: OverlayQueue,
            placement: OverlayPlacement,
            interaction: OverlayInteraction,
        )
    {
        switch self {
            case .drawer:
                (.modal, .inWindow, .oneByOneWaitFinish, .bottom, .modal())
            case .sheet:
                (.modal, .inWindow, .oneByOneWaitFinish, .center, .modal())
            case .dialog:
                (.modal, .inWindow, .oneByOneWaitFinish, .center, .modal())
            case .popover:
                (.popover, .inWindow, .oneByOne, .top, .nonmodal)
            case .tooltip:
                (.tooltip, .panel(.tooltip), .oneByOne, .top, .passive)
            case .toast:
                (.toast, .inWindow, .multiple(capacity: 3, order: .fifo), .bottomTrailing, .nonmodal)
            case .banner:
                (.toast, .inWindow, .multiple(capacity: 3, order: .fifo), .top, .nonmodal)
            case .commandPalette:
                (.modal, .inWindow, .oneByOneWaitFinish, .center, .modal())
            case .hud:
                (.hud, .panel(.hud), .priorityClaims(capacity: 1), .top, .nonmodal)
            case .floatingPanel:
                (.floating, .panel(.launcher), .multiple(capacity: 2, order: .lifo), .center, .nonmodal)
            case .notch:
                (.notch, .notch(NotchGeometry()), .priorityClaims(capacity: 1), .top, .nonmodal)
        }
    }

    public var defaultBand: OverlayBand { defaults.band }
    public var defaultBackend: OverlayBackend { defaults.backend }
    public var defaultQueue: OverlayQueue { defaults.queue }
    public var defaultPlacement: OverlayPlacement { defaults.placement }
    public var defaultInteraction: OverlayInteraction { defaults.interaction }
}

public enum OverlayBackend: Equatable, Sendable {
    case inWindow
    case panel(PanelArchetype, placement: PanelPlacement? = nil)
    case notch(NotchGeometry, bleed: CGFloat = 0)
}

public enum OverlayPanelHost: Sendable {
    case live
    case headless(
        onPresent: (@MainActor @Sendable (UUID, PanelArchetype, PanelPlacement) -> Void)? = nil,
        onDismiss: (@MainActor @Sendable (UUID, Bool) -> Void)? = nil,
    )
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

    public var defaultPanelPlacement: PanelPlacement {
        switch self {
            case .center: .center()
            case .top: .screenEdge(edge: .top)
            case .bottom: .screenEdge(edge: .bottom)
            case .leading: .screenEdge(edge: .leading)
            case .trailing: .screenEdge(edge: .trailing)
            case .topLeading: .corner(horizontal: .leading, vertical: .top)
            case .topTrailing: .corner(horizontal: .trailing, vertical: .top)
            case .bottomLeading: .corner(horizontal: .leading, vertical: .bottom)
            case .bottomTrailing: .corner(horizontal: .trailing, vertical: .bottom)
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

    private var traits:
        (
            capacity: Int,
            waitsForDepartureFinish: Bool,
            preemptsLowerPriority: Bool,
            displayOrder: OverlayDisplayOrder,
        )
    {
        switch self {
            case .oneByOne:
                (1, false, false, .priority)
            case .oneByOneWaitFinish:
                (1, true, false, .priority)
            case .multiple(let capacity, let order):
                (max(1, capacity), false, false, order)
            case .priorityClaims(let capacity):
                (max(1, capacity), false, true, .priority)
        }
    }

    public var capacity: Int { traits.capacity }
    public var waitsForDepartureFinish: Bool { traits.waitsForDepartureFinish }
    public var preemptsLowerPriority: Bool { traits.preemptsLowerPriority }
    public var displayOrder: OverlayDisplayOrder { traits.displayOrder }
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

    private var traits: (endReason: OverlayEndReason, allowsVeto: Bool, isInteractive: Bool) {
        switch self {
            case .programmatic, .resignedKey:
                (.dismissed, true, false)
            case .escape, .backdropTap, .gesture, .outsideClick:
                (.dismissed, true, true)
            case .timeout:
                (.timedOut, false, false)
            case .replaced:
                (.replaced, false, false)
            case .invalidated:
                (.invalidated, false, false)
            case .ownerReleased:
                (.ownerReleased, false, false)
            case .withdrawn:
                (.withdrawn, false, false)
        }
    }

    public var endReason: OverlayEndReason { traits.endReason }
    public var allowsVeto: Bool { traits.allowsVeto }
    public var isInteractive: Bool { traits.isInteractive }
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

    public var value: Output? { self[case: \.completed] }
    public var endReason: OverlayEndReason? { self[case: \.ended] }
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

public enum OverlayInteraction: Equatable, Sendable {
    case nonmodal
    case passive
    case modal(backdrop: OverlayBackdrop = .standard, dismissOnBackdrop: Bool = true)

    public var isModal: Bool {
        switch self {
            case .modal: true
            case .nonmodal, .passive: false
        }
    }

    public var acceptsInput: Bool {
        switch self {
            case .passive: false
            case .nonmodal, .modal: true
        }
    }
}

public enum OverlayGesture: Equatable, Sendable {
    public static let defaultDismissThreshold: CGFloat = 44
    public static let defaultMinimumDistance: CGFloat = 4

    public struct DragDismiss: Equatable, Sendable {
        public let edge: Edge
        public let threshold: CGFloat
        public let configuration: Drag.Configuration

        public func shouldDismiss(for translation: CGSize) -> Bool {
            let distance: CGFloat =
                switch edge {
                    case .bottom: translation.height
                    case .top: -translation.height
                    case .trailing: translation.width
                    case .leading: -translation.width
                }
            return distance.isFinite && distance >= threshold
        }
    }

    public struct WheelDismiss: Equatable, Sendable {
        public let axis: Axis
        public let threshold: CGFloat

        public func evaluating(
            sample: WheelSample,
            sequence: WheelSequence<CGFloat>,
            accumulated: CGFloat,
        ) -> (sequence: WheelSequence<CGFloat>, accumulated: CGFloat, consumed: Bool, shouldDismiss: Bool)? {
            guard
                let step = sequence.receiving(
                    sample,
                    position: accumulated,
                    advance: { current in (sample.startsSequence ? 0 : current) + sample.delta },
                    settle: { _ in 0 },
                )
            else { return nil }
            if abs(step.position) >= threshold {
                return (.idle, 0, true, true)
            }
            return (step.sequence, step.position, step.consumed, false)
        }
    }

    case dragDismiss(DragDismiss)
    case wheelDismiss(WheelDismiss)

    public static func dragDismiss(
        edge: Edge,
        threshold: CGFloat = Self.defaultDismissThreshold,
        minimumDistance: CGFloat = Self.defaultMinimumDistance,
    ) -> Self {
        let axisLock: Drag.AxisLock =
            switch edge {
                case .top, .bottom: .vertical
                case .leading, .trailing: .horizontal
            }
        return .dragDismiss(
            DragDismiss(
                edge: edge,
                threshold: threshold.isFinite && threshold > 0 ? threshold : Self.defaultDismissThreshold,
                configuration: Drag.Configuration(minimumDistance: minimumDistance, axisLock: axisLock),
            )
        )
    }

    public static func wheelDismiss(
        axis: Axis = .vertical,
        threshold: CGFloat = Self.defaultDismissThreshold,
    ) -> Self {
        .wheelDismiss(
            WheelDismiss(
                axis: axis,
                threshold: threshold.isFinite && threshold > 0 ? threshold : Self.defaultDismissThreshold,
            )
        )
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlayLayout: Equatable, Hashable, Sendable {
    public var placement: OverlayPlacement
    public var maxWidth: CGFloat?
    public var maxHeight: CGFloat?
    public var panelSize: CGSize?

    public init(
        placement: OverlayPlacement = .center,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        panelSize: CGSize? = nil,
    ) {
        self.placement = placement
        self.maxWidth = maxWidth.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.maxHeight = maxHeight.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.panelSize = panelSize.flatMap { size in
            size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 ? size : nil
        }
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
        self.lane = lane
        self.band = band ?? defaults.band
        self.backend = backend ?? defaults.backend
        self.layout = OverlayLayout(
            placement: placement ?? layout?.placement ?? defaults.placement,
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
        self.interaction = interaction ?? defaults.interaction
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
    private let suspendUntilElapsed: @Sendable (Duration) async throws(CancellationError) -> Void

    public init<C: Clock<Duration>>(_ clock: C) {
        let epoch = clock.now
        self.readElapsed = { epoch.duration(to: clock.now) }
        self.suspendUntilElapsed = { target async throws(CancellationError) in
            do {
                try await clock.sleep(until: epoch.advanced(by: target), tolerance: nil)
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                throw CancellationError()
            }
        }
    }

    public var now: OverlayInstant {
        OverlayInstant(offset: readElapsed())
    }

    public func sleep(for duration: Duration) async throws(CancellationError) {
        try await sleep(until: now.advanced(by: max(.zero, duration)))
    }

    public func sleep(until deadline: OverlayInstant) async throws(CancellationError) {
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
        confirmLabel: LocalizedStringResource? = nil,
        cancelLabel: LocalizedStringResource? = nil,
        isDestructive: Bool = false,
        lane: OverlayLane = .dialog,
        requiresTwoStageEscape: Bool = false,
    ) {
        self.title = title
        self.message = message
        self.confirmLabel = confirmLabel ?? LocalizedStringResource("Confirm", bundle: .module)
        self.cancelLabel = cancelLabel ?? LocalizedStringResource("Cancel", bundle: .module)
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
        submitLabel: LocalizedStringResource? = nil,
        cancelLabel: LocalizedStringResource? = nil,
        lane: OverlayLane = .dialog,
    ) {
        self.title = title
        self.message = message
        self.placeholder = placeholder
        self.initialText = initialText
        self.submitLabel = submitLabel ?? LocalizedStringResource("OK", bundle: .module)
        self.cancelLabel = cancelLabel ?? LocalizedStringResource("Cancel", bundle: .module)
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

    private var pacer: FramePacer?
    public private(set) var lastFrameDuration: TimeInterval = 0
    public var activity: RenderActivity { pacer?.activity ?? .active }

    public init(onFrame: @escaping FrameHandler) {
        self.pacer = FramePacer { [weak self] duration, _ in
            self?.lastFrameDuration = duration
            onFrame(duration)
        }
    }

    isolated deinit {
        stop()
    }

    public func attach(to view: NSView) {
        pacer?.attach(to: view)
    }

    public func attach(to screen: NSScreen) {
        pacer?.attach(to: screen)
    }

    public func updateActivity(_ activity: RenderActivity) {
        pacer?.updateActivity(activity)
    }

    public func stop() {
        pacer?.stop()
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
