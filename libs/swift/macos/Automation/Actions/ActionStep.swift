package import AppKit
internal import CasePaths
internal import CasePathsCore
package import CoreGraphics
internal import Encoding
package import Errors
internal import Foundation
package import KeyLayout
package import WindowLayout
package import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package enum WindowArrangement: Sendable {
    case place(WindowPlacement)
    case undo
    case redo
    case cycle(id: String, placements: [WindowPlacement], transition: CycleTransition)
    case stash(WindowPlacement, display: DisplayFrame, edge: DisplayDirection, peek: Double)
    case peek
    case reveal
    case restore(display: DisplayFrame? = nil)
}

package struct ActionPolicy: Sendable {
    package var stepLimit = 256
    package var rowSearchBudget = 256
    package var menuDepth = 64
    package var hostDepth = 16
    package var landingTolerance: CGFloat = 4
    package var frameWrite = FrameWritePolicy(verifyReadBack: true, readBackTolerance: 1)

    var animatedFrameWrite: FrameWritePolicy { FrameWritePolicy(mode: frameWrite.mode, suspendEnhancedUserInterface: false, readBackTolerance: frameWrite.readBackTolerance) }

    package init() {}
}

package struct ActionStep: Decodable, Sendable, CustomStringConvertible {
    // --- [CONSTANTS]

    static let once = Input.Schedule(count: 1, every: nil, jitter: .zero)
    static let everyEdge = Set(Input.Edge.allCases)

    // --- [STEP]

    enum Action: Sendable {
        case arrange(ref: Int, arrangement: WindowArrangement, motion: WindowMotion)
        case press(ref: Int, action: NSAccessibility.Action)
        case set(ref: Int, value: AttributeValue.Scalar)
        case select(ref: Int, range: TextRange)
        case replace(ref: Int, range: TextRange, text: String)
        case input(contact: Input.Contact, path: [PointerTarget], focus: Int?, hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<Input.Edge>, windows: [CGWindowID])

        var ref: Int? {
            switch self {
            case .arrange(let ref, _, _), .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _): ref
            case .input(_, let path, let focus, _, _, _, _, _): focus ?? path.first?[case: \.element]
            }
        }
    }

    let action: Action
    let from: InputRoute.Kind?

    package var description: String {
        switch action {
        case .arrange(let ref, _, _): "arrange window at ref \(ref)"
        case .press(_, let action): action.rawValue
        case .set(_, let value): "set \(value)"
        case .select(_, let range): "select \(range)"
        case .replace(_, let range, let text): "replace \(range) with \(text.debugDescription)"
        case .input(let contact, let path, _, _, let modifiers, let schedule, let edges, _): Self.gesture(contact, path, modifiers, schedule, edges)
        }
    }

    private static func gesture(_ contact: Input.Contact, _ path: [PointerTarget], _ modifiers: Set<Modifier>, _ schedule: Input.Schedule, _ edges: Set<Input.Edge>) -> String {
        let pen = path.contains { target in target[case: \.point].map { sample in sample.pressure != nil || sample.tilt != nil } == true }
        let lead = path.count > 1 ? "from" : "at"
        let (gesture, times): (String, Int) =
            switch (contact, edges.count == 1 ? edges.first : nil) {
            case (_, let edge?): ("\(contact) \(edge.rawValue)", schedule.count)
            case (.button, nil) where path.count > 1 && pen: ("pen stroke", 1)
            case (.button, nil) where path.count > 1: ("\(contact) drag", 1)
            case (.button, nil) where schedule.count == 2: ("\(contact) double click", 1)
            case (.button, nil): ("\(contact) click", schedule.count)
            case (.hover, nil), (.wheel, nil), (.key, nil), (.text, nil), (.modifiers, nil): ("\(contact)", schedule.count)
            }
        let parts: [String?] = [
            gesture, modifiers.isEmpty ? nil : "+\(Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+"))",
            path.first?[case: \.point].map { sample in "\(lead) \(sample)" }, path.dropFirst().last?[case: \.point].map { sample in "to \(sample)" }, times > 1 ? "x\(times)" : nil
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    }

    // --- [ARGUMENTS]

    package struct Pacing: Hashable, Sendable {
        package static let once = Self()

        let hold: Duration
        let count: Int
        let every: Duration?
        let jitter: Duration
        let edge: Input.Edge?

        package init(hold: Duration = .zero, count: Int = 1, every: Duration? = nil, jitter: Duration = .zero, edge: Input.Edge? = nil) {
            (self.hold, self.count, self.every, self.jitter, self.edge) = (hold, count, every, jitter, edge)
        }
    }

    package enum Button: String, Decodable, Sendable {
        case left, right, center = "middle", hover = "none"

        var contact: Input.Contact {
            switch self {
            case .left: .button(.left)
            case .right: .button(.right)
            case .center: .button(.center)
            case .hover: .hover
            }
        }
    }

    @CasePathable package enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ref: Int)
        case point(Input.Sample)

        package init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self =
                switch try value.decodeIfMatching(Int.self) {
                case let ref?: .element(ref: ref)
                case nil:
                    switch try value.decode([Double].self) {
                    case let numbers where [2, 3, 5].contains(numbers.count):
                        .point(Input.Sample(at: SIMD2(numbers[0], numbers[1]), pressure: numbers.dropFirst(2).first, tilt: numbers.count == 5 ? SIMD2(numbers[3], numbers[4]) : nil))
                    case let numbers: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(numbers) is not a ref or [x, y, pressure?, tiltX?, tiltY?]")
                    }
                }
        }
    }

    package enum TextRange: Decodable, Hashable, Sendable, CustomStringConvertible {
        case characters(Range<Int>)
        case text(String)

        package init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self =
                switch try value.decodeIfMatching(String.self) {
                case let text?: .text(text)
                case nil:
                    switch try value.decode(Control.TextRange.self) {
                    case let span where span.location >= 0 && (0...Int.max - span.location).contains(span.length): .characters(span.location..<span.location + span.length)
                    case let span: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(span) is not text or {location, length} within \(Int.max)")
                    }
                }
        }

        package var description: String {
            switch self {
            case .characters(let span): "\(span.lowerBound)+\(span.count)"
            case .text(let text): text.debugDescription
            }
        }
    }

    package enum WindowMotion: Sendable { case immediate, animated }

    // --- [PLANNING]

    package struct StepOutcome: Encodable, Equatable, Sendable {
        package enum Proof: String, Encodable, Sendable { case accepted, change, value, scrollLimit, delivered, posted, unanswered, exit, unchanged }

        package struct Attempt: Encodable, Equatable, Sendable {
            package let route: InputRoute.Kind
            package let failure: DomainError<AutomationReason>
        }

        package struct PopUp: Encodable, Equatable, Sendable {
            package let window: CGWindowID
            package let closed: Bool
        }

        package struct Resolved: Encodable, Equatable, Sendable {
            package enum Effect: String, Encodable, Sendable { case pressed, selected, focused }

            package let ref: Int
            package let effect: Effect
        }

        package struct Scrolled: Encodable, Equatable, Sendable {
            package struct Row: Encodable, Equatable, Sendable {
                package let index: Int
                package let label: String?
            }

            package let horizontal: Double?
            package let vertical: Double?
            package let rows: Int?
            package let showing: [Row]
        }

        package struct Evidence: Encodable, Equatable, Sendable {
            package enum Change: String, Encodable, Sendable { case value, selection, title, expanded, focused, opened, closed, window, drawn }

            package let ref: Int?
            package let change: Change
        }

        private enum CodingKeys: CodingKey { case proof, route, tried, activation, popUps, scrolled, resolved, evidence, openedContainer, restored }

        package let proof: Proof
        package internal(set) var frame: CGRect?
        package internal(set) var route: InputRoute?
        package internal(set) var tried: [Attempt] = []
        package internal(set) var activation: ApplicationSession.ActivationState?
        package internal(set) var popUps: [PopUp] = []
        package internal(set) var scrolled: Scrolled?
        package internal(set) var resolved: Resolved?
        package internal(set) var evidence: Evidence?
        package internal(set) var openedContainer: Int?
        package internal(set) var restored: DomainError<AutomationReason>?

        consuming func with(_ edit: (inout Self) -> Void) -> Self {
            edit(&self)
            return self
        }
    }

    enum Scrolling { case writing, reading, reporting }

    enum ReadBack {
        case posting
        case change
        case value(attribute: NSAccessibility.Attribute, before: AttributeValue.Scalar?, after: AttributeValue.Scalar, masked: Bool = false)
        case position(before: [Double])

        init(contact: Input.Contact, edges: Set<Input.Edge>) {
            self =
                switch contact {
                case .button, .key, .text, .wheel: edges == ActionStep.everyEdge ? .change : .posting
                case .hover, .modifiers: .posting
                }
        }
    }

    @CasePathable enum ExecutionPlan {
        case proven(StepOutcome.Proof)
        case answered(ReadBack)
        case posting(route: InputRoute, inputs: [Input], readBack: ReadBack)
        case opening(action: NSAccessibility.Action)
    }

    struct Planned {
        let window: CGWindowID?
        let plan: ExecutionPlan
        var tried: [StepOutcome.Attempt] = []

        func reading(_ readBack: ReadBack, after earlier: [StepOutcome.Attempt]) -> Self? {
            switch plan {
            case .posting(let route, let inputs, _): Self(window: window, plan: .posting(route: route, inputs: inputs, readBack: readBack), tried: earlier + tried)
            case .proven, .answered: Self(window: window, plan: .answered(readBack), tried: earlier + tried)
            case .opening: nil
            }
        }
    }

    struct HeldContact: Sendable {
        let clickState: Int64
        let route: InputRoute
        let path: [Input.Sample]
    }

    // --- [DECODING]

    @TaggedDecodable fileprivate enum Wire {
        case key(
            key: Key?, text: String?, at: Int?, modifiers: Set<Modifier>?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?, jitter: ActionStep.Milliseconds?,
            edge: Input.Edge?, from: InputRoute.Kind?)
        case pointer(
            pointer: ActionStep.PointerTarget, path: [ActionStep.PointerTarget]?, by: SIMD2<Double>?, button: ActionStep.Button?, unit: ActionStep.ScrollUnit?, modifiers: Set<Modifier>?,
            windows: [CGWindowID]?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?, jitter: ActionStep.Milliseconds?, edge: Input.Edge?, from: InputRoute.Kind?)
        case press(at: Int, action: NSAccessibility.Action?, to: AttributeValue.Scalar?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
        case hold(modifiers: Set<Modifier>, hold: ActionStep.Milliseconds)
    }

    fileprivate enum ScrollUnit: String, Decodable {
        case pixel, line

        var unit: CGScrollEventUnit {
            switch self {
            case .pixel: .pixel
            case .line: .line
            }
        }
    }

    fileprivate struct Milliseconds: Decodable {
        let duration: Duration

        init(from decoder: any Decoder) throws { duration = .milliseconds(try decoder.decode(within: 0...Input.replyLimit / .milliseconds(1))) }
    }

    package enum Field: String, CodingKey, Sendable {
        case action, to, key, text, modifiers, pointer, path, button, by, hold, count, every, jitter, edge

        func refusal(_ rule: String, at codingPath: [any CodingKey]) -> DecodingError { .dataCorrupted(DecodingError.Context(codingPath: codingPath + [self], debugDescription: rule)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [CONSTRUCTORS]

    package static func arrange(_ arrangement: WindowArrangement, at ref: Int, motion: WindowMotion = .immediate) -> Self {
        Self(action: .arrange(ref: ref, arrangement: arrangement, motion: motion), from: .accessibility)
    }

    package static func press(_ ref: Int, action: NSAccessibility.Action = .press, from route: InputRoute.Kind? = nil) throws(DomainError<AutomationReason>) -> Self {
        switch action {
        case .raise: throw .init(subject: "press of ref \(ref)", reason: .invalidStep(field: .action, rules: ["\(NSAccessibility.Action.raise.rawValue) takes focus and is not allowed in press"]))
        case let action: Self(action: .press(ref: ref, action: action), from: route)
        }
    }

    package static func set(_ ref: Int, to value: AttributeValue.Scalar, from route: InputRoute.Kind? = nil) -> Self { Self(action: .set(ref: ref, value: value), from: route) }

    package static func select(_ range: TextRange, in ref: Int, from route: InputRoute.Kind? = nil) -> Self { Self(action: .select(ref: ref, range: range), from: route) }

    package static func replace(_ range: TextRange, in ref: Int, with text: String, from route: InputRoute.Kind? = nil) -> Self {
        Self(action: .replace(ref: ref, range: range, text: text), from: route)
    }

    package static func key(_ key: Key, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into ref: Int? = nil, from route: InputRoute.Kind? = nil) throws(DomainError<AutomationReason>) -> Self
    { Self(action: try input(.key(key), modifiers: modifiers, pacing: pacing, focus: ref), from: route) }

    package static func type(
        _ text: String, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into ref: Int? = nil, from route: InputRoute.Kind? = nil
    ) throws(DomainError<AutomationReason>) -> Self { Self(action: try input(.text(text), modifiers: modifiers, pacing: pacing, focus: ref), from: route) }

    package static func pointer(
        at target: PointerTarget, button: Button = .left, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once, windows: [CGWindowID] = [],
        from route: InputRoute.Kind? = nil
    ) throws(DomainError<AutomationReason>) -> Self { Self(action: try input(button.contact, modifiers: modifiers, pacing: pacing, path: [target] + path, windows: windows), from: route) }

    package static func scroll(
        by distance: SIMD2<Double>, at target: PointerTarget, unit: CGScrollEventUnit = .pixel, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once,
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(DomainError<AutomationReason>) -> Self {
        Self(action: try input(.wheel(by: distance, unit: unit), modifiers: modifiers, pacing: pacing, path: [target] + path, windows: windows), from: route)
    }

    package static func hold(_ modifiers: Set<Modifier>, for duration: Duration) throws(DomainError<AutomationReason>) -> Self {
        Self(action: try input(.modifiers, modifiers: modifiers, pacing: Pacing(hold: duration)), from: nil)
    }

    // --- [DECODING]

    package init(from decoder: any Decoder) throws {
        let at = decoder.codingPath
        let paced = { (hold: Milliseconds?, count: Int?, every: Milliseconds?, jitter: Milliseconds?, edge: Input.Edge?) in
            Pacing(hold: hold?.duration ?? .zero, count: count ?? 1, every: every?.duration, jitter: jitter?.duration ?? .zero, edge: edge)
        }
        self =
            switch try Wire(from: decoder) {
            case .key(_?, _?, _, _, _, _, _, _, _, _): throw Field.text.refusal("key and text cannot both be set", at: at)
            case .key(nil, nil, _, _, _, _, _, _, _, _): throw DecodingError.keyNotFound(Field.key, DecodingError.Context(codingPath: at, debugDescription: "No value associated with key key"))
            case .key(let key?, nil, let ref, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in try .key(key, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: ref, from: route) }
            case .key(nil, let text?, let ref, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in try .type(text, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: ref, from: route) }
            case .pointer(let head, let tail, let distance?, _, let unit, let modifiers, let windows, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in
                    try .scroll(
                        by: distance, at: head, unit: unit?.unit ?? .pixel, through: tail ?? [], modifiers: modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), windows: windows ?? [],
                        from: route)
                }
            case .pointer(let head, let tail, nil, let button, _, let modifiers, let windows, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in
                    try .pointer(
                        at: head, button: button ?? .left, through: tail ?? [], modifiers: modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), windows: windows ?? [], from: route)
                }
            case .press(let ref, .raise?, _, _, let route): try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in try .press(ref, action: .raise, from: route) }
            case .press(let ref, _, .some(.text(let text)), let range?, let route): .replace(range, in: ref, with: text, from: route)
            case .press(_, _, _?, _?, _): throw Field.to.refusal("range replacement requires text", at: at)
            case .press(let ref, _, nil, let range?, let route): .select(range, in: ref, from: route)
            case .press(let ref, _, let value?, nil, let route): .set(ref, to: value, from: route)
            case .press(let ref, let action, nil, nil, let route): try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in try .press(ref, action: action ?? .press, from: route) }
            case .hold(let modifiers, let hold): try Self.decoded(at: at) { () throws(DomainError<AutomationReason>) in try .hold(modifiers, for: hold.duration) }
            }
    }

    private static func decoded(at codingPath: [any CodingKey], _ build: () throws(DomainError<AutomationReason>) -> Self) throws(DecodingError) -> Self {
        try Result(catching: build).mapError { (failure: DomainError<AutomationReason>) -> DecodingError in
            failure.reason[case: \.invalidStep].map { field, rules in field.refusal(rules.joined(separator: "; "), at: codingPath) }
                ?? .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: failure.localizedDescription, underlyingError: failure))
        }.get()
    }

    // --- [RULES]

    private static func input(
        _ contact: Input.Contact, modifiers held: Set<Modifier>, pacing: Pacing, path: [PointerTarget] = [], focus: Int? = nil, windows: [CGWindowID] = []
    ) throws(DomainError<AutomationReason>) -> Action {
        let schedule = Input.Schedule(count: pacing.count, every: pacing.every, jitter: pacing.jitter)
        let edges = pacing.edge.map { edge in [edge] } ?? everyEdge
        let keyed = pacing.edge != nil || pacing.hold > .zero || !held.isDisjoint(with: [.command, .control])
        let typed = contact.text.flatMap { text in keyed && text.count == 1 ? text.first : nil }.map { character in Input.Contact.key(Key(character)) } ?? contact
        let longest = Int(Input.replyLimit / .milliseconds(1))
        let spacing = pacing.hold + schedule.jitter
        let run = (schedule.every ?? .zero) * min(max(schedule.count, 1) - 1, longest) + pacing.hold
        let multi = (typed.text?.count ?? 0) > 1
        let samples = path.compactMap { target in target[case: \.point] }
        let penned = samples.count(where: { sample in sample.pressure != nil || sample.tilt != nil })
        let plane = Double(Int32.max)
        let reach = typed.wheel.map { wheel in max(wheel.by.x.magnitude, wheel.by.y.magnitude).rounded() }
        let rules: [(broken: Bool, key: Field, rule: String)] = [
            (pacing.hold < .zero, .hold, "hold \(pacing.hold) must not be negative"), ((schedule.every ?? .zero) < .zero, .every, "every \(schedule.every ?? .zero) must not be negative"),
            (schedule.jitter < .zero, .jitter, "jitter \(schedule.jitter) must not be negative"),
            (!(1...longest).contains(schedule.count), .count, "count \(schedule.count) must be within 1...\(longest)"),
            (run > Input.replyLimit, .every, "step duration \(run) exceeds \(Input.replyLimit.components.seconds)s reply deadline"),
            ((schedule.every ?? spacing) < spacing, .every, "every \(schedule.every ?? spacing) must be at least hold plus jitter \(spacing)"),
            (schedule.every == nil && schedule.jitter > .zero, .jitter, "jitter \(schedule.jitter) requires every"), (typed == .text(""), .text, "text must not be empty"),
            (multi && !held.isDisjoint(with: [.command, .control]), .modifiers, "multi-character text cannot use command or control modifiers"),
            (multi && edges != everyEdge, .edge, "multi-character text cannot specify a single edge"), (multi && pacing.hold > .zero, .hold, "multi-character text cannot specify hold"),
            (typed == .modifiers && held.isEmpty, .modifiers, "hold requires at least one modifier"),
            (path.count > 1 && (reach != nil || schedule.count > 1), .path, "path of \(path.count) points cannot be combined with wheel scroll or repeat"),
            (samples.contains { sample in sample.at.x.magnitude > plane || sample.at.y.magnitude > plane }, .pointer, "pointer coordinates exceed \(Int32.max)"),
            (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, "wheel delta \(reach ?? 0) must be in 1..<\(Int32.max)"),
            (penned > 0 && typed != .button(.left), .button, "pen data requires left mouse button"), (penned > 0 && penned < path.count, .path, "pen data must be present on every point in path"),
            (
                samples.contains { sample in !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0) }, .pointer,
                "pen pressure must be in 0...1 and tilt in -1...1"
            )
        ]
        let refused = rules.filter(\.broken)
        return switch refused.first {
        case let first?: throw .init(subject: "\(typed)", reason: .invalidStep(field: first.key, rules: refused.map(\.rule)))
        case nil: .input(contact: typed, path: path, focus: focus, hold: pacing.hold, modifiers: held, schedule: schedule, edges: edges, windows: windows)
        }
    }
}

extension NSAccessibility.Action: @retroactive Decodable {}
