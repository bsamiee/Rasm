internal import Algorithms
internal import EffectsLayout
internal import Encoding
public import Imaging
internal import ImagingLayout
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct Grade: DrawnEffect {
    private enum Steps: Equatable, Sendable {
        case stated([ColorStep], [EffectDraw])
        case following(ComputeEffectSession.Identity, @Sendable (EffectFrame) -> [ColorStep])

        static func == (left: Self, right: Self) -> Bool {
            switch (left, right) {
            case (.stated(let left, _), .stated(let right, _)): left == right
            case (.following(let left, _), .following(let right, _)): left == right
            case (.stated, .following), (.following, .stated): false
            }
        }
    }

    private let steps: Steps
    public let drivers: EffectDriver
    public let authoredColors: [EffectColor]

    public init(_ steps: [ColorStep]) {
        let draws = Self.draws(for: steps)
        let records = draws.lazy.map(\.authored)
        (self.steps, drivers, authoredColors) = (.stated(steps, draws), records.drivers, records.authoredColors)
    }

    public init<Value: Hashable & Sendable>(
        following value: Value, drivers: EffectDriver = [], colors: [EffectColor] = [], file: String = #fileID, line: Int = #line, column: Int = #column,
        _ steps: @escaping @Sendable (Value, EffectFrame) -> [ColorStep]
    ) { (self.steps, self.drivers, authoredColors) = (.following(ComputeEffectSession.Identity(value, file, line, column), { frame in steps(value, frame) }), drivers, colors) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let draws = draws(in: frame)
        return draws.count == 1
            ? draws[0] : draws[0].refused(by: .refused(.init(.unfit, at: "steps", stating: "These steps take \(draws.count) draws, one after the other, and a single function draws them all at once")))
    }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        switch steps {
        case .stated(_, let draws): draws
        case .following(_, let following): Self.draws(for: following(frame))
        }
    }

    private static func draws(for steps: [ColorStep]) -> [EffectDraw] {
        let limit = (steps: Int(imaging_color_program_limit.steps.rawValue), answers: Int(effect_grade_most_answers))
        let unfit = steps.enumerated().firstNonNil { index, step in step.refusal?.within("steps[\(index)]") }
        let records = unfit == nil ? steps.map(\.authored) : []
        let totals = records.reductions(0) { total, record in total + record.members.count { member in member.lanes != nil } }
        let crowded = totals.adjacentPairs().enumerated().firstNonNil { index, pair in
            RenderingError.Refusal.count(pair.1 - pair.0, within: 0...limit.answers, at: "steps[\(index)]", of: "values that follow a field")
        }
        switch unfit ?? crowded {
        case let refusal?: return [.unchanged.refused(by: .refused(refusal))]
        case nil where records.isEmpty: return [.unchanged]
        case nil:
            let boundaries = sequence(first: 0) { start in totals[start...].dropFirst().prefix(limit.steps).prefix { total in total - totals[start] <= limit.answers }.indices.last }
            return boundaries.adjacentPairs().map { start, end in
                let group = records[start..<end]
                return EffectDraw(authored: AuthoredRecord(effect_grade(count: UInt32(group.count))).followed(by: group))
            }
        }
    }
}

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
