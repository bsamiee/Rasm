internal import AsyncAlgorithms
public import CasePaths
internal import Concurrency
public import CoreGraphics
public import Encoding
public import Foundation
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Macro<Action: Codable & Hashable & Sendable, Retrigger: Codable & Hashable & Sendable>: Codable, Hashable, Identifiable, Sendable {
    @MemberwiseInit(.public) public struct Step: Codable, Hashable, Identifiable, Sendable {
        @CasePathable public enum Operation: Codable, Hashable, Sendable {
            case action(TriggerBinding<Action>.Output, target: ActionTarget? = nil)
            case wait(Duration)
            case onlyIf(RuleCondition, [JSONDocument<Step>])
            case times(Int, [JSONDocument<Step>])
        }

        public var id: UUID = UUID()
        public var operation: Operation

        public var children: [JSONDocument<Self>]? {
            get {
                switch operation {
                case .onlyIf(_, let steps), .times(_, let steps): steps
                case .action, .wait: nil
                }
            }
            set {
                operation =
                    switch operation {
                    case .onlyIf(let condition, _): .onlyIf(condition, newValue ?? [])
                    case .times(let count, _): .times(count, newValue ?? [])
                    case .action, .wait: operation
                    }
            }
        }

        fileprivate var outputs: [TriggerBinding<Action>.Output] { operation[case: \.action].map { [$0.0] } ?? children?.flatMap(\.known.outputs) ?? [] }
    }

    public enum PlaybackError: Error, Equatable {
        case cancelled
        case missing(UUID)
        case recursion(UUID)
    }

    public var id: UUID = UUID()
    public var name: String
    public var retrigger: Retrigger
    public var steps: [JSONDocument<Step>] = []

    public static func callers(of id: UUID, in macros: some Sequence<Self>, reference: (Action) -> UUID?) -> Set<UUID> {
        let calls = macros.flatMap { macro in macro.steps.flatMap(\.known.outputs).compactMap { reference($0.action) }.map { (called: $0, caller: macro.id) } }
        let incoming = Dictionary(grouping: calls, by: \.called)
        let start = Set([id])
        let levels = sequence(first: (found: start, seen: start)) { level in
            let next = Set(level.found.flatMap { called in incoming[called, default: []].map(\.caller) }).subtracting(level.seen)
            return next.isEmpty ? nil : (next, level.seen.union(next))
        }
        return Set(levels.flatMap(\.found))
    }
}

// --- [RECORDING] -----------------------------------------------------------------------

extension Macro {
    public struct Sources: Sendable {
        private let bindings: [UUID: (condition: RuleCondition, binding: TriggerBinding<Action>)]
        private let bound: Set<Trigger>

        public init(_ snapshot: RuleSnapshot<Action>) {
            let enabled = snapshot.activeBindings()
            bound = Set(enabled.map(\.binding.trigger))
            let recordable = enabled.filter { source in
                let outputs = source.binding.outputs
                return source.binding.disposition == .run && !outputs.isEmpty
                    && outputs.allSatisfy { output in output.phase == outputs.first?.phase && !output.lazy && !output.halt && !output.repeats }
            }
            bindings = Dictionary(recordable.map { ($0.binding.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        public func recording(for ids: [UUID]) -> (bindings: [TriggerBinding<Action>], steps: @Sendable () -> [JSONDocument<Step>])? {
            @Sendable func applying(_ condition: RuleCondition, to steps: [JSONDocument<Step>]) -> [JSONDocument<Step>] {
                condition.isAlways ? steps : [JSONDocument(Step(operation: .onlyIf(condition, steps)))]
            }
            let sources = ids.compactMap { bindings[$0] }
            let rows = sources.map(\.binding)
            let available = !rows.isEmpty && rows.count == ids.count && !bound.contains(.sequence(rows.map(\.trigger)))
            return available
                ? (
                    rows,
                    {
                        sources.flatMap { condition, row in
                            let actions = row.outputs.map { output in JSONDocument(Step(operation: .action(output, target: row.target))) }
                            return applying(condition, to: applying(row.condition, to: actions))
                        }
                    }
                ) : nil
        }
    }

    public static func recording(_ decisions: some Collection<InputRouter<Action>.Decision>) -> [JSONDocument<Step>] {
        let events = decisions.flatMap { decision in decision.emissions.map { emission in (time: decision.event.timestamp, target: decision.target, emission: emission) } }
        let ends = Dictionary(events.filter { $0.emission.edge == .up || $0.emission.edge == .cancel }.map { ($0.emission.press, $0.time) }, uniquingKeysWith: min)
        let starts = events.filter { $0.emission.edge != .up && $0.emission.edge != .cancel }
        return zip(starts, [nil] + starts.map(Optional.some)).flatMap { current, previous -> [JSONDocument<Step>] in
            let last = previous.map { event in event.emission.edge == .down ? ends[event.emission.press] ?? event.time : event.time + event.emission.output.hold }
            let pause = current.time - (last ?? current.time)
            var output = current.emission.output
            let end = current.emission.edge == .down ? ends[current.emission.press] : nil
            output.hold = end.map { max(.zero, $0 - current.time) } ?? output.hold
            let action = JSONDocument(Step(operation: .action(output, target: current.target)))
            return pause > .zero ? [JSONDocument(Step(operation: .wait(pause))), action] : [action]
        }
    }
}

// --- [PLAYBACK] ------------------------------------------------------------------------

extension Macro {
    public func play<Failure: Error>(
        target: ActionTarget = .focused, flags: CGEventFlags = [], clock: some Clock<Duration> = ContinuousClock(), isolation: isolated (any Actor)? = #isolation, reference: (Action) -> UUID?,
        resolve: (UUID) -> Self?, matches: (RuleCondition) -> Bool, failure: (PlaybackError) -> Failure, emit: (TriggerBinding<Action>.Output, ActionTarget) async throws(Failure) -> Void
    ) async throws(Failure) {
        func run(_ steps: [JSONDocument<Step>], target: ActionTarget, flags: CGEventFlags, path: Set<UUID>, isolation: isolated (any Actor)? = #isolation) async throws(Failure) {
            try await steps.async.forEach(isolation: isolation) { step async throws(Failure) in
                switch step.known.operation {
                case _ where Task.isCancelled: throw failure(.cancelled)
                case .wait(let duration): do { try await clock.sleep(for: duration) } catch { throw failure(.cancelled) }
                case .onlyIf(let condition, let children): try await run(matches(condition) ? children : [], target: target, flags: flags, path: path)
                case .times(let count, let children):
                    try await (0..<(children.isEmpty ? 0 : max(0, count))).async.forEach { _ async throws(Failure) in try await run(children, target: target, flags: flags, path: path) }
                case .action(var output, let destination) where matches(output.condition):
                    output.flags.formUnion(flags)
                    let recipient = destination ?? target
                    switch reference(output.action) {
                    case nil: try await emit(output, recipient)
                    case let id? where path.contains(id): throw failure(.recursion(id))
                    case let id?:
                        switch resolve(id) {
                        case let nested?: try await run(nested.steps, target: recipient, flags: output.flags, path: path.union([id]))
                        case nil: throw failure(.missing(id))
                        }
                    }
                case .action: return
                }
            }
        }
        try await run(steps, target: target, flags: flags, path: [id], isolation: isolation)
    }
}
