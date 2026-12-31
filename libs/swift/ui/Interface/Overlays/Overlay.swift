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

public struct Overlay: Sendable {
    public var lane: Lane
    public var placement: Placement = .window(.center)
    public var maxWidth: Extent?
    public var maxHeight: Extent?

    public var priority: Int = 0
    public var delay: Duration = .zero
    public var debounce: Debounce?
    public var timeout: Duration?
    public var requiresReplaced: Bool = true
    public var handoff: Handoff = .ownTransitions

    public var interaction: Interaction = .nonmodal()
    public var allowsInteractiveDismissal: Bool = true
    public var requiresTwoStageEscape: Bool = false
    public var escapeHint: LocalizedStringResource = .pressEscapeAgainToDismiss
    public var escapeHintAlignment: Alignment = .bottom
    public var escapeHintSurface: SurfaceStyle.Tier? = .panel
    public var swipe: Swipe?
    public var dismissingTaps: Int?
    public var shouldClose: (@MainActor @Sendable (DismissReason) async -> Bool)?

    public var transition: (@MainActor @Sendable () -> AnyTransition)? = { AnyTransition(OpacityTransition()) }
    public var animation: Animation?
    public var announcement: AttributedString?

    public init(lane: Lane) { self.lane = lane }

    public init(_ base: Self, _ change: (inout Self) -> Void) {
        self = base
        change(&self)
    }

    public static let dialog = Self(Self(lane: .dialog)) { ($0.interaction, $0.transition) = (.modal(Backdrop(dismissesOnTap: false)), { AnyTransition(GrowTransition.growing()) }) }
    public static let palette = Self(Self(lane: .palette)) { ($0.placement, $0.interaction) = (.window(.top), .modal()) }
    public static let drawer = Self(Self(lane: .drawer)) { ($0.placement, $0.interaction) = (.window(.bottom), .modal()) }
    public static let toast = Self(Self(lane: .toast)) { $0.placement = .window(.bottomTrailing) }
    public static let banner = Self(Self(lane: .banner)) { $0.placement = .window(.top) }
    public static let hud = Self(Self(lane: .hud)) { ($0.placement, $0.interaction) = (.panel(.hud, at: .screen(.top, inset: CGSize(width: 0, height: 12))), .passive) }
    public static let floating = Self(Self(lane: .floating)) { $0.placement = .panel(.launcher, at: .screen()) }
    public static let notch = Self(Self(lane: .notch)) { $0.placement = .panel(.notch, at: .notch()) }
    public static let peek = Self(Self(lane: .notch)) { ($0.placement, $0.timeout) = (.inline, .seconds(3)) }
    public static let tooltip = Self(Self(lane: .tooltip)) { ($0.placement, $0.interaction) = (.panel(.tooltip, at: .cursor()), .passive) }
}

// --- [PLACEMENT]

extension Overlay {
    public enum Placement: Equatable, Sendable {
        case window(UnitPoint)
        case panel(PanelProfile, at: PanelPlacement, size: CGSize? = nil)
        case inline

        var isInWindow: Bool {
            switch self {
            case .window, .inline: true
            case .panel: false
            }
        }

        var point: UnitPoint? {
            switch self {
            case .window(let point): point
            case .panel, .inline: nil
            }
        }
    }

    public enum Band: Int, CaseIterable, Comparable, Sendable {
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
    @MemberwiseInit(.public) public struct Lane: Identifiable, Hashable, Sendable {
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
        public static let toast = Self(id: "toast", band: .toast, capacity: 3, arrival: .postponesWeaker, arrangement: .column(deck: Deck()), expandedCapacity: 8)
        public static let banner = Self(id: "banner", band: .toast, capacity: 3, arrival: .postponesWeaker, expandedCapacity: 8)
        public static let hud = Self(id: "hud", band: .hud, arrival: .replacesOldest)
        public static let floating = Self(id: "floating", band: .floating, capacity: 2, order: .lifo)
        public static let notch = Self(id: "notch", band: .notch, arrival: .replacesWeaker)
        public static let tooltip = Self(id: "tooltip", band: .tooltip, arrival: .replacesOldest)

        public let id: String
        public var band: Band = .modal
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
        public let lane: Lane
        public let priority: Int
    }
}

// --- [INTERACTION]

extension Overlay {
    public enum Interaction: Equatable, Sendable {
        case nonmodal(Backdrop? = nil)
        case passive
        case modal(Backdrop = Backdrop())

        public var isModal: Bool {
            switch self {
            case .modal: true
            case .nonmodal, .passive: false
            }
        }

        public var acceptsInput: Bool { self != .passive }

        public var backdrop: Backdrop? {
            switch self {
            case .modal(let backdrop): backdrop
            case .nonmodal(let backdrop): backdrop
            case .passive: nil
            }
        }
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

    @MemberwiseInit(.public) public struct Swipe: Equatable, Sendable {
        @Init(label: "toward") public var edges: Edge.Set
        public var distance: CGFloat = 44
        public var minimumDistance: CGFloat = 4
        public var dominance: CGFloat = 1.15
        public var rebound: Motion.Timing = .snappy

        public func dismisses(at translation: CGSize, layoutDirection: LayoutDirection = .leftToRight) -> Bool {
            let travel: [(Edge.Set, CGFloat)] = Edge.allCases.map { edge in
                let normal = edge.physical(in: layoutDirection).outwardNormal
                return (Edge.Set(edge), translation.width * normal.dx + translation.height * normal.dy)
            }
            let astray = travel.map { edge, length in edges.contains(edge) ? 0 : length }.max() ?? 0
            return travel.contains { edge, length in edges.contains(edge) && length >= max(distance, astray * dominance) }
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

    public enum EndReason: Hashable, Sendable {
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
        case presented(Presentation.ID, in: Lane)
        case finished(Presentation.ID, in: Lane, EndReason)
        case answered(Presentation.ID, DismissReason, closes: Bool)
        case reserved(Reservation)
        case released(Reservation)
        case invalidated
    }
}
