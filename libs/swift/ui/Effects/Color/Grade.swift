internal import Algorithms
internal import EffectsLayout
internal import Encoding
public import Imaging
internal import ImagingLayout
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct Grade: DrawnEffect {
    private struct Recipe: Equatable, Sendable {
        let steps: [ColorStep]
        let records: Result<[AuthoredRecord], RenderingError>

        init(_ steps: [ColorStep]) {
            let limit = (steps: Int(imaging_color_program_limit.steps.rawValue), answers: Int(effect_grade_most_answers))
            let unfit = steps.enumerated().firstNonNil { index, step in
                step.refusal.map { error in error.refusal.map { refusal in RenderingError.refused(refusal.within("steps[\(index)]")) } ?? error }
            }
            let authored = unfit == nil ? steps.map(\.authored) : []
            let answers = authored.map { step in step.members.count { member in member.lanes != nil } }
            let crowded = answers.enumerated().firstNonNil { index, count in
                RenderingError.Refusal.count(count, within: 0...limit.answers, at: "steps[\(index)]", of: "values that follow a field").map(RenderingError.refused)
            }
            let groups = answers.indices.reduce(into: [(steps: Range<Int>, answers: Int)]()) { groups, index in
                let joined = groups.last.flatMap { last in last.steps.count < limit.steps && last.answers + answers[index] <= limit.answers ? last : nil }
                groups.removeLast(joined == nil ? 0 : 1)
                groups.append((steps: (joined?.steps.lowerBound ?? index)..<(index + 1), answers: (joined?.answers ?? 0) + answers[index]))
            }
            self.steps = steps
            records =
                switch unfit ?? crowded {
                case let error?: .failure(error)
                case nil: .success(groups.map { group in authored[group.steps].reduce(AuthoredRecord(effect_grade(count: UInt32(group.steps.count)))) { grade, step in grade.followed(by: step) } })
                }
        }

        var draws: [EffectDraw] {
            switch records {
            case .failure(let error): [EffectDraw.unchanged.refused(by: error)]
            case .success(let records) where records.isEmpty: [.unchanged]
            case .success(let records): records.map { record in EffectDraw(authored: record) }
            }
        }

        static func == (left: Self, right: Self) -> Bool { left.steps == right.steps }
    }

    private enum Steps: Equatable, Sendable {
        case stated(Recipe)
        case following(ComputeEffectSession.Identity, @Sendable (EffectFrame) -> [ColorStep])

        static func == (left: Self, right: Self) -> Bool {
            switch (left, right) {
            case (.stated(let left), .stated(let right)): left == right
            case (.following(let left, _), .following(let right, _)): left == right
            case (.stated, .following), (.following, .stated): false
            }
        }
    }

    private let steps: Steps
    public let drivers: EffectDriver
    public let authoredColors: [EffectColor]

    public init(_ steps: [ColorStep]) {
        let recipe = Recipe(steps)
        let records = recipe.records.success ?? []
        (self.steps, drivers, authoredColors) = (.stated(recipe), records.drivers, records.authoredColors)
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
        case .stated(let recipe): recipe.draws
        case .following(_, let following): Recipe(following(frame)).draws
        }
    }
}

extension Grade: Codable {
    private enum CodingKeys: CodingKey { case steps }

    public init(from decoder: any Decoder) throws(any Error) { self.init(try decoder.container(keyedBy: CodingKeys.self).decode(forKey: .steps, as: [ColorStep].self)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch steps {
        case .stated(let recipe):
            var stated = encoder.container(keyedBy: CodingKeys.self)
            try stated.encode(recipe.steps, forKey: .steps)
        case .following: throw RenderingError.refused(.init(.unfit, at: "steps", stating: "Code works out the steps of this grade for each frame, so no design states them"))
        }
    }
}
