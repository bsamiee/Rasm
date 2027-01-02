public import CasePaths
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum DismissReason: Hashable, Sendable {
    case programmatic
    case escape
    case backdrop
    case gesture
    case outsideClick
    case resignedKey
    case closed

    var isInteractive: Bool {
        switch self {
        case .escape, .backdrop, .gesture, .outsideClick: true
        case .programmatic, .resignedKey, .closed: false
        }
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct Overlay: Sendable {
    public var queue: Queue
    public var placement: Placement = .window(.center)
    public var maxWidth: Extent?
    public var maxHeight: Extent?

    public var priority: Int = 0
    public var delay: Duration = .zero
    public var debounce: Debounce?
    public var timeout: Duration?
    public var pausesTimeoutFor: AccessibilityTechnologies?
    public var requiresReplaced: Bool = true
    public var replacementTransition: ReplacementTransition = .ownTransitions

    public var interaction: Interaction = .nonmodal()
    public var allowsInteractiveDismissal: Bool = true
    public var escapeHint: EscapeHint?
    public var swipe: Swipe?
    public var dismissingTaps: Int?
    public var shouldClose: (@MainActor @Sendable (DismissReason) async -> Bool)?

    public var transition: (@MainActor @Sendable () -> any Transition)? = { OpacityTransition() }
    public var animation: Animation?
    public var announcement: AttributedString?

    var observesTimeout: Bool { timeout != nil && pausesTimeoutFor?.isEmpty == false }

    public init(_ base: Self, _ change: (inout Self) -> Void) {
        self = base
        change(&self)
    }

    public static let dialog = Self(queue: .dialog, interaction: .modal(Backdrop(dismissesOnTap: false)), transition: { GrowTransition.growing() })
    public static let palette = Self(queue: .palette, placement: .window(.top), interaction: .modal())
    public static let drawer = Self(queue: .drawer, placement: .window(.bottom), interaction: .modal())
    public static let toast = Self(queue: .toast, placement: .window(.bottomTrailing))
    public static let banner = Self(queue: .banner, placement: .window(.top))
    public static let hud = Self(queue: .hud, placement: .panel(.hud, at: .screen(.top, inset: CGSize(width: 0, height: 12))), interaction: .passive)
    public static let floating = Self(queue: .floating, placement: .panel(.launcher, at: .screen()))
    public static let notch = Self(queue: .notch, placement: .panel(.notch, at: .notch()))
    public static let peek = Self(queue: .notch, placement: .inline, timeout: .seconds(3))
    public static let tooltip = Self(queue: .tooltip, placement: .panel(.tooltip, at: .cursor()), interaction: .passive)
}

// --- [PLACEMENT]

extension Overlay {
    @CasePathable @dynamicMemberLookup public enum Placement: Equatable, Sendable {
        case window(UnitPoint)
        case panel(PanelProfile, at: PanelPlacement, size: CGSize? = nil)
        case inline

        var isInWindow: Bool { !self.is(\.panel) }
    }

    public enum Level: Int, CaseIterable, Comparable, Sendable {
        case background
        case floating
        case backdrop
        case modal
        case popover
        case toast
        case hud
        case tooltip
        case notch

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }
}

// --- [LANES]

extension Overlay {
    @MemberwiseInit(.public) public struct Queue: Identifiable, Hashable, Sendable {
        public enum Order: Hashable, Sendable {
            case fifo
            case lifo
            case priority
        }

        public enum Arrival: Hashable, Sendable {
            case waits
            case replacesWeaker
            case postponesWeaker
            case replacesOldest
        }

        public enum Panels: Hashable, Sendable {
            case separate(cascade: CGFloat = 24)
            case shared
        }

        public static let dialog = Self(id: "dialog", waitsForDeparture: true)
        public static let palette = Self(id: "palette", waitsForDeparture: true)
        public static let drawer = Self(id: "drawer", waitsForDeparture: true)
        public static let toast = Self(id: "toast", level: .toast, capacity: 3, arrival: .postponesWeaker, arrangement: .column(collapsedStack: CollapsedStack()), expandedCapacity: 8)
        public static let banner = Self(id: "banner", level: .toast, capacity: 3, arrival: .postponesWeaker, expandedCapacity: 8)
        public static let hud = Self(id: "hud", level: .hud, arrival: .replacesOldest)
        public static let floating = Self(id: "floating", level: .floating, capacity: 2, order: .lifo)
        public static let notch = Self(id: "notch", level: .notch, arrival: .replacesWeaker)
        public static let tooltip = Self(id: "tooltip", level: .tooltip, arrival: .replacesOldest)

        public let id: Tagged<Queue, String>
        public var level: Level = .modal
        public var capacity: Int = 1
        public var order: Order = .priority
        public var arrival: Arrival = .waits
        public var waitsForDeparture: Bool = false
        public var refillDelay: Duration = .zero
        public var waitingLimit: Int = 32
        public var arrangement: Arrangement = .column()
        public var expandedCapacity: Int? = nil
        public var panels: Panels = .separate()
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Debounce: Hashable, Sendable {
        @Init(label: "for") public var interval: Duration
        public var key: String?
    }

    @MemberwiseInit(.public) public struct Reservation: Identifiable, Hashable, Sendable {
        @Init(default: Tagged<Reservation, UUID>()) public let id: Tagged<Reservation, UUID>
        public let queue: Queue
        public let priority: Int
    }
}

// --- [INTERACTION]

extension Overlay {
    @CasePathable @dynamicMemberLookup public enum Interaction: Equatable, Sendable {
        case nonmodal(Backdrop? = nil)
        case passive
        case modal(Backdrop = Backdrop())

        public var acceptsInput: Bool { self != .passive }

        public var backdrop: Backdrop? { self[case: \.modal] ?? self[case: \.nonmodal] ?? nil }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Backdrop: Hashable, Sendable {
        public var role: SolvedColorScheme.Role = .scrim
        public var opacity: Double = 1
        public var elevation: Elevation.Level = .modal
        public var surface: SurfaceStyle.Tier?
        public var animation: Animation?
        public var dismissesOnTap: Bool = true
        public var allowsWindowDrag: Bool = true
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct EscapeHint: Sendable {
        @Init(label: "_") public var title: LocalizedStringResource?
        public var alignment: Alignment = .bottom
        public var role: Typography.Role = .caption
        public var surface: SurfaceStyle.Tier? = .panel
        public var corners: CornerRadii.Tier = .capsule
        public var padding: EdgeInsets?
        public var inset: CGFloat?

        var message: LocalizedStringResource { title ?? .pressEscapeAgainToDismiss }
    }

    @MemberwiseInit(.public) public struct Swipe: Equatable, Sendable {
        @Init(label: "toward") public var edges: Edge.Set
        public var distance: CGFloat = 44
        public var minimumDistance: CGFloat = 4
        public var dominance: CGFloat = 1.15
        public var rubberBand: RubberBand = .standard
        public var rebound: Motion.Timing = .snappy

        public func dismisses(at translation: CGSize, layoutDirection: LayoutDirection = .leftToRight) -> Bool {
            let vector = CGVector(dx: translation.width, dy: translation.height)
            let travel = Edge.allCases.reduce((along: -CGFloat.infinity, across: CGFloat.zero)) { travel, edge in
                let projection = edge.physical(in: layoutDirection).outward(vector)
                return edges.contains(Edge.Set(edge)) ? (max(travel.along, projection), travel.across) : (travel.along, max(travel.across, projection))
            }
            return travel.along >= max(distance, travel.across * dominance)
        }
    }
}

// --- [PHASES]

extension Overlay {
    public enum Reach: Hashable, Sendable {
        case frontmost
        case presented
        case everything
    }

    @CasePathable @dynamicMemberLookup public enum EndReason: Hashable, Sendable {
        case dismissed(DismissReason)
        case replaced
        case replacementUnavailable
        case placementUnavailable
        case timedOut
        case overflowed
        case ownerReleased
        case invalidated
    }

    @CasePathable @dynamicMemberLookup public enum Phase: Hashable, Sendable {
        case queued
        case presenting
        case presented
        case confirmingClose(DismissReason)
        case dismissing(EndReason)
        case finished(EndReason)

        public var isLive: Bool {
            switch self {
            case .presenting, .presented, .confirmingClose: true
            case .queued, .dismissing, .finished: false
            }
        }

        public var endReason: EndReason? { self[case: \.dismissing] ?? self[case: \.finished] }
    }
}

// --- [EVENTS]

extension Overlay {
    public enum Event: Hashable, Sendable {
        case attached
        case detached
        case presented(Presentation.ID, in: Queue)
        case finished(Presentation.ID, in: Queue, EndReason)
        case answered(Presentation.ID, DismissReason, closes: Bool)
        case reserved(Reservation)
        case released(Reservation)
        case invalidated
    }
}
