internal import ConcurrencyExtras
internal import EffectsLayout
public import Imaging
internal import ImagingLayout
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Grade: DrawnEffect {
    private enum Steps: Equatable, Sendable {
        case stated([AuthoredRecord])
        case following(ConcurrencyExtras.AnyHashableSendable, @Sendable (EffectFrame) -> [ColorStep])

        static func == (lhs: Self, rhs: Self) -> Bool {
            let still = EffectFrame(size: CGSize(width: 1, height: 1))
            return switch (lhs, rhs) {
            case (.stated(let left), .stated(let right)): left == right
            case (.following(let left, let held), .following(let right, let steps)): left == right && held(still) == steps(still)
            case (.stated, .following), (.following, .stated): false
            }
        }
    }

    private let steps: Steps
    public let drivers: EffectDriver
    public let authoredColors: Set<Color>

    public init(_ steps: [ColorStep]) { (self.steps, drivers, authoredColors) = (.stated(Self.records(of: steps)), [], []) }

    public init<Value: Hashable & Sendable>(
        following value: Value, drivers: EffectDriver = [], colors: Set<Color> = [], _ steps: @escaping @Sendable (Value, EffectFrame) -> [ColorStep]
    ) {
        self.steps = .following(ConcurrencyExtras.AnyHashableSendable(value)) { frame in steps(value, frame) }
        (self.drivers, authoredColors) = (drivers, colors)
    }

    private static func records(of steps: [ColorStep]) -> [AuthoredRecord] {
        let limit = (steps: Int(Color_program_limit.color_program_limit_steps.rawValue), answers: Int(effect_grade_most_answers))
        let draws = steps.map(\.authored).reduce(into: [(steps: [AuthoredRecord], answers: Int)]()) { draws, step in
            let answers = step.controls.count
            switch draws.last {
            case let last? where last.steps.count < limit.steps && last.answers + answers <= limit.answers: draws[draws.count - 1] = (last.steps + [step], last.answers + answers)
            case _: draws.append(([step], answers))
            }
        }
        return draws.map { draw in draw.steps.reduce(AuthoredRecord(effect_grade(count: UInt32(draw.steps.count)))) { grade, step in grade.followed(by: step) } }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw { draws(in: frame).first ?? .unchanged }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        let records =
            switch steps {
            case .stated(let records): records
            case .following(_, let steps): Self.records(of: steps(frame))
            }
        return records.isEmpty ? [.unchanged] : records.map { record in EffectDraw(PictureFunction.grade, authored: record) }
    }
}
