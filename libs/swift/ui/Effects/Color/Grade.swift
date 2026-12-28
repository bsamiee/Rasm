internal import ConcurrencyExtras
internal import EffectsLayout
internal import Encoding
public import Imaging
internal import ImagingLayout
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Grade: DrawnEffect {
    private enum Steps: Equatable, Sendable {
        case stated([ColorStep], drawn: [AuthoredRecord])
        case following(ConcurrencyExtras.AnyHashableSendable, @Sendable (EffectFrame) -> [ColorStep])

        static func == (lhs: Self, rhs: Self) -> Bool {
            let still = EffectFrame(size: CGSize(width: 1, height: 1))
            return switch (lhs, rhs) {
            case (.stated(let left, _), .stated(let right, _)): left == right
            case (.following(let left, let held), .following(let right, let steps)): left == right && held(still) == steps(still)
            case (.stated, .following), (.following, .stated): false
            }
        }
    }

    private let steps: Steps
    public let drivers: EffectDriver
    public let authoredColors: [EffectColor]

    public init(_ steps: [ColorStep]) { (self.steps, drivers, authoredColors) = (.stated(steps, drawn: Self.records(of: steps)), [], []) }

    public init<Value: Hashable & Sendable>(
        following value: Value, drivers: EffectDriver = [], colors: [EffectColor] = [], _ steps: @escaping @Sendable (Value, EffectFrame) -> [ColorStep]
    ) {
        (self.steps, self.drivers, authoredColors) = (.following(ConcurrencyExtras.AnyHashableSendable(value), { frame in steps(value, frame) }), drivers, colors)
    }

    private static func records(of steps: [ColorStep]) -> [AuthoredRecord] {
        let limit = (steps: Int(imaging_color_program_limit.steps.rawValue), answers: Int(effect_grade_most_answers))
        let draws = steps.map(\.authored).reduce(into: [(steps: [AuthoredRecord], answers: Int)]()) { draws, step in
            let answers = step.members.count { member in member.lanes != nil }
            switch draws.last {
            case let last? where last.steps.count < limit.steps && last.answers + answers <= limit.answers: draws[draws.count - 1] = (last.steps + [step], last.answers + answers)
            case _: draws.append(([step], answers))
            }
        }
        return draws.map { draw in draw.steps.reduce(AuthoredRecord(effect_grade(count: UInt32(draw.steps.count)))) { grade, step in grade.followed(by: step) } }
    }

    private static func recorded(_ steps: [ColorStep]) -> (steps: [ColorStep], records: [AuthoredRecord]) { (steps, records(of: steps)) }

    public func draw(in frame: EffectFrame) -> EffectDraw { draws(in: frame).first ?? .unchanged }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        let drawn: (steps: [ColorStep], records: [AuthoredRecord]) =
            switch steps {
            case .stated(let steps, let records): (steps, records)
            case .following(_, let steps): Self.recorded(steps(frame))
            }
        let refusal = drawn.steps.lazy.compactMap(\.refusal).first
        return drawn.records.isEmpty ? [.unchanged] : drawn.records.map { record in EffectDraw(authored: record, refusal: refusal) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Grade: Codable {
    private enum CodingKeys: CodingKey { case steps }

    public init(from decoder: any Decoder) throws(any Error) { self.init(try decoder.container(keyedBy: CodingKeys.self).decode(forKey: .steps, as: [ColorStep].self)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch steps {
        case .stated(let steps, _):
            var stated = encoder.container(keyedBy: CodingKeys.self)
            try stated.encode(steps, forKey: .steps)
        case .following: throw RenderingError.refused(.init(.unfit, at: "steps", stating: "Code works out the steps of this grade for each frame, so no design states them"))
        }
    }
}
