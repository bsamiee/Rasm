import AppKit
import CasePaths
import CasePathsCore
package import CoreGraphics
import Encoding
import Errors
import Foundation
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

package struct ActionStep: Decodable, Sendable, CustomStringConvertible {
    // --- [CONSTANTS]

    static let once = Input.Schedule(count: 1, every: nil, jitter: .zero)
    static let everyEdge: Set<Input.Edge> = Set(Input.Edge.allCases)

    // --- [DECODING]

    @TaggedDecodable
    fileprivate enum Decoded {
        case key(
            key: Key?,
            text: String?,
            at: Int?,
            modifiers: Set<Modifier>?,
            hold: ActionStep.Milliseconds?,
            count: Int?,
            every: ActionStep.Milliseconds?,
            jitter: ActionStep.Milliseconds?,
            edge: Input.Edge?,
            from: InputRoute.Kind?,
        )
        case pointer(
            pointer: ActionStep.PointerTarget,
            path: [ActionStep.PointerTarget]?,
            by: SIMD2<Double>?,
            button: ActionStep.Button?,
            unit: ActionStep.ScrollUnit?,
            modifiers: Set<Modifier>?,
            windows: [CGWindowID]?,
            hold: ActionStep.Milliseconds?,
            count: Int?,
            every: ActionStep.Milliseconds?,
            jitter: ActionStep.Milliseconds?,
            edge: Input.Edge?,
            from: InputRoute.Kind?,
        )
        case press(at: Int, action: String?, to: AttributeValue.Scalar?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
        case hold(modifiers: Set<Modifier>, hold: ActionStep.Milliseconds)
    }

    @CasePathable
    enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ref: Int)
        case point(Input.Sample)

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let ref = try value.decodeIfMatching(Int.self) {
                self = .element(ref: ref)
                return
            }
            let numbers: [Double] = try value.decode([Double].self)
            let sample: Input.Sample? =
                switch numbers.count {
                    case 2: Input.Sample(at: SIMD2(numbers[0], numbers[1]), pressure: nil, tilt: nil)
                    case 3: Input.Sample(at: SIMD2(numbers[0], numbers[1]), pressure: numbers[2], tilt: nil)
                    case 5: Input.Sample(at: SIMD2(numbers[0], numbers[1]), pressure: numbers[2], tilt: SIMD2(numbers[3], numbers[4]))
                    default: nil
                }
            guard let sample else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(numbers) is not a ref or [x, y, pressure?, tiltX?, tiltY?]")
            }
            self = .point(sample)
        }
    }

    enum TextRange: Decodable, Hashable, Sendable, CustomStringConvertible {
        case characters(Range<Int>)
        case text(String)

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try value.decodeIfMatching(String.self) {
                self = .text(text)
                return
            }
            let span: Control.TextRange = try value.decode(Control.TextRange.self)
            let end: (partialValue: Int, overflow: Bool) = span.location.addingReportingOverflow(span.length)
            guard !end.overflow, span.location >= 0, span.length >= 0 else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(span) is not text or {location, length} within \(Int.max)")
            }
            self = .characters(span.location..<end.partialValue)
        }

        var description: String {
            switch self {
                case .characters(let span): "\(span.lowerBound)+\(span.count)"
                case .text(let text): text.debugDescription
            }
        }
    }

    fileprivate enum Button: String, Decodable {
        case left
        case right
        case center = "middle"
        case hover = "none"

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

    package enum WindowMotion: Sendable {
        case immediate, animated
    }

    // --- [PLANNING_TYPES]

    enum Action: Sendable {
        case arrange(ref: Int, arrangement: WindowArrangement, motion: WindowMotion)
        case press(ref: Int, action: NSAccessibility.Action)
        case set(ref: Int, value: AttributeValue.Scalar)
        case select(ref: Int, range: TextRange)
        case replace(ref: Int, range: TextRange, text: String)
        case input(
            contact: Input.Contact,
            path: [PointerTarget],
            focus: Int?,
            hold: Duration,
            modifiers: Set<Modifier>,
            schedule: Input.Schedule,
            edges: Set<Input.Edge>,
            windows: [CGWindowID],
        )

        var ref: Int? {
            switch self {
                case .arrange(let ref, _, _), .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _): ref
                case .input(_, let path, let focus, _, _, _, _, _): focus ?? path.first?[case: \.element]
            }
        }
    }

    struct StepOutcome: Encodable, Equatable, Sendable {
        enum Proof: String, Encodable, Sendable {
            case accepted, change, value, scrollLimit, delivered, posted, unanswered, exit, unchanged
        }

        struct Attempt: Encodable, Equatable, Sendable {
            let route: InputRoute.Kind
            let failure: AutomationError
        }

        struct PopUp: Encodable, Equatable, Sendable {
            let window: CGWindowID
            let closed: Bool
        }

        struct Resolved: Encodable, Equatable, Sendable {
            enum Effect: String, Encodable, Sendable {
                case pressed, selected, focused
            }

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
            enum Change: String, Encodable, Sendable {
                case value, selection, title, expanded, focused, opened, closed, window, drawn
            }

            let ref: Int?
            let change: Change
        }

        private enum CodingKeys: String, CodingKey {
            case proof, route, tried, activation, popUps, scrolled, resolved, evidence, openedContainer, restored
        }

        let proof: Proof
        var frame: CGRect?
        var route: InputRoute?
        var tried: [Attempt] = []
        var activation: ApplicationSession.ActivationState?
        var popUps: [PopUp] = []
        var scrolled: Scrolled?
        var resolved: Resolved?
        var evidence: Evidence?
        var openedContainer: Int?
        var restored: AutomationError?
    }

    enum Scrolling {
        case writing, reading, reporting
    }

    enum ReadBack {
        case posting
        case change
        case value(attribute: NSAccessibility.Attribute, before: AttributeValue.Scalar?, after: AttributeValue.Scalar, masked: Bool = false)
        case position(before: [Double])

        init(contact: Input.Contact, edges: Set<Input.Edge>) {
            self =
                switch (contact, edges == ActionStep.everyEdge) {
                    case (.button, true), (.key, true), (.text, true), (.wheel, true): .change
                    case (.button, false), (.key, false), (.text, false), (.wheel, false), (.hover, _), (.modifiers, _): .posting
                }
        }
    }

    @CasePathable
    enum ExecutionPlan {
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

    private enum CodingKeys: String, CodingKey {
        case at, action, to, range, key, text, modifiers, pointer, path, button, by, unit, hold, count, every, jitter, edge, from, windows
    }

    fileprivate struct Milliseconds: RawRepresentable, Decodable {
        let rawValue: Double

        init?(rawValue: Double) {
            let longest: Double = Duration.seconds(120) / .milliseconds(1)
            guard (0...longest).contains(rawValue) else { return nil }
            self.rawValue = rawValue
        }

        var duration: Duration { .milliseconds(rawValue) }
    }

    private typealias Rule = (broken: Bool, key: CodingKeys, reason: Refusal.Reason)
    typealias Plan = (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])
    typealias Read = (element: Element, handles: [AXUIElement])
    typealias InputEnvironment = (
        layout: @Sendable (Character, Set<Modifier>) -> [Stroke]?,
        frame: @Sendable (SIMD2<Double>?) throws(AutomationError) -> Duration,
        doubleClick: Duration,
        keyRepeat: (delay: Duration, interval: Duration)?,
    )
    typealias Scroll = (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)
    typealias HitTarget = (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)

    // --- [PROPERTIES]

    let action: Action
    let from: InputRoute.Kind?

    package var description: String {
        switch action {
            case .arrange(let ref, _, _): return "arrange window at ref \(ref)"
            case .press(_, let action): return action.rawValue
            case .set(_, let value): return "set \(value)"
            case .select(_, let range): return "select \(range)"
            case .replace(_, let range, let text): return "replace \(range) with \(text.debugDescription)"
            case .input(let contact, let path, _, _, let modifiers, let schedule, let edges, _):
                let edge: Input.Edge? = edges.count == 1 ? edges.first : nil
                let pen: Bool = path.contains { target in target[case: \.point].map { sample in sample.pressure != nil || sample.tilt != nil } == true }
                let (gesture, times): (String, Int) =
                    switch (contact, edge, path.count > 1, pen, schedule.count) {
                        case (_, .some(let edge), _, _, _): ("\(contact) \(edge.rawValue)", schedule.count)
                        case (.button, .none, true, true, _): ("pen stroke", 1)
                        case (.button, .none, true, false, _): ("\(contact) drag", 1)
                        case (.button, .none, false, _, 2): ("\(contact) double click", 1)
                        case (.button, .none, false, _, let count): ("\(contact) click", count)
                        case (.hover, .none, _, _, _), (.wheel, .none, _, _, _), (.key, .none, _, _, _), (.text, .none, _, _, _), (.modifiers, .none, _, _, _):
                            ("\(contact)", schedule.count)
                    }
                let held: String? = modifiers.isEmpty ? nil : "+\(Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+"))"
                let start: String? = path.first?[case: \.point].map { sample in "\(path.count > 1 ? "from" : "at") \(sample)" }
                let end: String? = path.dropFirst().last?[case: \.point].map { sample in "to \(sample)" }
                return [gesture, held, start, end, times > 1 ? "x\(times)" : nil].compactMap(\.self).joined(separator: " ")
        }
    }

    // --- [INITIALIZATION]

    package init(arranging arrangement: WindowArrangement, at ref: Int, motion: WindowMotion = .immediate) {
        self.init(action: .arrange(ref: ref, arrangement: arrangement, motion: motion), from: .accessibility)
    }

    init(action: Action, from: InputRoute.Kind?) {
        self.action = action
        self.from = from
    }

    package init(from decoder: any Decoder) throws {
        let longest = Int(Duration.seconds(120) / .milliseconds(1))
        func pacing(
            hold rawHold: Milliseconds?,
            count rawCount: Int?,
            every rawEvery: Milliseconds?,
            jitter rawJitter: Milliseconds?,
            edge rawEdge: Input.Edge?,
        ) -> (hold: Duration, schedule: Input.Schedule, edges: Set<Input.Edge>, rules: [Rule]) {
            let hold: Duration = rawHold?.duration ?? .zero
            let schedule = Input.Schedule(count: rawCount ?? 1, every: rawEvery?.duration, jitter: rawJitter?.duration ?? .zero)
            let edges: Set<Input.Edge> = rawEdge.map { edge in [edge] } ?? Self.everyEdge
            let spacing: Duration = hold + schedule.jitter
            let run: Duration = (schedule.every ?? .zero) * min(max(schedule.count - 1, 0), longest) + hold
            let rows: [Rule] = [
                (!(1...longest).contains(schedule.count), .count, .outsidePressLimit(schedule.count, limit: longest)),
                (run > .seconds(120), .every, .pastReplyDeadline(run)),
                ((schedule.every ?? spacing) < spacing, .every, .underHoldAndJitter(schedule.every ?? spacing, spacing)),
                (schedule.every == nil && schedule.jitter > .zero, .jitter, .withoutInterval(schedule.jitter)),
            ]
            return (hold, schedule, edges, rows)
        }
        let rules: [Rule]
        switch try Decoded(from: decoder) {
            case .key(let key, let text, let at, let rawModifiers, let rawHold, let rawCount, let rawEvery, let rawJitter, let rawEdge, let rawFrom):
                let paced = pacing(hold: rawHold, count: rawCount, every: rawEvery, jitter: rawJitter, edge: rawEdge)
                let modifiers: Set<Modifier> = rawModifiers ?? []
                let keyLike: Bool = !modifiers.isDisjoint(with: [.command, .control]) || paced.hold > .zero || paced.edges != Self.everyEdge
                let contact: Input.Contact =
                    if let text {
                        if text.count == 1, keyLike, let single = text.first {
                            .key(Key.Special(character: single).map(Key.special) ?? .character(single))
                        } else {
                            .text(text)
                        }
                    } else if let key {
                        .key(key)
                    } else {
                        throw DecodingError.keyNotFound(CodingKeys.key, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "No value associated with key key"))
                    }
                action = .input(contact: contact, path: [], focus: at, hold: paced.hold, modifiers: modifiers, schedule: paced.schedule, edges: paced.edges, windows: [])
                from = rawFrom
                let textRules: [Rule] =
                    text.map { text in
                        let multi: Bool = text.count > 1
                        return [
                            (key != nil, .text, .keyAndText),
                            (text.isEmpty, .text, .emptyText),
                            (multi && !modifiers.isDisjoint(with: [.command, .control]), .modifiers, .textModifiers),
                            (multi && paced.edges != Self.everyEdge, .edge, .textEdge),
                            (multi && paced.hold > .zero, .hold, .textHold),
                        ]
                    } ?? []
                rules = paced.rules + textRules
            case .pointer(let head, let tail, let by, let button, let unit, let rawModifiers, let windows, let rawHold, let rawCount, let rawEvery, let rawJitter, let rawEdge, let rawFrom):
                let paced = pacing(hold: rawHold, count: rawCount, every: rawEvery, jitter: rawJitter, edge: rawEdge)
                let path: [PointerTarget] = [head] + (tail ?? [])
                let contact: Input.Contact = by.map { by in .wheel(by: by, unit: unit?.unit ?? .pixel) } ?? button?.contact ?? .button(.left)
                let plane = Double(Int32.max)
                let samples: [Input.Sample] = path.compactMap { target in target[case: \.point] }
                let pen: [Bool] = samples.map { sample in sample.pressure != nil || sample.tilt != nil }
                let reach: Double? = by.map { by in max(by.x.magnitude, by.y.magnitude).rounded() }
                let offPlane: Bool = samples.contains { sample in sample.at.x.magnitude > plane || sample.at.y.magnitude > plane }
                let unranged: Bool = samples.contains { sample in
                    !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0)
                }
                action = .input(
                    contact: contact,
                    path: path,
                    focus: nil,
                    hold: paced.hold,
                    modifiers: rawModifiers ?? [],
                    schedule: paced.schedule,
                    edges: paced.edges,
                    windows: windows ?? [],
                )
                from = rawFrom
                let placed: [Rule] = [
                    (path.count > 1 && (by != nil || paced.schedule.count > 1), .path, .pointsOnWheelOrRepeat(path.count)),
                    (offPlane, .pointer, .offPlane(Int32.max)),
                    (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, .outsideWheelRange(reach ?? 0)),
                    (pen.contains(true) && contact != .button(.left), .button, .penOffLeftButton),
                    (pen.contains(true) && (pen.contains(false) || samples.count < path.count), .path, .penOnSomePoints),
                    (unranged, .pointer, .penOutOfRange),
                ]
                rules = paced.rules + placed
            case .press(let ref, let rawAction, let value, let range, let rawFrom):
                let named: NSAccessibility.Action? = rawAction.map(NSAccessibility.Action.init(rawValue:))
                action =
                    switch (value, range) {
                        case (.some(.text(let text)), .some(let range)): .replace(ref: ref, range: range, text: text)
                        case (.some, .some):
                            throw DecodingError.dataCorrupted(
                                DecodingError.Context(codingPath: decoder.codingPath + [CodingKeys.to], debugDescription: "range replacement requires text")
                            )
                        case (.none, .some(let range)): .select(ref: ref, range: range)
                        case (.some(let value), .none): .set(ref: ref, value: value)
                        case (.none, .none): .press(ref: ref, action: named ?? .press)
                    }
                from = rawFrom
                rules = [(named == .raise, .action, .takesFocus(NSAccessibility.Action.raise.rawValue))]
            case .hold(let modifiers, let hold):
                action = .input(
                    contact: .modifiers,
                    path: [],
                    focus: nil,
                    hold: hold.duration,
                    modifiers: modifiers,
                    schedule: Self.once,
                    edges: Self.everyEdge,
                    windows: [],
                )
                from = nil
                rules = [(modifiers.isEmpty, .modifiers, .noModifier)]
        }
        let broken: [Rule] = rules.filter(\.broken)
        guard let refused = AggregateError(broken.map { rule in Refusal(subject: rule.key.stringValue, reason: rule.reason) }), let key = broken.first?.key else { return }
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath + [key], debugDescription: refused.localizedDescription, underlyingError: refused))
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

extension ActionStep {
    struct Refusal: ModuleError, Equatable {
        @CasePathable
        @ErrorReason
        enum Reason {
            case outsidePressLimit(Int, limit: Int)
            case pastReplyDeadline(Duration)
            case underHoldAndJitter(Duration, Duration)
            case withoutInterval(Duration)
            case pointsOnWheelOrRepeat(Int)
            case offPlane(Int32)
            case outsideWheelRange(Double)
            case penOffLeftButton
            case penOnSomePoints
            case penOutOfRange
            case takesFocus(String)
            case noModifier
            case keyAndText
            case emptyText
            case textModifiers
            case textEdge
            case textHold
        }

        let subject: String
        let reason: Reason
    }
}
