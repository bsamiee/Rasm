internal import AppKit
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
    case stash(WindowPlacement, display: DisplayFrame, edge: LayoutEdge, peek: Double)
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

    var animatedFrameWrite: FrameWritePolicy {
        FrameWritePolicy(mode: frameWrite.mode, suspendEnhancedUserInterface: false, readBackTolerance: frameWrite.readBackTolerance, focusStepDelay: frameWrite.focusStepDelay)
    }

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
        case input(
            contact: Input.Contact, path: [PointerTarget] = [], focus: Int? = nil, hold: Duration = .zero, modifiers: Set<Modifier> = [], schedule: Input.Schedule = ActionStep.once,
            edges: Set<Input.Edge> = ActionStep.everyEdge, windows: [CGWindowID] = [])

        var ref: Int? {
            switch self {
            case .arrange(let ref, _, _), .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _): ref
            case .input(_, let path, let focus, _, _, _, _, _): focus ?? path.first?[case: \.element]
            }
        }

        fileprivate var rules: [(broken: Bool, key: Field, rule: String)] {
            switch self {
            case .press(_, let action): [(action == .raise, .action, "\(NSAccessibility.Action.raise.rawValue) takes focus and is not allowed in press")]
            case .arrange, .set, .select, .replace: []
            case .input(let contact, let path, _, let hold, let modifiers, let schedule, let edges, _): Self.rules(contact, path, hold, modifiers, schedule, edges)
            }
        }

        private static func rules(
            _ contact: Input.Contact, _ path: [PointerTarget], _ hold: Duration, _ modifiers: Set<Modifier>, _ schedule: Input.Schedule, _ edges: Set<Input.Edge>
        ) -> [(broken: Bool, key: Field, rule: String)] {
            let longest = Int(Input.replyLimit / .milliseconds(1))
            let spacing = hold + schedule.jitter
            let run = (schedule.every ?? .zero) * min(max(schedule.count, 1) - 1, longest) + hold
            let multi = (contact[case: \.text]?.count ?? 0) > 1
            let samples = path.compactMap { target in target[case: \.point] }
            let penned = samples.count(where: { sample in sample.pressure != nil || sample.tilt != nil })
            let plane = Double(Int32.max)
            let reach: Double? =
                switch contact {
                case .wheel(let by, _): max(by.x.magnitude, by.y.magnitude).rounded()
                case .button, .hover, .key, .text, .modifiers: nil
                }
            return [
                (!(1...longest).contains(schedule.count), .count, "count \(schedule.count) must be within 1...\(longest)"),
                (run > Input.replyLimit, .every, "step duration \(run) exceeds \(Input.replyLimit.components.seconds)s reply deadline"),
                ((schedule.every ?? spacing) < spacing, .every, "every \(schedule.every ?? spacing) must be at least hold plus jitter \(spacing)"),
                (schedule.every == nil && schedule.jitter > .zero, .jitter, "jitter \(schedule.jitter) requires every"), (contact == .text(""), .text, "text must not be empty"),
                (multi && !modifiers.isDisjoint(with: [.command, .control]), .modifiers, "multi-character text cannot use command or control modifiers"),
                (multi && edges != ActionStep.everyEdge, .edge, "multi-character text cannot specify a single edge"), (multi && hold > .zero, .hold, "multi-character text cannot specify hold"),
                (contact == .modifiers && modifiers.isEmpty, .modifiers, "hold requires at least one modifier"),
                (path.count > 1 && (reach != nil || schedule.count > 1), .path, "path of \(path.count) points cannot be combined with wheel scroll or repeat"),
                (samples.contains { sample in sample.at.x.magnitude > plane || sample.at.y.magnitude > plane }, .pointer, "pointer coordinates exceed \(Int32.max)"),
                (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, "wheel delta \(reach ?? 0) must be in 1..<\(Int32.max)"),
                (penned > 0 && contact != .button(.left), .button, "pen data requires left mouse button"),
                (penned > 0 && penned < path.count, .path, "pen data must be present on every point in path"),
                (
                    samples.contains { sample in !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0) }, .pointer,
                    "pen pressure must be in 0...1 and tilt in -1...1"
                )
            ]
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
            path.first?[case: \.point].map { sample in "\(path.count > 1 ? "from" : "at") \(sample)" }, path.dropFirst().last?[case: \.point].map { sample in "to \(sample)" },
            times > 1 ? "x\(times)" : nil
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    }

    // --- [ARGUMENTS]

    @CasePathable enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ref: Int)
        case point(Input.Sample)

        init(from decoder: any Decoder) throws {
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

    enum TextRange: Decodable, Hashable, Sendable, CustomStringConvertible {
        case characters(Range<Int>)
        case text(String)

        init(from decoder: any Decoder) throws {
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

        var description: String {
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

        struct Attempt: Encodable, Equatable, Sendable {
            let route: InputRoute.Kind
            let failure: DomainError<AutomationReason>
        }

        struct PopUp: Encodable, Equatable, Sendable {
            let window: CGWindowID
            let closed: Bool
        }

        struct Resolved: Encodable, Equatable, Sendable {
            enum Effect: String, Encodable, Sendable { case pressed, selected, focused }

            let ref: Int
            let effect: Effect
        }

        struct Scrolled: Encodable, Equatable, Sendable {
            struct Row: Encodable, Equatable, Sendable {
                let index: Int
                let label: String?
            }

            let horizontal: Double?
            let vertical: Double?
            let rows: Int?
            let showing: [Row]
        }

        struct Evidence: Encodable, Equatable, Sendable {
            enum Change: String, Encodable, Sendable { case value, selection, title, expanded, focused, opened, closed, window, drawn }

            let ref: Int?
            let change: Change
        }

        private enum CodingKeys: CodingKey { case proof, route, tried, activation, popUps, scrolled, resolved, evidence, openedContainer, restored }

        package let proof: Proof
        package var frame: CGRect?
        var route: InputRoute?
        var tried: [Attempt] = []
        var activation: ApplicationSession.ActivationState?
        var popUps: [PopUp] = []
        var scrolled: Scrolled?
        var resolved: Resolved?
        var evidence: Evidence?
        var openedContainer: Int?
        var restored: DomainError<AutomationReason>?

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
        case press(at: Int, action: String?, to: AttributeValue.Scalar?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
        case hold(modifiers: Set<Modifier>, hold: ActionStep.Milliseconds)
    }

    fileprivate enum Button: String, Decodable {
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

    fileprivate enum Field: CodingKey { case action, to, key, text, modifiers, pointer, path, button, by, hold, count, every, jitter, edge }
}

extension ActionStep {
    package init(arranging arrangement: WindowArrangement, at ref: Int, motion: WindowMotion = .immediate) {
        self.init(action: .arrange(ref: ref, arrangement: arrangement, motion: motion), from: .accessibility)
    }

    package init(from decoder: any Decoder) throws {
        let (action, from): (Action, InputRoute.Kind?) =
            switch try Wire(from: decoder) {
            case .key(_?, _?, _, _, _, _, _, _, _, _):
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath + [Field.text], debugDescription: "key and text cannot both be set"))
            case .key(nil, nil, _, _, _, _, _, _, _, _):
                throw DecodingError.keyNotFound(Field.key, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "No value associated with key key"))
            case .key(let key?, nil, let at, let modifiers, let hold, let count, let every, let jitter, let edge, let from):
                (Self.input(.key(key), modifiers: modifiers, hold: hold, count: count, every: every, jitter: jitter, edge: edge, focus: at), from)
            case .key(nil, let text?, let at, let modifiers, let hold, let count, let every, let jitter, let edge, let from):
                (Self.input(.text(text), modifiers: modifiers, hold: hold, count: count, every: every, jitter: jitter, edge: edge, focus: at), from)
            case .pointer(let head, let tail, let by, let button, let unit, let modifiers, let windows, let hold, let count, let every, let jitter, let edge, let from):
                (
                    Self.input(
                        by.map { by in Input.Contact.wheel(by: by, unit: unit?.unit ?? .pixel) } ?? button?.contact ?? .button(.left), modifiers: modifiers, hold: hold, count: count, every: every,
                        jitter: jitter, edge: edge, path: [head] + (tail ?? []), windows: windows), from
                )
            case .press(let ref, _, .some(.text(let text)), let range?, let from): (.replace(ref: ref, range: range, text: text), from)
            case .press(_, _, _?, _?, _): throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath + [Field.to], debugDescription: "range replacement requires text"))
            case .press(let ref, _, nil, let range?, let from): (.select(ref: ref, range: range), from)
            case .press(let ref, _, let value?, nil, let from): (.set(ref: ref, value: value), from)
            case .press(let ref, let name, nil, nil, let from): (.press(ref: ref, action: name.map(NSAccessibility.Action.init(rawValue:)) ?? .press), from)
            case .hold(let modifiers, let hold): (.input(contact: .modifiers, hold: hold.duration, modifiers: modifiers), nil)
            }
        let refused = action.rules.filter(\.broken)
        self =
            switch refused.first {
            case let first?: throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath + [first.key], debugDescription: refused.map(\.rule).joined(separator: "; ")))
            case nil: Self(action: action, from: from)
            }
    }

    private static func input(
        _ contact: Input.Contact, modifiers: Set<Modifier>?, hold: Milliseconds?, count: Int?, every: Milliseconds?, jitter: Milliseconds?, edge: Input.Edge?, path: [PointerTarget] = [],
        focus: Int? = nil, windows: [CGWindowID]? = nil
    ) -> Action {
        let held = modifiers ?? []
        let keyed = edge != nil || (hold?.duration ?? .zero) > .zero || !held.isDisjoint(with: [.command, .control])
        let typed = contact[case: \.text].flatMap { text in keyed && text.count == 1 ? text.first : nil }
        return .input(
            contact: typed.map { character in Input.Contact.key(Key(character)) } ?? contact, path: path, focus: focus, hold: hold?.duration ?? .zero, modifiers: held,
            schedule: Input.Schedule(count: count ?? 1, every: every?.duration, jitter: jitter?.duration ?? .zero), edges: edge.map { edge in [edge] } ?? everyEdge, windows: windows ?? [])
    }
}
