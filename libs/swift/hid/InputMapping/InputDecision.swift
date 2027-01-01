public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputRouteDecision: String, CaseIterable, Codable, Sendable {
    case pass
    case consume
    case deferInput
    case replay
}

@MemberwiseInit(.public) public struct InputEmission<Action: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let output: InputOutput<Action>
    public let edge: InputEdge
    @Init(default: UUID()) public let press: UUID
}

public struct InputDecision<Action: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let row: UUID?
    public let event: NormalizedInput
    public let target: InputTarget
    public let route: InputRouteDecision
    public let emissions: [InputEmission<Action>]
    public let isVirtual: Bool
    public let refusal: String?
    public let opening: NormalizedInput
    public let isTerminal: Bool
    public let interruptsPress: Bool

    public init(
        row: UUID? = nil, event: NormalizedInput, target: InputTarget, route: InputRouteDecision, emissions: [InputEmission<Action>], isVirtual: Bool = false, refusal: String? = nil,
        opening: NormalizedInput? = nil, isTerminal: Bool? = nil, interruptsPress: Bool? = nil
    ) {
        (self.row, self.event, self.target, self.route, self.emissions) = (row, event, target, route, emissions)
        (self.isVirtual, self.refusal, self.opening) = (isVirtual, refusal, opening ?? event)
        let endsInteraction =
            switch event.edge {
            case .down: false
            case .change: self.opening.edge != .down
            case .pulse, .up, .cancel: true
            }
        self.isTerminal = isTerminal ?? (route != .deferInput && endsInteraction)
        self.interruptsPress = !isVirtual && (interruptsPress ?? (event.interruptsPress && (route != .consume || !emissions.isEmpty)))
    }

    public func compactMap<Other>(_ transform: (InputEmission<Action>) -> Other?) -> InputDecision<Other> {
        let projected = emissions.compactMap { emission in
            transform(emission).map { action in InputEmission<Other>(output: emission.output.replacingAction(with: action), edge: emission.edge, press: emission.press) }
        }
        return InputDecision<Other>(
            row: row, event: event, target: target, route: route, emissions: projected, isVirtual: isVirtual, refusal: refusal, opening: opening, isTerminal: isTerminal,
            interruptsPress: interruptsPress)
    }
}
