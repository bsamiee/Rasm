import AppKit
import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import CasePaths
import CasePathsCore
import Concurrency
import CoreGraphics
import Diagnostics
package import Encoding
import Files
import Host
import IOKit
import IOKit.hidsystem
import OrderedCollections
import Processes
import SPI.AppKit
import SPI.HIServices
import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let once = Input.Schedule(count: 1, every: nil, jitter: .zero)
private let everyEdge: Set<Input.Edge> = Set(Input.Edge.allCases)

// --- [MODELS] --------------------------------------------------------------------------

package struct ActionStep: TaggedDecoding, Hashable, Sendable, CustomStringConvertible {
    package enum Tag: String, Decodable, Sendable {
        case key, pointer, press, hold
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
            let bounds: [Int] = try value.decode([Int].self)
            let end: (partialValue: Int, overflow: Bool)? = bounds.count == 2 ? bounds[0].addingReportingOverflow(bounds[1]) : nil
            guard let end, !end.overflow, bounds.allSatisfy({ bound in bound >= 0 }) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(bounds) is not text or [location, length] within \(Int.max)")
            }
            self = .characters(bounds[0]..<end.partialValue)
        }

        var description: String {
            switch self {
                case .characters(let span): "\(span.lowerBound)+\(span.count)"
                case .text(let text): text.debugDescription
            }
        }
    }

    private enum Button: String, Decodable {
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

    private enum ScrollUnit: String, Decodable {
        case pixel, line

        var unit: CGScrollEventUnit {
            switch self {
                case .pixel: .pixel
                case .line: .line
            }
        }
    }

    enum Action: Hashable, Sendable {
        case press(ref: Int, action: NSAccessibility.Action)
        case set(ref: Int, value: AttributeValue.Scalar)
        case select(ref: Int, range: TextRange)
        case replace(ref: Int, range: TextRange, text: String)
        case input(contact: Input.Contact, path: [PointerTarget], focus: Int?, hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<Input.Edge>, windows: [CGWindowID])

        fileprivate var ref: Int? {
            switch self {
                case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _): ref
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
            let failure: ApplicationFailure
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
        var route: InputRoute?
        var tried: [Attempt] = []
        var activation: ApplicationSession.ActivationState?
        var popUps: [PopUp] = []
        var scrolled: Scrolled?
        var resolved: Resolved?
        var evidence: Evidence?
        var openedContainer: Int?
        var restored: ApplicationFailure?
    }

    fileprivate enum Scrolling {
        case writing
        case reading
        case reporting
    }

    fileprivate enum ReadBack {
        case posting
        case change
        case value(attribute: NSAccessibility.Attribute, before: AttributeValue.Scalar?, after: AttributeValue.Scalar, masked: Bool = false)
        case position(before: [Double])

        init(contact: Input.Contact, edges: Set<Input.Edge>) {
            self =
                switch (contact, edges == everyEdge) {
                    case (.button, true), (.key, true), (.text, true), (.wheel, true): .change
                    case (.button, false), (.key, false), (.text, false), (.wheel, false), (.hover, _), (.modifiers, _): .posting
                }
        }
    }

    @CasePathable
    fileprivate enum ExecutionPlan {
        case proven(StepOutcome.Proof)
        case answered(ReadBack)
        case posting(route: InputRoute, inputs: [Input], readBack: ReadBack)
        case opening(action: NSAccessibility.Action)
    }

    private enum CodingKeys: String, CodingKey {
        case at, action, to, range, key, text, modifiers, pointer, path, button, by, unit, hold, count, every, jitter, edge, from, windows
    }

    private struct Milliseconds: RawRepresentable, Decodable {
        let rawValue: Double

        init?(rawValue: Double) {
            let longest: Double = NSAppleEventDescriptor.replyDeadline / .milliseconds(1)
            guard (0...longest).contains(rawValue) else { return nil }
            self.rawValue = rawValue
        }

        var duration: Duration { .milliseconds(rawValue) }
    }

    private typealias Rule = (broken: Bool, key: CodingKeys, reason: Refusal.Reason)
    fileprivate typealias Plan = (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])
    fileprivate typealias Read = (element: Element, handles: [AXUIElement])
    fileprivate typealias InputEnvironment = (
        layout: @Sendable (Character, Set<Modifier>) -> [Stroke]?,
        frame: @Sendable (SIMD2<Double>?) throws(ApplicationFailure) -> Duration,
        doubleClick: Duration,
        keyRepeat: (delay: Duration, interval: Duration)?,
    )
    fileprivate typealias Scroll = (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)
    fileprivate typealias HitTarget = (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)

    let action: Action
    let from: InputRoute.Kind?

    package var description: String {
        switch action {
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
                        case (.hover, .none, _, _, _), (.wheel, .none, _, _, _), (.key, .none, _, _, _), (.text, .none, _, _, _), (.modifiers, .none, _, _, _): ("\(contact)", schedule.count)
                    }
                let held: String? = modifiers.isEmpty ? nil : "+\(Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+"))"
                let start: String? = path.first?[case: \.point].map { sample in "\(path.count > 1 ? "from" : "at") \(sample)" }
                let end: String? = path.dropFirst().last?[case: \.point].map { sample in "to \(sample)" }
                return [gesture, held, start, end, times > 1 ? "x\(times)" : nil].compactMap(\.self).joined(separator: " ")
        }
    }
}

extension ActionStep {
    package init(tag: Tag, from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let longest = Int(NSAppleEventDescriptor.replyDeadline / .milliseconds(1))
        let pacing = { () throws -> (hold: Duration, schedule: Input.Schedule, edges: Set<Input.Edge>, rules: [Rule]) in
            let hold: Duration = try fields.decodeIfPresent(Milliseconds.self, forKey: .hold)?.duration ?? .zero
            let schedule = try Input.Schedule(
                count: fields.decodeIfPresent(Int.self, forKey: .count) ?? 1,
                every: fields.decodeIfPresent(Milliseconds.self, forKey: .every)?.duration,
                jitter: fields.decodeIfPresent(Milliseconds.self, forKey: .jitter)?.duration ?? .zero,
            )
            let edges: Set<Input.Edge> = try fields.decodeIfPresent(Input.Edge.self, forKey: .edge).map { edge in [edge] } ?? everyEdge
            let spacing: Duration = hold + schedule.jitter
            let run: Duration = (schedule.every ?? .zero) * min(max(schedule.count - 1, 0), longest) + hold
            let rows: [Rule] = [
                (!(1...longest).contains(schedule.count), .count, .outsidePressLimit(schedule.count, limit: longest)),
                (run > NSAppleEventDescriptor.replyDeadline, .every, .pastReplyDeadline(run)),
                ((schedule.every ?? spacing) < spacing, .every, .underHoldAndJitter(schedule.every ?? spacing, spacing)),
                (schedule.every == nil && schedule.jitter > .zero, .jitter, .withoutInterval(schedule.jitter)),
            ]
            return (hold, schedule, edges, rows)
        }
        let rules: [Rule]
        switch tag {
            case .key:
                let paced = try pacing()
                let modifiers: Set<Modifier> = try fields.decodeIfPresent(Set<Modifier>.self, forKey: .modifiers) ?? []
                let text: String? = try fields.decodeIfPresent(String.self, forKey: .text)
                let key: Key? = try fields.decodeIfPresent(Key.self, forKey: .key)
                let keyLike: Bool = !modifiers.isDisjoint(with: [.command, .control]) || paced.hold > .zero || paced.edges != everyEdge
                let contact: Input.Contact =
                    if let text {
                        if text.count == 1, keyLike, let single = text.first {
                            .key(Key.Special(character: single).map(Key.special) ?? .character(single))
                        } else {
                            .text(text)
                        }
                    } else {
                        try .key(key ?? fields.decode(Key.self, forKey: .key))
                    }
                action = try .input(
                    contact: contact,
                    path: [],
                    focus: fields.decodeIfPresent(Int.self, forKey: .at),
                    hold: paced.hold,
                    modifiers: modifiers,
                    schedule: paced.schedule,
                    edges: paced.edges,
                    windows: [],
                )
                from = try fields.decodeIfPresent(InputRoute.Kind.self, forKey: .from)
                let textRules: [Rule] =
                    text.map { text in
                        let multi: Bool = text.count > 1
                        return [
                            (key != nil, .text, .keyAndText),
                            (text.isEmpty, .text, .emptyText),
                            (multi && !modifiers.isDisjoint(with: [.command, .control]), .modifiers, .textModifiers),
                            (multi && paced.edges != everyEdge, .edge, .textEdge),
                            (multi && paced.hold > .zero, .hold, .textHold),
                        ]
                    } ?? []
                rules = paced.rules + textRules
            case .pointer:
                let paced = try pacing()
                let path: [PointerTarget] = try [fields.decode(PointerTarget.self, forKey: .pointer)] + (fields.decodeIfPresent([PointerTarget].self, forKey: .path) ?? [])
                let (by, button, unit): (SIMD2<Double>?, Button?, ScrollUnit?) = try (
                    fields.decodeIfPresent(SIMD2<Double>.self, forKey: .by), fields.decodeIfPresent(Button.self, forKey: .button), fields.decodeIfPresent(ScrollUnit.self, forKey: .unit),
                )
                let contact: Input.Contact = by.map { by in .wheel(by: by, unit: unit?.unit ?? .pixel) } ?? button?.contact ?? .button(.left)
                let plane = Double(Int32.max)
                let samples: [Input.Sample] = path.compactMap { target in target[case: \.point] }
                let pen: [Bool] = samples.map { sample in sample.pressure != nil || sample.tilt != nil }
                let reach: Double? = by.map { by in max(by.x.magnitude, by.y.magnitude).rounded() }
                let offPlane: Bool = samples.contains { sample in sample.at.x.magnitude > plane || sample.at.y.magnitude > plane }
                let unranged: Bool = samples.contains { sample in
                    !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0)
                }
                action = try .input(
                    contact: contact,
                    path: path,
                    focus: nil,
                    hold: paced.hold,
                    modifiers: fields.decodeIfPresent(Set<Modifier>.self, forKey: .modifiers) ?? [],
                    schedule: paced.schedule,
                    edges: paced.edges,
                    windows: fields.decodeIfPresent([CGWindowID].self, forKey: .windows) ?? [],
                )
                from = try fields.decodeIfPresent(InputRoute.Kind.self, forKey: .from)
                let placed: [Rule] = [
                    (path.count > 1 && (by != nil || paced.schedule.count > 1), .path, .pointsOnWheelOrRepeat(path.count)),
                    (offPlane, .pointer, .offPlane(Int32.max)),
                    (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, .outsideWheelRange(reach ?? 0)),
                    (pen.contains(true) && contact != .button(.left), .button, .penOffLeftButton),
                    (pen.contains(true) && (pen.contains(false) || samples.count < path.count), .path, .penOnSomePoints),
                    (unranged, .pointer, .penOutOfRange),
                ]
                rules = paced.rules + placed
            case .press:
                let ref: Int = try fields.decode(Int.self, forKey: .at)
                let named: NSAccessibility.Action? = try fields.decodeIfPresent(String.self, forKey: .action).map(NSAccessibility.Action.init(rawValue:))
                let (value, range): (AttributeValue.Scalar?, TextRange?) = try (
                    fields.decodeIfPresent(AttributeValue.Scalar.self, forKey: .to), fields.decodeIfPresent(TextRange.self, forKey: .range),
                )
                action =
                    switch (value, range) {
                        case (.some(.text(let text)), .some(let range)): .replace(ref: ref, range: range, text: text)
                        case (.some, .some): throw DecodingError.dataCorruptedError(forKey: .to, in: fields, debugDescription: "range replacement requires text")
                        case (.none, .some(let range)): .select(ref: ref, range: range)
                        case (.some(let value), .none): .set(ref: ref, value: value)
                        case (.none, .none): .press(ref: ref, action: named ?? .press)
                    }
                from = try fields.decodeIfPresent(InputRoute.Kind.self, forKey: .from)
                rules = [(named == .raise, .action, .takesFocus(NSAccessibility.Action.raise.rawValue))]
            case .hold:
                let modifiers: Set<Modifier> = try fields.decode(Set<Modifier>.self, forKey: .modifiers)
                action = try .input(
                    contact: .modifiers,
                    path: [],
                    focus: nil,
                    hold: fields.decode(Milliseconds.self, forKey: .hold).duration,
                    modifiers: modifiers,
                    schedule: once,
                    edges: everyEdge,
                    windows: [],
                )
                from = nil
                rules = [(modifiers.isEmpty, .modifiers, .noModifier)]
        }
        let broken: [Rule] = rules.filter(\.broken)
        guard let refused = AggregateError(broken.map { rule in Refusal(subject: rule.key.stringValue, reason: rule.reason) }), let key = broken.first?.key else { return }
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: fields.codingPath + [key], debugDescription: refused.localizedDescription, underlyingError: refused))
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

extension ActionStep {
    struct Refusal: ModuleError, Equatable {
        @CasePathable
        enum Reason: Equatable, Sendable {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [TARGETING]

    fileprivate static func window(holding sample: Input.Sample, of process: pid_t, among numbers: [CGWindowID] = []) throws(ApplicationFailure) -> HitTarget? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let hit = { (root: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in
            var found: AXUIElement?
            let answer: AXError = unsafe AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
            return switch answer {
                case .success: found
                case .noValue, .notImplemented: nil
                case let error: throw root.failure(error, reading: "element at \(sample)")
            }
        }
        let within = { (element: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in
            try element.actualProcess.flatMap { (serving: pid_t) throws(ApplicationFailure) -> AXUIElement? in try hit(AXUIElementCreateApplication(serving)) }
        }
        let first: AXUIElement? = try hit(AXUIElementCreateApplication(process))
        let entered: AXUIElement? = try first.flatMap { (first: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in try first.actualProcess == process ? nil : within(first) }
        var under: AXUIElement? = entered ?? first
        var host: AXUIElement? = entered ?? first
        while let held = host {
            let served: [AXUIElement] = try held.elements(.children).filter { child in child.actualProcess != held.actualProcess }
            var deeper: AXUIElement?
            for child in served where try child.frame?.contains(point) == true {
                deeper = try within(child)
                break
            }
            under = deeper ?? under
            host = deeper.flatMap { deeper in deeper.actualProcess == held.actualProcess ? nil : deeper }
        }
        let drawing: CGWindowID? = try under?.drawingWindow
        let presenting: CGWindowID? = try first?.window
        let described: InstanceState.Window? = try drawing.flatMap { (drawing: CGWindowID) throws(ApplicationFailure) -> InstanceState.Window? in
            try InstanceState.Window.all(.optionIncludingWindow, relativeTo: drawing).first
        }
        let candidates: [CGWindowID?] = try [drawing, under?.window, presenting]
        let named: Bool = numbers.isEmpty || candidates.contains { window in window.map(numbers.contains) == true }
        let frame: CGRect? = try under?.frame
        if let drawing, let described, named { return (drawing, described.owner, under, presenting, frame) }
        let own: CGWindowID? = try InstanceState.Window.all(.optionOnScreenOnly, of: process).first { row in
            (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point)
        }?.number
        if let own { return (own, process, under, own, frame) }
        for bar in try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)) where bar.owner != process && bar.frame.contains(point) {
            if try hit(AXUIElementCreateApplication(bar.owner))?.actualProcess == process { return (bar.number, bar.owner, nil, nil, nil) }
        }
        return nil
    }

    // --- [PLANNING]

    fileprivate func plan(on element: AXUIElement?, presented: Bool) throws(ApplicationFailure) -> Plan {
        guard let element else { throw ApplicationFailure(subject: action.ref.map { ref in "ref \(ref)" } ?? description, reason: .notOpen(nearest: [])) }
        let accessible: Bool = from.map { kind in kind == .accessibility } ?? true
        var read = try element.element()
        if read.element.window == nil { read.element.window = try element.window }
        let secure: Bool =
            switch action {
                case .press: false
                case .set, .select, .replace, .input: try read.element.subrole == .secureTextField ? !element.settable(.value) : false
            }
        guard !secure else { throw ApplicationFailure(subject: element.name, reason: .secureField) }
        let point: CGPoint? = read.element.activation ?? read.element.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
        let sample: Input.Sample? = point.map { point in Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil) }
        let answering: pid_t? = element.process
        let drawn: HitTarget? =
            try read.element.window == nil
            ? answering.flatMap { process throws(ApplicationFailure) in
                try sample.flatMap { sample throws(ApplicationFailure) in try Self.window(holding: sample, of: process) }
            } : nil
        let hosted: Bool = drawn.map { drawn in drawn.owner != answering } == true
        read.element.window = read.element.window ?? drawn?.number
        let drawing: CGWindowID? = if let drawn { drawn.number } else { try element.drawingWindow }
        let click: Result<ExecutionPlan, ApplicationFailure> =
            switch (sample, drawing) {
                case (.some(let sample), .some(let number)):
                    .success(
                        .posting(
                            route: .window(number: number),
                            inputs: [Input(contact: .button(.left), path: [sample], hold: .zero, modifiers: [], schedule: once, edges: everyEdge)],
                            readBack: .change,
                        )
                    )
                case (.some(let sample), .none): .failure(ApplicationFailure(subject: "window at \(sample)", reason: .absent))
                case (.none, _): .failure(ApplicationFailure(subject: "position of \(element.name)", reason: .absent))
            }
        let unpressable: Bool =
            switch action {
                case .press(_, NSAccessibility.Action.press): accessible && !read.element.actions.contains(.press) && read.element.role != .row
                case .press, .set, .select, .replace, .input: false
            }
        let pressable: [AXUIElement] = try (unpressable ? element.elements(.children) : []).filter { (child: AXUIElement) throws(ApplicationFailure) -> Bool in
            let offered: (answer: AXError, actions: [NSAccessibility.Action]) = child.actions()
            return try child.answered(offered.answer, offered.actions, reading: "actions")?.contains(.press) == true
        }
        switch (action, read.element.values[.enabled]?.bool) {
            case (.press, false), (.set, false), (.select, false), (.replace, false): throw ApplicationFailure(subject: element.name, reason: .disabled)
            case (.press, _) where presented: return (read.element.window, .proven(.change), [])
            case (.press, _) where pressable.count == 1:
                let inner: Plan = try plan(on: pressable[0], presented: presented)
                guard case .opening(let opening) = inner.plan else { return inner }
                let answer = try ApplicationSession.press(pressable[0], action: opening)
                guard answer == .success else { throw ApplicationFailure(answer, subject: opening.rawValue, process: pressable[0].process, call: .action) }
                return (inner.window ?? read.element.window, .answered(.change), [])
            case (.press, _) where pressable.count > 1:
                throw ApplicationFailure(subject: element.name, reason: .unmatched(Unmatched(subject: "item", query: nil, candidates: pressable.map(\.name))))
            case (.press(_, NSAccessibility.Action.press), _) where hosted: return try (read.element.window, click.get(), [])
            case (.press(_, let action), _)
            where action == .showMenu || accessible && action == .press && read.element.actions.contains(action) && read.element.opensPopup:
                return (read.element.window, .opening(action: action), [])
            case (.press(_, NSAccessibility.Action.press), _) where accessible && read.element.role == .row && !read.element.actions.contains(.press):
                return try select(element, read: read, click: click)
            case (.press(_, let action), _) where accessible || action != .press:
                let named: NSAccessibility.Action? =
                    read.element.actions.contains(action) ? action : read.element.descriptions.first { _, text in text == action.rawValue }?.key
                let answer: AXError = named.map { named in AXUIElementPerformAction(element, named.rawValue as CFString) } ?? .actionUnsupported
                let refusal = ApplicationFailure(answer, subject: action.rawValue, process: answering, call: .action)
                switch (answer, action == .press, click) {
                    case (.success, _, _): return (read.element.window, .proven(.accepted), [])
                    case (.actionUnsupported, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (.actionUnsupported, _, _):
                        let taken: [String] = read.element.actions.filter { held in held != named }.map(\.rawValue)
                        throw ApplicationFailure(subject: element.name, reason: .unmatched(Unmatched(subject: "action", query: action.rawValue, candidates: taken)))
                    case (.failure, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (_, _, _): throw refusal
                }
            case (.press, _): return try (read.element.window, click.get(), [])
            case (.set(_, .rect(let frame)), _):
                guard let position = AXValue.encode(frame.origin), let extent = AXValue.encode(frame.size) else {
                    throw ApplicationFailure(subject: "frame value", reason: .refused)
                }
                let assisted: Bool = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
                let enhanced: AXUIElement? =
                    try assisted
                    ? nil
                    : element.process.map(AXUIElementCreateApplication).flatMap { (application: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in
                        try application.value(.enhancedUserInterface)?.bool == true ? application : nil
                    }
                if let enhanced { AXUIElementSetAttributeValue(enhanced, NSAccessibility.Attribute.enhancedUserInterface.rawValue as CFString, false as NSNumber) }
                let writes: [(attribute: NSAccessibility.Attribute, value: AXValue)] = [(.size, extent), (.position, position), (.size, extent)]
                let answer: AXError? = writes.map { attribute, value in AXUIElementSetAttributeValue(element, attribute.rawValue as CFString, value) }.first { answer in answer != .success }
                if let enhanced { AXUIElementSetAttributeValue(enhanced, NSAccessibility.Attribute.enhancedUserInterface.rawValue as CFString, true as NSNumber) }
                if let enhanced, try enhanced.value(.enhancedUserInterface)?.bool != true {
                    throw ApplicationFailure(subject: "\(NSAccessibility.Attribute.enhancedUserInterface.rawValue) of \(enhanced.name)", reason: .readBack(.bool(false)))
                }
                let after: CGRect? = try element.value(.position)?.point.flatMap { origin throws(ApplicationFailure) in
                    try element.value(.size)?.size.map { size in CGRect(origin: origin, size: size) }
                }
                switch (answer, after == frame) {
                    case (.none, true): return (read.element.window, .proven(.value), [])
                    case (.none, false): throw ApplicationFailure(subject: "frame of \(element.name)", reason: .readBack(after.map(AttributeValue.Scalar.rect)))
                    case (.some(let answer), _): throw ApplicationFailure(answer, subject: "moving \(element.name)", process: element.process, call: .action)
                }
            case (.set(let ref, let value), _): return try assign(value, to: element, at: ref, read: read, click: click, presented: presented, accessible: accessible)
            case (.select(_, let range), _): return try select(range, in: element, read: read, replacing: nil)
            case (.replace(_, let range, let text), _): return try select(range, in: element, read: read, replacing: text)
            case (.input(let contact, _, _, let hold, let modifiers, let schedule, let edges, _), _):
                let typed = Input(contact: contact, path: [], hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
                return try aim([typed], at: element, read: read, click: click, accessible: accessible, readBack: ReadBack(contact: contact, edges: edges))
        }
    }

    private func select(_ row: AXUIElement, read: Read, click: Result<ExecutionPlan, ApplicationFailure>) throws(ApplicationFailure) -> Plan {
        let selecting: [NSAccessibility.Attribute] = [.selectedRows, .selectedChildren, .selectedCells]
        var owner: (element: AXUIElement, listed: [NSAccessibility.Attribute])?
        for link in row.ancestors.dropFirst() {
            let ancestor: AXUIElement = try link.get()
            var listing: CFArray?
            let answer: AXError = unsafe AXUIElementCopyAttributeNames(ancestor, &listing)
            guard answer == .success else { throw ancestor.failure(answer, reading: "attributes") }
            let names: Set<NSAccessibility.Attribute> = Set(((listing as? [String]) ?? []).map(NSAccessibility.Attribute.init(rawValue:)))
            let listed: [NSAccessibility.Attribute] = selecting.filter(names.contains)
            owner = listed.isEmpty ? nil : (ancestor, listed)
            if owner != nil { break }
        }
        let settable: [NSAccessibility.Attribute] =
            try owner.map { owner throws(ApplicationFailure) in try owner.listed.filter { attribute throws(ApplicationFailure) in try owner.element.settable(attribute) } } ?? []
        let chosen: (element: AXUIElement, attribute: NSAccessibility.Attribute)? = owner.flatMap { owner in settable.first.map { attribute in (element: owner.element, attribute: attribute) } }
        let answer: AXError? = chosen.map { chosen in AXUIElementSetAttributeValue(chosen.element, chosen.attribute.rawValue as CFString, [row] as CFArray) }
        let selected: Bool = try chosen.map { chosen throws(ApplicationFailure) in try chosen.element.elements(chosen.attribute).contains { held in CFEqual(held, row) } } ?? false
        guard !(answer == .success && selected) else { return (read.element.window, .proven(.value), []) }
        let subject = "selection of \(row.name)"
        let refusal: ApplicationFailure =
            switch (owner, answer) {
                case (.none, _): ApplicationFailure(subject: subject, reason: .unmatched(Unmatched(subject: "list", query: nil, candidates: selecting.map(\.rawValue))))
                case (.some, .none): ApplicationFailure(subject: subject, reason: .refused)
                case (.some, .success): ApplicationFailure(subject: subject, reason: .readBack(nil))
                case (.some(let owner), .some(let answer)): ApplicationFailure(answer, subject: subject, process: owner.element.process, call: .action)
            }
        return try (read.element.window, click.get(), [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
    }

    private func select(_ range: TextRange, in element: AXUIElement, read: Read, replacing text: String?) throws(ApplicationFailure) -> Plan {
        let parameterized: Set<NSAccessibility.ParameterizedAttribute> = try element.parameterizedAttributes()
        let unmatched = ApplicationFailure(subject: "text of \(element.name)", reason: .unmatched(Unmatched(subject: "text", query: "\(range)", candidates: [])))
        if case .text(let sought) = range, parameterized.contains(.selectTextWithCriteria) {
            let replacing: [String: Any] = text.map { text in [kAXSelectTextActivity: kAXSelectTextActivityFindAndReplace, kAXSelectTextReplacementString: text] } ?? [:]
            let criteria: [String: Any] = replacing.merging([kAXSelectTextSearchStrings: [sought]]) { first, _ in first }
            let chosen: String? = try element.parameterized(.selectTextWithCriteria, criteria as CFDictionary) as? String
            guard let chosen, !chosen.isEmpty else { throw unmatched }
            let shown: String? = try element.value(.selectedText)?.text
            guard shown == chosen else { throw ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(shown.map(AttributeValue.Scalar.text))) }
            return (read.element.window, .proven(.value), [])
        }
        let value: String = read.element.text(.value) ?? ""
        let span: NSRange? =
            switch range {
                case .characters(let span): span.upperBound <= value.utf16.count ? NSRange(span) : nil
                case .text(let sought): value.range(of: sought).map { found in NSRange(found, in: value) }
            }
        guard let span else { throw unmatched }
        guard let boxed = AXValue.encode(CFRange(location: span.location, length: span.length)) else {
            throw ApplicationFailure(subject: "selection range", reason: .refused)
        }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(ApplicationFailure) -> AXError in
                try window.settable(.main) ? AXUIElementSetAttributeValue(window, NSAccessibility.Attribute.main.rawValue as CFString, true as NSNumber) : .success
            } ?? .success
        let marked: Bool = parameterized.contains(.textMarkerRangeForUIElement)
        let ranged: Bool = try element.settable(.selectedTextRange)
        let whole: CFTypeRef? = try marked && !ranged ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
        let start: AXTextMarker? = whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker)
        let index = { (marker: AXTextMarker) throws(ApplicationFailure) -> Int? in
            (try element.parameterized(.indexForTextMarker, marker) as? NSNumber).map(\.intValue).flatMap { (index: Int) -> Int? in index == NSNotFound ? nil : index }
        }
        let base: Int? = try start.flatMap(index)
        let offsets: [Int] = base.map { base in [base + span.location, base + span.location + span.length] } ?? []
        let markers: [AXTextMarker] = try offsets.map { index throws(ApplicationFailure) in try element.parameterized(.textMarkerForIndex, index as NSNumber) }.compactMap { raw in
            raw.flatMap(AXTextMarker.decode)
        }
        let marking: AXTextMarkerRange? = markers.count == 2 ? AXTextMarkerRangeCreate(nil, markers[0], markers[1]) : nil
        let remote: Bool = try element.isRemoteWebContent
        let focused: AXError =
            main != .success || read.element.values[.focused]?.bool == true || remote
            ? main : AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.focused.rawValue as CFString, true as NSNumber)
        let selected: AXError =
            switch (focused, marking) {
                case (.success, .some(let marking)): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextMarkerRange.rawValue as CFString, marking)
                case (.success, .none): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextRange.rawValue as CFString, boxed)
                case (let refused, _): refused
            }
        let reread: (answer: AXError, value: CFTypeRef?) = marking == nil ? (.noValue, nil) : element.rawAttribute(.selectedTextMarkerRange)
        guard [.success, .noValue, .attributeUnsupported].contains(reread.answer) else {
            throw element.failure(reread.answer, reading: NSAccessibility.Attribute.selectedTextMarkerRange.rawValue)
        }
        let selection: AXTextMarkerRange? = reread.value.flatMap(AXTextMarkerRange.decode)
        let ends: [AXTextMarker] = selection.map { selection in [AXTextMarkerRangeCopyStartMarker(selection), AXTextMarkerRangeCopyEndMarker(selection)] } ?? []
        let indexes: [Int] = try ends.map(index).compactMap(\.self)
        let shown: (location: Int, length: Int)? =
            switch (marking, base, indexes.count) {
                case (.some, .some(let origin), 2): (indexes[0] - origin, indexes[1] - indexes[0])
                case (.some, _, _): nil
                case (.none, _, _): try element.value(.selectedTextRange)?.range
            }
        let stated: (location: Int, length: Int)? = read.element.values[.selectedTextRange]?.range
        let held: AttributeValue.Scalar? = read.element.values[.selectedText]?.scalar
        let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
        let settled: Bool = shown.map { (shown: (location: Int, length: Int)) -> Bool in shown == (span.location, span.length) } == true
        let unmoved: Bool = shown.flatMap { (shown: (location: Int, length: Int)) -> Bool? in stated.map { (stated: (location: Int, length: Int)) -> Bool in shown == stated } } == true
        switch (selected, settled, unmoved) {
            case (.success, true, _), (.success, false, true): break
            case (.success, false, false): throw ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(try element.value(.selectedText)?.scalar))
            case (let refused, _, _): throw ApplicationFailure(refused, subject: "selection of \(element.name)", process: element.process, call: .action)
        }
        let pending: ReadBack = held == chosen || span.length == 0 ? .change : .value(attribute: .selectedText, before: held, after: chosen)
        guard let text else { return (read.element.window, settled ? .proven(.value) : .answered(pending), []) }
        let expected: String = (value as NSString).replacingCharacters(in: span, with: text)
        let inputs: [Input] =
            text.isEmpty
            ? Self.typing([(Key.special(.delete), [])])
            : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: once, edges: everyEdge)]
        let keyed: ExecutionPlan = .posting(
            route: .process(receiver: element.actualProcess),
            inputs: inputs,
            readBack: .value(attribute: .value, before: .text(value), after: .text(expected), masked: read.element.subrole == .secureTextField),
        )
        guard settled, try window?.value(.document)?.text == nil else {
            let skipped: ApplicationFailure =
                settled ? ApplicationFailure(subject: "document undo", reason: .refused) : ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(held))
            return (read.element.window, keyed, [StepOutcome.Attempt(route: .accessibility, failure: skipped)])
        }
        let written: AXError = AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedText.rawValue as CFString, text as CFString)
        let after: String = try element.value(.value)?.text ?? ""
        guard written != .success || after != expected else { return (read.element.window, .proven(.value), []) }
        let attempt = StepOutcome.Attempt(
            route: .accessibility,
            failure: written == .success
                ? ApplicationFailure(subject: "text of \(element.name)", reason: .readBack(.text(after)))
                : ApplicationFailure(written, subject: "replacing text of \(element.name)", process: element.process, call: .action),
        )
        return (read.element.window, keyed, [attempt])
    }

    private static func typing(_ keys: [(key: Key, modifiers: Set<Modifier>)]) -> [Input] {
        keys.map { key, modifiers in Input(contact: .key(key), path: [], hold: .zero, modifiers: modifiers, schedule: once, edges: everyEdge) }
    }

    private func assign(
        _ target: AttributeValue.Scalar,
        to element: AXUIElement,
        at ref: Int,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        presented: Bool,
        accessible: Bool,
    ) throws(ApplicationFailure) -> Plan {
        let attribute: NSAccessibility.Attribute = read.element.role == .row ? .selected : .value
        let masked: Bool = read.element.subrole == .secureTextField
        let current = { () throws(ApplicationFailure) -> AttributeValue.Scalar? in try element.value(attribute)?.scalar }
        let shown: AttributeValue.Scalar? = read.element.values[attribute]?.scalar
        let settable: Bool = try accessible ? element.settable(attribute) : false
        let menus: [AXUIElement] = try !accessible || settable || target.text == nil ? [] : element.menus()
        let opening: NSAccessibility.Action? =
            switch (read.element.actions.contains(.showMenu), read.element.role ?? .unknown) {
                case (true, _): .showMenu
                case (false, .popUpButton), (false, .comboBox), (false, .menuButton): .press
                case (false, _): nil
            }
        let stepping: Double? = accessible && read.element.actions.contains(.increment) && read.element.actions.contains(.decrement) ? target.number : nil
        let typed = { (tried: [StepOutcome.Attempt]) throws(ApplicationFailure) -> Plan in
            let text = target.text ?? ""
            let body: [Input] =
                text.isEmpty
                ? Self.typing([(Key.special(.delete), [])])
                : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: once, edges: everyEdge)]
            let entry: [Input] = Self.typing([(Key.character("a"), [.command])]) + body + Self.typing([(Key.special(.return), [])])
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: target, masked: masked)
            return try aim(entry, at: element, read: read, click: click, accessible: accessible, readBack: readBack, tried: tried)
        }
        let date: Date? =
            if case .date? = shown, let text = target.text {
                try Result { () throws -> Date in try Date(text, strategy: .iso8601) }
                    .mapError { (error: any Error) -> ApplicationFailure in ApplicationFailure(subject: "ISO 8601 date", reason: .foundation(error as NSError)) }
                    .get()
            } else {
                nil
            }
        let value: AttributeValue.Scalar =
            switch (shown, target.number, target.text.flatMap(Bool.init), date) {
                case (.bool, _, .some(let flag), _): .bool(flag)
                case (.number, .some(let number), _, _): .number(number)
                case (.date, _, _, .some(let date)): .date(date)
                case (_, _, _, _): target
            }
        let step: Double? = read.element.values[.valueIncrement]?.number.flatMap { step in step > 0 ? step : nil }
        let allowed: [AttributeValue.Scalar] = read.element.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
        guard allowed.isEmpty || allowed.contains(where: { option in option.states(value) }) else {
            throw ApplicationFailure(subject: "value of \(element.name)", reason: .unmatched(Unmatched(subject: "value", query: value.description, candidates: allowed.map(\.description))))
        }
        let toggled = { (tried: [StepOutcome.Attempt]) throws(ApplicationFailure) -> Plan in
            let pressed: Plan = try ActionStep(action: .press(ref: ref, action: .press), from: from).plan(on: element, presented: presented)
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: value)
            let plan: ExecutionPlan =
                switch pressed.plan {
                    case .posting(let route, let inputs, _): .posting(route: route, inputs: inputs, readBack: readBack)
                    case .proven, .answered: .answered(readBack)
                    case .opening: throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(shown))
                }
            return (pressed.window, plan, tried + pressed.tried)
        }
        if case .bool = value, shown?.states(value) == true { return (read.element.window, .proven(.unchanged), []) }
        switch (settable, target.text, accessible && (!menus.isEmpty || opening != nil), stepping) {
            case (true, _, _, _):
                guard let boxed = value.accessibility else { throw ApplicationFailure(subject: "value \(value)", reason: .refused) }
                let answer = AXUIElementSetAttributeValue(element, attribute.rawValue as CFString, boxed as CFTypeRef)
                let after: AttributeValue.Scalar? = try answer == .success ? current() : nil
                let attempt = StepOutcome.Attempt(
                    route: .accessibility,
                    failure: answer == .success
                        ? ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after))
                        : ApplicationFailure(answer, subject: "value of \(element.name)", process: element.process, call: .action),
                )
                switch (answer, after?.states(value, within: step, masked: masked) == true, target.text, value) {
                    case (.success, true, _, _): return (read.element.window, .proven(.value), [])
                    case (_, false, .some, _): return try typed([attempt])
                    case (_, false, .none, .bool): return try toggled([attempt])
                    case (.success, false, .none, _): throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after))
                    case (_, _, _, _): throw ApplicationFailure(answer, subject: "value of \(element.name)", process: element.process, call: .action)
                }
            case (false, .some(let item), true, _): return try choose(item, on: element, listing: menus, opening: opening, read: read, click: click, presented: presented)
            case (false, _, _, .some(let goal)):
                var held: Double? = shown?.number
                var answer: AXError = .success
                while let reached = held, reached != goal, answer == .success {
                    answer = AXUIElementPerformAction(element, (reached < goal ? NSAccessibility.Action.increment : .decrement).rawValue as CFString)
                    let next = try answer == .success ? current()?.number ?? reached : reached
                    held = answer != .success || abs(goal - next) < abs(goal - reached) ? next : nil
                }
                guard answer == .success else { throw ApplicationFailure(answer, subject: "stepping \(element.name)", process: element.process, call: .action) }
                let after: AttributeValue.Scalar? = try current()
                guard after?.states(.number(goal), within: step) == true else { throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after)) }
                return (read.element.window, .proven(.value), [])
            case (false, .some, _, .none): return try typed([])
            case (false, .none, _, .none):
                guard case .bool = value else { throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(shown)) }
                return try toggled([])
        }
    }

    private func choose(
        _ item: String,
        on element: AXUIElement,
        listing menus: [AXUIElement],
        opening action: NSAccessibility.Action?,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        presented: Bool,
    ) throws(ApplicationFailure) -> Plan {
        let labeled = { (entries: [AXUIElement]) throws(ApplicationFailure) -> [(element: AXUIElement, label: String?)] in
            try entries.map { entry throws(ApplicationFailure) in
                var handles: [AXUIElement] = []
                let read = entry.attributes([.title, .description, .titleUIElement, .value]) { handle in
                    handles.append(handle)
                    return handles.count - 1
                }
                guard read.answer == .success else { throw entry.failure(read.answer, reading: "attributes") }
                let titled: String? = [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first { text in !text.isEmpty }
                let captioned: String? = try titled == nil ? read.values[.titleUIElement]?.element.map { id in handles[id] }?.value(.value)?.text : nil
                return (entry, titled ?? captioned ?? read.values[.value]?.text)
            }
        }
        let items = { (menus: [AXUIElement]) throws(ApplicationFailure) -> [(element: AXUIElement, label: String?)] in
            let entries: [AXUIElement] = Array(try menus.map { menu throws(ApplicationFailure) -> [AXUIElement] in try menu.elements(.children) }.joined())
            return try labeled(entries)
        }
        let unmatched = { (cancelling: [AXUIElement], candidates: [String]) -> ApplicationFailure in
            let cancelled: (menu: AXUIElement, answer: AXError)? = cancelling.map { menu in
                (menu, AXUIElementPerformAction(menu, NSAccessibility.Action.cancel.rawValue as CFString))
            }.first { held in held.answer != .success }
            return cancelled.map { held in
                ApplicationFailure(held.answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(held.menu.name)", process: held.menu.process, call: .action)
            } ?? ApplicationFailure(subject: "items of \(element.name)", reason: .unmatched(Unmatched(subject: "item", query: item, candidates: candidates)))
        }
        let before: AttributeValue.Scalar? = read.element.values[.value]?.scalar
        let listed = try items(menus)
        let opening: NSAccessibility.Action? = listed.isEmpty && !presented ? action : nil
        if let opening, opening == .showMenu || read.element.opensPopup {
            return (read.element.window, .opening(action: opening), [])
        }
        if let opening { try ApplicationSession.press(element, action: opening) }
        let opened = try opening == nil ? menus : element.menus()
        let shown = try opening == nil ? listed : items(opened)
        let match: AXUIElement? = shown.first { entry in entry.label == item }?.element
        if match == nil, !shown.isEmpty { throw unmatched(opening == nil ? [] : opened, shown.compactMap(\.label)) }
        if let match {
            let answer: AXError = AXUIElementPerformAction(match, NSAccessibility.Action.press.rawValue as CFString)
            guard answer == .success else { throw ApplicationFailure(answer, subject: "press of \(match.name)", process: match.process, call: .action) }
            let chosen: ExecutionPlan = read.element.role == .menuButton ? .proven(.accepted) : .answered(.value(attribute: .value, before: before, after: .text(item)))
            return (read.element.window, chosen, [])
        }
        let state = try element.element()
        let owned = try labeled((state.element.values[.children]?.elements ?? []).map { id in state.handles[id] }).filter { entry in entry.label != nil }
        let selected: [AXUIElement] = (state.element.values[.selectedChildren]?.elements ?? []).map { id in state.handles[id] }
        let from = owned.firstIndex { entry in selected.contains { chosen in CFEqual(chosen, entry.element) } } ?? owned.firstIndex { entry in entry.label == state.element.text(.value) }
        guard let goal = owned.firstIndex(where: { entry in entry.label == item }), let from else { throw unmatched(opening == nil ? [] : [element], owned.compactMap(\.label)) }
        let arrow: (key: Key, modifiers: Set<Modifier>) = (Key.special(goal > from ? .down : .up), Set<Modifier>())
        let moving: [(key: Key, modifiers: Set<Modifier>)] = Array(repeating: arrow, count: abs(goal - from)) + [(Key.special(.return), Set<Modifier>())]
        let readBack: ReadBack = .value(attribute: .value, before: state.element.values[.value]?.scalar, after: .text(item))
        return try aim(Self.typing(moving), at: element, read: read, click: click, accessible: true, readBack: readBack)
    }

    private func aim(
        _ typed: [Input],
        at element: AXUIElement,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        accessible: Bool,
        readBack: ReadBack,
        tried: [StepOutcome.Attempt] = [],
    ) throws(ApplicationFailure) -> Plan {
        let keyed: ExecutionPlan = .posting(route: .process(receiver: element.actualProcess), inputs: typed, readBack: readBack)
        guard read.element.values[.focused]?.bool != true else { return (read.element.window, keyed, tried) }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(ApplicationFailure) -> AXError in
                try (accessible ? window.settable(.main) : false) ? AXUIElementSetAttributeValue(window, NSAccessibility.Attribute.main.rawValue as CFString, true as NSNumber) : .success
            } ?? .success
        let remote: Bool = try element.isRemoteWebContent
        let selection: AXValue? = read.element.values[.selectedTextRange]?.range.flatMap { range in AXValue.encode(CFRange(location: range.location, length: range.length)) }
        let written: AXError =
            switch (accessible && main == .success, remote, selection) {
                case (false, _, _): main
                case (true, false, _): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.focused.rawValue as CFString, true as NSNumber)
                case (true, true, .some(let selection)): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextRange.rawValue as CFString, selection)
                case (true, true, .none): .attributeUnsupported
            }
        let asked: Bool = written == .success && accessible
        let serving: OrderedSet<pid_t> = asked && !remote ? OrderedSet([element.process, element.actualProcess].compactMap(\.self)) : []
        let holders: [AXUIElement] = Array(try serving.map { process throws(ApplicationFailure) in try AXUIElementCreateApplication(process).elements(.focusedUIElement) }.joined())
        let holds = { (holder: AXUIElement) throws(ApplicationFailure) -> Bool in
            guard !CFEqual(holder, element) else { return true }
            guard let editor = try holder.parent else { return false }
            return CFEqual(editor, element)
        }
        let focused: Bool = try asked && remote ? element.value(.focused)?.bool == true : holders.map(holds).contains(true)
        guard !focused else { return (read.element.window, keyed, tried) }
        if case .success(.posting(let route, let clicked, _)) = click { return (read.element.window, .posting(route: route, inputs: clicked + typed, readBack: readBack), tried) }
        let unheld = ApplicationFailure(subject: "focus of \(element.name)", reason: .readBack(holders.first.map { holder in AttributeValue.Scalar.text(holder.name) }))
        switch (written, holders.isEmpty) {
            case (.success, true) where !serving.isEmpty: return (read.element.window, keyed, tried + [StepOutcome.Attempt(route: .accessibility, failure: unheld)])
            case (.success, _): throw unheld
            case (let refused, _): throw ApplicationFailure(refused, subject: "focus of \(element.name)", process: element.process, call: .action)
        }
    }

    // --- [SCROLLING]

    private static let scrollBarAttributes: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]

    private static func scrollArea(
        from element: AXUIElement,
        skipSelf: Bool = false,
        matching: (CGRect?, CGSize?, SIMD2<Double>?) -> Bool,
    ) throws(ApplicationFailure) -> (element: AXUIElement, frame: CGRect?, content: CGSize?, span: SIMD2<Double>?)? {
        for link in element.ancestors.dropFirst(skipSelf ? 1 : 0) {
            let ancestor: AXUIElement = try link.get()
            guard try ancestor.role == .scrollArea else { continue }
            let read = ancestor.attributes([.position, .size, .contentSize])
            guard read.answer == .success else { throw ancestor.failure(read.answer, reading: "attributes") }
            let frame: CGRect? = read.values.frame
            let content: CGSize? = read.values[.contentSize]?.size
            let span: SIMD2<Double>? = content.flatMap { content in frame.map { frame in SIMD2(content.width - frame.width, content.height - frame.height) } }
            if matching(frame, content, span) { return (ancestor, frame, content, span) }
        }
        return nil
    }

    private static func scroll(_ aimed: AXUIElement?, at sample: Input.Sample?, of process: pid_t, by distance: SIMD2<Double>, scrolling: Scrolling) throws(ApplicationFailure) -> Scroll {
        let reached: HitTarget? = try sample.flatMap { sample throws(ApplicationFailure) in try Self.window(holding: sample, of: process) }
        let deep: AXUIElement? = reached.flatMap { reached in reached.owner != process ? reached.element : nil }
        let under: AXUIElement? = deep ?? aimed ?? reached?.element
        let window: CGWindowID? = try under?.drawingWindow
        let asked: [Int] = scrollBarAttributes.indices.filter { axis in distance[axis] != 0 }
        let area = try under.flatMap { under throws(ApplicationFailure) in
            try scrollArea(from: under) { _, _, span in span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true }
        }
        guard let area else { return (window, reached?.host, [], nil, [], nil) }
        let host: CGWindowID? =
            if let hosting = reached?.host { hosting } else {
                try area.frame.flatMap { (frame: CGRect) throws(ApplicationFailure) -> CGWindowID? in
                    let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process)
                    return rows.first { (row: InstanceState.Window) -> Bool in row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }?.number
                }
            }
        let showing = { () throws(ApplicationFailure) -> StepOutcome.Scrolled? in
            guard scrolling != .reading else { return nil }
            let values: [Double?] = try scrollBarAttributes.map { attribute throws(ApplicationFailure) in try area.element.elements(attribute).first?.value(.value)?.number }
            let documents: [(document: AXUIElement, rows: [AXUIElement])] = try area.element.elements(.contents).map {
                (document: AXUIElement) throws(ApplicationFailure) -> (document: AXUIElement, rows: [AXUIElement]) in (document, try document.elements(.visibleRows))
            }
            let list: (rows: [AXUIElement], total: Int?)? = documents.first { (entry: (document: AXUIElement, rows: [AXUIElement])) -> Bool in !entry.rows.isEmpty }.map {
                (entry: (document: AXUIElement, rows: [AXUIElement])) -> (rows: [AXUIElement], total: Int?) in
                var total: CFIndex = 0
                let answer: AXError = unsafe AXUIElementGetAttributeValueCount(entry.document, NSAccessibility.Attribute.rows.rawValue as CFString, &total)
                return (rows: entry.rows, total: answer == .success ? total : nil)
            }
            let rows: [StepOutcome.Scrolled.Row] = try (list?.rows ?? []).map { row throws(ApplicationFailure) -> StepOutcome.Scrolled.Row? in
                let placed: Element = try row.element().element
                let index: Int? = placed.values[.index]?.number.map(Int.init)
                guard let index, placed.frame.map({ frame in area.frame?.intersects(frame) ?? true }) ?? true else { return nil }
                var pending: [AXUIElement] = try row.elements(.children).reversed()
                var seen: Set<AXUIElement> = [row]
                var label: Control.Label? = placed.rowLabel(over: [], in: [:])
                while label == nil, let next = pending.popLast() {
                    guard seen.insert(next).inserted else { continue }
                    label = try next.element().element.rowLabel(over: [], in: [:])
                    pending += try next.elements(.children).reversed()
                }
                return StepOutcome.Scrolled.Row(index: index, label: label?.text)
            }.compactMap(\.self)
            return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: list?.total, showing: rows)
        }
        let moving: [Int] = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
        let scrollers: [(axis: Int, bar: AXUIElement, before: Double)] = try moving.map { axis throws(ApplicationFailure) -> (axis: Int, bar: AXUIElement, before: Double)? in
            guard let bar = try area.element.elements(scrollBarAttributes[axis]).first, let before = try bar.value(.value)?.number else { return nil }
            return (axis, bar, before)
        }.compactMap(\.self)
        let position: [Double] = scrollers.map(\.before)
        guard let span = area.span, scrollers.count == moving.count else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let pending: [(bar: AXUIElement, before: Double, goal: Double)] = scrollers.compactMap { axis, bar, before in
            let goal = min(max(before - distance[axis] / span[axis], 0), 1)
            return goal == before ? nil : (bar, before, goal)
        }
        guard !pending.isEmpty else { return (window, host, position, .scrollLimit, [], try showing()) }
        let settable: [Bool] = try (scrolling == .writing ? pending : []).map { axis throws(ApplicationFailure) in try axis.bar.settable(.value) }
        guard scrolling == .writing, settable.allSatisfy(\.self) else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let moved: [Bool] = try pending.map { axis throws(ApplicationFailure) in
            let answer: AXError = AXUIElementSetAttributeValue(axis.bar, NSAccessibility.Attribute.value.rawValue as CFString, axis.goal as NSNumber)
            let after: Double? = try answer == .success ? axis.bar.value(.value)?.number : nil
            return after.map { after in after != axis.before } ?? false
        }
        guard moved.contains(true) else { throw ApplicationFailure(subject: "scroll bars of \(aimed?.name ?? "process \(process)")", reason: .readBack(nil)) }
        return (window, host, position, .value, [], try showing())
    }

    private static func reach(
        _ element: AXUIElement?,
        at ref: Int,
        revealing: Bool,
    ) throws(ApplicationFailure) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        guard let element else { throw ApplicationFailure(subject: "ref \(ref)", reason: .notOpen(nearest: [])) }
        let aimed: CGRect? = try element.frame
        var scrolled: StepOutcome.Scrolled?
        var descended: [StepOutcome.Attempt] = []
        if let aimed,
            let area = try scrollArea(
                from: element,
                skipSelf: true,
                matching: { frame, content, _ in
                    guard let frame, content != nil else { return false }
                    return !frame.contains(CGPoint(x: aimed.midX, y: aimed.midY))
                },
            ), let frame = area.frame, let content = area.content
        {
            var answered: CFTypeRef?
            let shown: AXError = unsafe AXUIElementCopyParameterizedAttributeValue(
                area.element,
                NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue as CFString,
                element,
                &answered,
            )
            let refusal: ApplicationFailure? =
                switch shown {
                    case .success, .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported: nil
                    case let answer:
                        ApplicationFailure(
                            answer,
                            subject: "\(NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue) of \(area.element.name)",
                            process: area.element.process,
                            call: .action,
                        )
                }
            descended = refusal.map { failure in [StepOutcome.Attempt(route: .accessibility, failure: failure)] } ?? []
            let moved: [Double?] = try scrollBarAttributes.indices.map { axis throws(ApplicationFailure) -> Double? in
                guard let bar = try area.element.elements(scrollBarAttributes[axis]).first else { return nil }
                guard shown != .success else { return try bar.value(.value)?.number }
                let (start, size, extent, center): (Double, Double, Double, Double) =
                    axis == 0 ? (frame.minX, frame.width, content.width, aimed.midX) : (frame.minY, frame.height, content.height, aimed.midY)
                guard extent > size, let value = try bar.value(.value)?.number else { return nil }
                let goal: Double = min(max((center - start + value * (extent - size) - size / 2) / (extent - size), 0), 1)
                let answer: AXError = AXUIElementSetAttributeValue(bar, NSAccessibility.Attribute.value.rawValue as CFString, goal as NSNumber)
                return answer == .success ? try bar.value(.value)?.number : nil
            }
            scrolled = moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil
        }
        let read = element.attributes([.activationPoint, .position, .size])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "position") }
        let frame: CGRect? = read.values.frame
        let offered: (answer: AXError, actions: [NSAccessibility.Action]) = revealing ? element.actions() : (.success, [])
        let alternate: Bool = try element.answered(offered.answer, offered.actions, reading: "actions")?.contains(.showAlternateUI) == true
        let revealed: AXError = alternate ? AXUIElementPerformAction(element, NSAccessibility.Action.showAlternateUI.rawValue as CFString) : .success
        guard let point = read.values[.activationPoint]?.point ?? frame.map({ frame in CGPoint(x: frame.midX, y: frame.midY) }) else {
            throw ApplicationFailure(subject: "position of \(element.name)", reason: .absent)
        }
        let tried: [StepOutcome.Attempt] =
            revealed == .success
            ? []
            : [
                StepOutcome.Attempt(
                    route: .accessibility,
                    failure: ApplicationFailure(revealed, subject: "\(NSAccessibility.Action.showAlternateUI.rawValue) on \(element.name)", process: element.process, call: .action),
                )
            ]
        return try (Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil), element.window, descended + tried, scrolled)
    }

    // --- [RUNNING]

    fileprivate func run(
        on session: ApplicationSession,
        clipboard: Int,
        environment: InputEnvironment,
        held: inout [Input.Contact: (clickState: Int64, route: InputRoute, path: [Input.Sample])],
        source: CGEventSource,
        using generator: inout some RandomNumberGenerator,
        clock: some Clock<Duration> & Sendable,
        reaching: Bool = true,
    ) async throws(ApplicationFailure) -> StepOutcome {
        if reaching {
            let references: [Int] =
                switch action {
                    case .set(clipboard, _): []
                    case .input(_, let path, .none, _, _, _, _, _): path.compactMap { target in target[case: \.element] }
                    default: action.ref.map { ref in [ref] } ?? []
                }
            var closed: [Int] = []
            for ref in references {
                do throws(ApplicationFailure) {
                    try await session.perform(on: ref) { _ throws(ApplicationFailure) -> Void in }
                } catch  where error.reason.is(\.notOpen) {
                    closed.append(ref)
                }
            }
            if !closed.isEmpty {
                let scoped = try await session.presenting(closed[...], clock: clock) { _ async throws(ApplicationFailure) -> StepOutcome in
                    try await run(on: session, clipboard: clipboard, environment: environment, held: &held, source: source, using: &generator, clock: clock, reaching: false)
                }
                var outcome = scoped.value
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = outcome.restored ?? scoped.restored
                return outcome
            }
        }
        let process: pid_t = session.instance.process.pid
        let changes: AsyncStream<ApplicationSession.Message> = await session.messages()
        let placed: [Int: CGWindowID] = await session.placements()
        let hosted = { () throws(ApplicationFailure) -> Set<CGWindowID> in
            let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly)
            let served: [InstanceState.Window] = try rows.filter { (row: InstanceState.Window) throws(ApplicationFailure) -> Bool in
                guard row.owner != process else { return true }
                return try responsibleProcess(of: row.owner) == process
            }
            return Set(served.map(\.number))
        }
        let scrolling = { @Sendable (mode: Scrolling) async throws(ApplicationFailure) -> Scroll? in
            guard case .input(.wheel(let by, let unit), let path, .none, _, _, _, _, _) = action, let target = path.first else { return nil }
            let allowed: Scrolling = unit == .pixel || mode != .writing ? mode : .reading
            return try await session.perform(on: target[case: \.element]) { element throws(ApplicationFailure) in
                try Self.scroll(element, at: target[case: \.point], of: process, by: by, scrolling: allowed)
            }
        }
        let planned: Plan
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: HitTarget?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: ApplicationFailure?
        var aimed: Int? = action.ref
        switch action {
            case .set(clipboard, let value):
                guard let text = value.text else { throw ApplicationFailure(subject: "clipboard", reason: .invalidValue(value)) }
                try Pasteboard.write(text, to: .general)
                return StepOutcome(proof: .accepted)
            case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _), .input(_, _, .some(let ref), _, _, _, _, _):
                let pending: Result<Plan, ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
                    try await session.perform(on: ref) { element throws(ApplicationFailure) in try plan(on: element, presented: false) }
                }
                let (through, opening): (Int?, NSAccessibility.Action?) =
                    switch pending {
                        case .success(let read): (read.plan[case: \.opening].map { _ in ref }, read.plan[case: \.opening])
                        case .failure(let failure) where failure.reason.is(\.notOpen): (ref, nil)
                        case .failure(let failure): throw failure
                    }
                let keeping: Bool = if case .press = action { opening != nil } else { false }
                let presented = try await session.presenting(through, by: opening, keeping: keeping, clock: clock) {
                    (containers: [Container]) async throws(ApplicationFailure) -> (plan: Plan, shown: Int?) in
                    switch (pending, opening) {
                        case (.success(let read), .none): (read, nil)
                        case (_, _): (try await session.perform(on: ref) { element throws(ApplicationFailure) in try plan(on: element, presented: opening != nil) }, containers.last?.ref)
                    }
                }
                openedContainer = keeping ? presented.value.shown : nil
                let unchanged: Bool = openedContainer != nil && presented.activation == nil
                planned = unchanged ? (presented.value.plan.window, .proven(.unchanged), []) : presented.value.plan
                activation = presented.activation
                unrestored = presented.restored
            case .input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows):
                let scrolled: Scroll? = try await scrolling(from == nil || from == .accessibility ? .writing : .reading)
                if let proof = scrolled?.proof {
                    if proof == .value, let window = scrolled?.host ?? scrolled?.window { await session.invalidate(window: window) }
                    return StepOutcome(proof: proof, scrolled: scrolled?.scrolled)
                }
                var samples: [Input.Sample] = []
                var numbers: [CGWindowID] = windows
                var tried: [StepOutcome.Attempt] = scrolled?.tried ?? []
                for target in path {
                    let reached: (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) =
                        switch target {
                            case .point(let sample): (sample, nil, [], nil)
                            case .element(let ref): try await session.perform(on: ref) { element throws(ApplicationFailure) in try Self.reach(element, at: ref, revealing: contact == .hover) }
                        }
                    samples.append(reached.sample)
                    numbers += reached.window.map { number in [number] } ?? []
                    tried += reached.tried
                    revealed = reached.scrolled ?? revealed
                }
                landing = try samples.first.flatMap { start throws(ApplicationFailure) in try Self.window(holding: start, of: process, among: numbers) }
                if aimed == nil, let hit = landing?.element {
                    for link in hit.ancestors where aimed == nil {
                        let current: AXUIElement = try link.get()
                        aimed = await session.reference(of: current)
                    }
                }
                let shown: CGWindowID? = landing?.number
                let keyed: Bool = contact.is(\.key) || contact.is(\.text) || contact == .modifiers
                let (focused, receiver): (CGWindowID?, pid_t?) =
                    keyed
                    ? try await session.perform(on: nil) { _ throws(ApplicationFailure) -> (CGWindowID?, pid_t?) in
                        let application: AXUIElement = AXUIElementCreateApplication(process)
                        do throws(ApplicationFailure) {
                            return try (application.elements(.focusedWindow).first?.window, application.elements(.focusedUIElement).first?.actualProcess)
                        } catch let failure where failure.reason.is(\.unanswered) || failure.reason.is(\.unansweredMayHaveRun) {
                            return (nil, nil)
                        }
                    } : (nil, nil)
                let window: CGWindowID? = scrolled?.window ?? shown ?? numbers.first ?? focused
                let input = Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
                guard let route = keyed ? InputRoute.process(receiver: receiver) : window.map(InputRoute.window(number:)) else {
                    throw ApplicationFailure(subject: description, reason: .absent)
                }
                let position: [Double] = scrolled?.position ?? []
                let readBack: ReadBack = position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: position)
                let served: Bool = landing.map { landing in landing.owner != process && landing.element != nil } == true
                let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
                let plain: Bool =
                    (from == .accessibility || served && fronted != process) && contact == .button(.left) && samples.count == 1
                    && edges == everyEdge && schedule.count == 1 && modifiers.isEmpty && hold == .zero
                let pressing = { (start: AXUIElement) throws(ApplicationFailure) -> (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? in
                    for link in start.ancestors {
                        let current: AXUIElement = try link.get()
                        let role: NSAccessibility.Role? = try current.role
                        let offered: (answer: AXError, actions: [NSAccessibility.Action]) = current.actions()
                        let pressable: Bool = try current.answered(offered.answer, offered.actions, reading: "actions")?.contains(.press) == true
                        let stops: Bool =
                            switch role {
                                case .some(.row), .some(.window), .some(.application): true
                                case .some, .none: false
                            }
                        if pressable || stops { return (current, pressable, role) }
                    }
                    return nil
                }
                let ended: (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? = try plain ? landing?.element.flatMap(pressing) : nil
                let meant: AXUIElement? = ended.flatMap { ended in ended.pressable || ended.role == .row ? ended.element : nil }
                let effect: StepOutcome.Resolved.Effect = ended?.pressable == false ? .selected : .pressed
                let named: Int? = if let meant { await session.reference(of: meant) } else { nil }
                let pressed: Plan? = if let meant, let named { try ActionStep(action: .press(ref: named, action: .press), from: from).plan(on: meant, presented: false) } else { nil }
                let answered: Bool = pressed.map { pressed in pressed.plan.is(\.proven) || pressed.plan.is(\.answered) } == true
                resolution = answered ? named.map { ref in StepOutcome.Resolved(ref: ref, effect: effect) } : nil
                planned =
                    if let pressed, !pressed.plan.is(\.opening) {
                        (pressed.window ?? window, pressed.plan, tried + pressed.tried)
                    } else {
                        (window, .posting(route: route, inputs: [input], readBack: readBack), tried)
                    }
        }
        let reading = { (attribute: NSAccessibility.Attribute) async throws(ApplicationFailure) -> AttributeValue.Scalar? in
            try await session.perform(on: action.ref) { element throws(ApplicationFailure) in try element?.value(attribute)?.scalar }
        }
        let owner: pid_t? = try planned.window.flatMap { (number: CGWindowID) throws(ApplicationFailure) -> pid_t? in
            try InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).first?.owner
        }
        let foreign: Bool = owner.map { owner in owner != process } == true
        let target = ApplicationSession.ActionTarget(window: foreign ? landing?.host ?? planned.window : planned.window, control: aimed, placed: placed)
        let pictured: Int? = await session.pictured(aimed, in: target.window)
        let heard = { @Sendable (change: InstanceEvent.Change) async -> StepOutcome.Evidence? in await session.evidence(of: change, target: target) }
        let confirming = {
            (
                readBack: ReadBack,
                events: AsyncStream<ApplicationSession.Message>,
                kind: InputRoute.Kind,
                values: AsyncStream<Void>?,
                stills: (first: CGImage, second: CGImage)?,
                fallback: Bool,
                processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)?,
                proving: (userData: ClosedRange<Int64>, stateID: Int64)?
            ) async throws(ApplicationFailure) -> (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) in
            let started = clock.now
            let delivered: Bool = try await session.delivered(proving, in: processed?.reports, clock: clock)
            let idles: AsyncStream<ApplicationSession.Processed>? = delivered && processed?.idling == true ? processed?.reports : nil
            let undrawn: StepOutcome.Proof =
                switch (kind, delivered) {
                    case (.accessibility, _): .accepted
                    case (_, true): .delivered
                    case (_, false): .posted
                }
            switch readBack {
                case .posting: return (undrawn, nil, nil)
                case .change:
                    if let found = try await session.next(heard, in: events, clock: clock) { return (.change, found, nil) }
                    let drawn: Result<Bool, ApplicationFailure>? =
                        if let pictured, let stills {
                            await Result { () async throws(ApplicationFailure) in try await session.still(pictured).drew(after: stills.first, stills.second) }
                        } else {
                            nil
                        }
                    switch (drawn, fallback) {
                        case (.success(true), _): return (.change, StepOutcome.Evidence(ref: pictured, change: .drawn), nil)
                        case (_, true): throw ApplicationFailure(subject: "\(kind)", reason: .noChangeSeen)
                        case (.failure(let failure), false): return (undrawn, nil, StepOutcome.Attempt(route: kind, failure: failure))
                        case (.success(false), false), (.none, false): return (undrawn, nil, nil)
                    }
                case .value(let attribute, let before, let after, let masked):
                    let deadline = started.advanced(by: messagingTimeout)
                    let idled: Bool = try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                    var read: AttributeValue.Scalar? = try await reading(attribute)
                    while !idled, read?.states(after, masked: masked) != true, clock.now < deadline,
                        try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline)) != nil
                    {
                        read = try await reading(attribute)
                    }
                    switch (read?.states(after, masked: masked) == true, read == before) {
                        case (true, _): return (.value, nil, nil)
                        case (false, true): return (undrawn, nil, nil)
                        case (false, false): throw ApplicationFailure(subject: "\(attribute.rawValue) after \(description)", reason: .readBack(read))
                    }
                case .position(let before):
                    let reached: [Double]? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(ApplicationFailure) -> [Double] in
                        let first: [Double] = try await scrolling(.reading)?.position ?? before
                        let idled: Bool = try await first == before ? session.drained(idles, clock: clock, within: messagingTimeout) : false
                        let settled: [Double] = try await idled ? scrolling(.reading)?.position ?? before : first
                        guard settled == before, let values else { return settled }
                        let noticed: Result<[Double], ApplicationFailure>? = await values.map { (_: Void) async -> Result<[Double], ApplicationFailure> in
                            await Result { () async throws(ApplicationFailure) in try await scrolling(.reading)?.position ?? before }
                        }.first { (read: Result<[Double], ApplicationFailure>) -> Bool in read[case: \.success] != before }
                        return try noticed?.get() ?? before
                    }
                    let after: [Double] = reached ?? before
                    let moved: Bool = after != before && after.count == before.count
                    return (moved ? .value : undrawn, nil, nil)
            }
        }
        guard case .posting(let entry, let inputs, let readBack) = planned.plan else {
            let asked: ApplicationSession.ActivationState?? =
                switch planned.plan {
                    case .proven(.accepted):
                        try await session.next(
                            { change async -> ApplicationSession.ActivationState?? in
                                await session.evidence(of: change, target: target).map { _ in change[case: \.prompting].flatMap(\.activation) }
                            },
                            in: changes,
                            clock: clock,
                        )
                    case .proven, .answered, .opening, .posting: nil
                }
            let confirmed: (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) =
                switch planned.plan {
                    case .proven(let proof): (asked == nil ? proof : .change, nil, nil)
                    case .answered(let readBack): try await confirming(readBack, changes, .accessibility, nil, nil, false, nil, nil)
                    case .opening, .posting: (.change, nil, nil)
                }
            return StepOutcome(
                proof: confirmed.proof,
                tried: planned.tried + [confirmed.note].compactMap(\.self),
                activation: activation ?? asked.flatMap(\.self),
                scrolled: revealed,
                resolved: resolution,
                evidence: confirmed.evidence,
                openedContainer: openedContainer,
                restored: unrestored,
            )
        }
        let lifted: (clickState: Int64, route: InputRoute, path: [Input.Sample])? = inputs.count == 1 && inputs[0].edges == [.up] ? held[inputs[0].contact] : nil
        let below: Set<InputRoute.Kind> = Set(InputRoute.Kind.allCases.prefix { kind in kind != from && from != nil })
        let bars: [InstanceState.Window] = if foreign { try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)) } else { [] }
        let barred: Bool = planned.window.map { (number: CGWindowID) -> Bool in bars.contains { (bar: InstanceState.Window) -> Bool in bar.number == number } } == true
        let routes: [InputRoute] =
            lifted.map { lifted in [lifted.route] }
            ?? entry.fallbacks(window: planned.window).filter { route in !below.contains(route.kind) && !(foreign && route.kind == .focused) }
        let partial: Bool = inputs.contains { input in input.edges != everyEdge || input.contact == .hover }
        let (drawing, summoning): (Int?, Bool) =
            switch readBack {
                case .change: (barred ? nil : pictured, barred)
                case .posting, .value, .position: (nil, false)
            }
        let values: AsyncStream<Void>? = if case .position = readBack { session.notices(of: .valueChanged) } else { nil }
        let pressing: Bool = inputs.contains { input in input.contact.is(\.button) }
        var tried: [StepOutcome.Attempt] = planned.tried
        var thrown: ApplicationFailure?
        var delivered: StepOutcome?
        var undelivered: [InputRoute.Kind: ApplicationFailure.Reason] = [:]
        for route in partial ? Array(routes.prefix(1)) : routes where thrown == nil && delivered == nil {
            let attempt = await Result {
                () async throws(ApplicationFailure) -> (
                    proof: StepOutcome.Proof, clickState: Int64, restored: ApplicationFailure?, notes: [StepOutcome.Attempt], evidence: StepOutcome.Evidence?
                ) in
                var timeline: [(offset: Duration, event: CGEvent)] = []
                for input in inputs {
                    let next = try input.timeline(
                        doubleClick: environment.doubleClick,
                        keyRepeat: environment.keyRepeat,
                        frame: environment.frame,
                        layout: environment.layout,
                        clickState: lifted?.clickState ?? 1,
                        using: &generator,
                    )
                    let shift: Duration = timeline.last?.offset ?? .zero
                    timeline += next.map { offset, event in (shift + offset, event) }
                }
                let clickState: Int64 = timeline.last { _, event in [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) }?.event.getIntegerValueField(.mouseEventClickState) ?? 1
                let listed: Set<CGWindowID> = try hosted()
                let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
                let ahead: Bool = summoning && fronted == process
                if summoning { try ForegroundGrant.shared.permit(process).get() }
                let fronts: AsyncStream<ApplicationSession.Message>? = if ahead { await session.messages() } else { nil }
                let pointed: Input.Sample? = pressing ? inputs.first?.path.first : nil
                let under: HitTarget? = try pointed.flatMap { (pointed: Input.Sample) throws(ApplicationFailure) -> HitTarget? in
                    try landing.flatMap { (landing: HitTarget) throws(ApplicationFailure) -> HitTarget? in try Self.window(holding: pointed, of: process, among: [landing.number]) }
                }
                let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
                let landed: [Double] = corners(landing?.frame)
                let found: [Double] = corners(under?.frame)
                let unmoved: Bool = landed.count == found.count && zip(landed, found).allSatisfy { start, end in abs(start - end) <= 4 }
                guard landing == nil || pointed == nil || under?.number == landing?.number && unmoved else {
                    throw ApplicationFailure(subject: "target under pointer", reason: .notOpen(nearest: []))
                }
                let captured: Result<(first: CGImage, second: CGImage), ApplicationFailure>? =
                    if let drawing {
                        await Result { () async throws(ApplicationFailure) in (try await session.still(drawing), try await session.still(drawing)) }
                    } else {
                        nil
                    }
                let (stills, missed): ((first: CGImage, second: CGImage)?, StepOutcome.Attempt?) =
                    switch captured {
                        case .success(let held): (held, nil)
                        case .failure(let failure): (nil, StepOutcome.Attempt(route: route.kind, failure: failure))
                        case .none: (nil, nil)
                    }
                let fallback: Bool = route.kind == .window && !foreign && pressing && fronted != process
                let seen: AsyncStream<ApplicationSession.Message> = await session.messages()
                let processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)? = await session.processed()
                let (confirmed, restored) = try await route.post(timeline, to: process, from: source, clock: clock) {
                    (proving: (userData: ClosedRange<Int64>, stateID: Int64)?) async throws(ApplicationFailure) in
                    try await confirming(readBack, seen, route.kind, values, stills, fallback, processed, proving)
                }
                let notes: [StepOutcome.Attempt] = [missed, confirmed.note].compactMap(\.self)
                guard summoning else { return (confirmed.proof, clickState, restored, notes, confirmed.evidence) }
                let shown: Set<CGWindowID> = try hosted()
                if let fronts, shown.isStrictSubset(of: listed) {
                    _ = try await session.next({ change in change[case: \.frontmost] == false ? () : nil }, in: fronts, clock: clock)
                }
                let raised: Bool = try WindowServerConnection.focusedProcesses().front.get() == process
                activation =
                    switch (shown == listed, raised, ahead) {
                        case (false, true, _): .foreground
                        case (false, false, true): .restored(back: true)
                        case (_, _, _): activation
                    }
                return (shown == listed ? confirmed.proof : .change, clickState, restored, notes, nil)
            }
            switch attempt {
                case .success(let reached):
                    let down: Input? = inputs.last { input in input.edges == [.down] }
                    if partial { held[inputs[0].contact] = down.map { down in (reached.clickState, route, Array(down.path.suffix(1))) } }
                    delivered = StepOutcome(
                        proof: reached.proof,
                        route: route,
                        tried: tried + reached.notes,
                        activation: activation,
                        evidence: reached.evidence,
                        restored: reached.restored ?? unrestored,
                    )
                case .failure(let failure)
                where ([\.refused, \.absent, \.noChangeSeen, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer] as [PartialCaseKeyPath<ApplicationFailure.Reason>])
                    .contains(where: { (path: PartialCaseKeyPath<ApplicationFailure.Reason>) -> Bool in failure.reason.is(path) }):
                    tried.append(StepOutcome.Attempt(route: route.kind, failure: failure))
                    undelivered[route.kind] = failure.reason
                case .failure(let failure): thrown = failure
            }
        }
        if var delivered {
            let wheeled: Bool = if case .input(.wheel, _, .none, _, _, _, _, _) = action { true } else { false }
            let reported: Scroll? = try await wheeled && delivered.proof == .value ? scrolling(.reporting) : nil
            delivered.scrolled = reported?.scrolled ?? revealed
            delivered.resolved = resolution
            if let window = reported?.host ?? reported?.window { await session.invalidate(window: window) }
            return delivered
        }
        throw thrown ?? ApplicationFailure(subject: description, reason: .undelivered(routes: undelivered))
    }
}

extension AttributeValue.Scalar {
    fileprivate func states(_ asked: Self, within step: Double? = nil, masked: Bool = false) -> Bool {
        switch (self, asked, number, asked.number, step) {
            case (.text(let shown), .text(let goal), _, _, _) where masked: shown.utf16.count == goal.utf16.count
            case (.number(let shown), .bool(let flag), _, _, _): (shown != 0) == flag
            case (_, _, .some(let shown), .some(let goal), .some(let step)): abs(shown - goal) < step
            case (_, _, .some(let shown), .some(let goal), .none): Float(shown) == Float(goal)
            case (_, _, _, _, _): self == asked
        }
    }
}

extension AXUIElement {
    fileprivate func menus() throws(ApplicationFailure) -> [AXUIElement] {
        Array(
            try elements(.children).map { child throws(ApplicationFailure) -> [AXUIElement] in
                switch try child.role {
                    case .some(.menu), .some(.list): [child]
                    case .some(.scrollArea): try child.menus()
                    case .some, .none: []
                }
            }.joined()
        )
    }
}

extension ApplicationSession {
    // --- [ACTING]

    private struct ActionBatchOutcome: Sendable {
        let outcomes: [EncodedResult<ActionStep.StepOutcome>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [ApplicationFailure]
    }

    @concurrent
    private nonisolated func act(
        _ steps: [ActionStep],
        stepping: @escaping @Sendable (_ index: Int) -> Void = { _ in },
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(ApplicationFailure) -> ActionBatchOutcome {
        await setActive()
        return try await step {
            [self] () async throws(ApplicationFailure) -> ActionBatchOutcome in
            let process: ProcessInstance = instance.process
            let started: Date = .now
            let began: (usage: Result<ResourceUsage, Errno>, load: Result<SystemLoad, HostFailure>) = (
                Result { () throws(Errno) in try ResourceUsage(of: process) }, Result { () throws(HostFailure) in try SystemLoad() },
            )
            guard let source = CGEventSource(stateID: .privateState) else { throw ApplicationFailure(subject: "private event source", reason: .refused) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting on process \(process.pid)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let keyboardType: CGEventSourceKeyboardType = source.keyboardType
            let typing: Bool = steps.contains { step in
                switch step.action {
                    case .set, .input(.key, _, _, _, _, _, _, _): true
                    case .press, .select, .replace, .input: false
                }
            }
            let system: io_service_t = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
            guard system != IO_OBJECT_NULL else { throw ApplicationFailure(subject: kIOHIDSystemClass, reason: .absent) }
            let parameters: [String: Any]? = unsafe IORegistryEntryCreateCFProperty(system, kIOHIDParametersKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            _ = IOObjectRelease(system)
            let timing = { (key: String) throws(ApplicationFailure) -> Duration in
                guard let nanoseconds = parameters?[key] as? Int64 else { throw ApplicationFailure(subject: "\(kIOHIDParametersKey) \(key)", reason: .absent) }
                return .nanoseconds(nanoseconds)
            }
            let (doubleClick, delay, interval): (Duration, Duration, Duration) = try (timing(kIOHIDClickTimeKey), timing(kIOHIDInitialKeyRepeatKey), timing(kIOHIDKeyRepeatKey))
            let frames: [CGDirectDisplayID: Duration] = await MainActor.run { () -> [CGDirectDisplayID: Duration] in
                Dictionary(
                    NSScreen.screens.compactMap { (screen: NSScreen) -> (CGDirectDisplayID, Duration)? in
                        guard let display = screen.cgDirectDisplayID, screen.minimumRefreshInterval > 0 else { return nil }
                        return (display, Duration.seconds(screen.minimumRefreshInterval))
                    }
                ) { first, _ in first }
            }
            let layout: @Sendable (Character, Set<Modifier>) -> [Stroke]? = if typing { try await KeyboardLayout.current(keyboardType: keyboardType).strokes(typing:holding:) } else { { _, _ in nil } }
            let environment: ActionStep.InputEnvironment = (
                layout: layout,
                frame: { (at: SIMD2<Double>?) throws(ApplicationFailure) -> Duration in
                    guard let point = at.map({ (at: SIMD2<Double>) -> CGPoint in CGPoint(x: at.x, y: at.y) }) ?? CGEvent(source: nil)?.location else {
                        throw ApplicationFailure(subject: "pointer location", reason: .refused)
                    }
                    var count: UInt32 = 0
                    let counted: CGError = unsafe CGGetDisplaysWithPoint(point, 0, nil, &count)
                    var displays: [CGDirectDisplayID] = Array(repeating: kCGNullDirectDisplay, count: Int(count))
                    let listed: CGError = unsafe counted == .success ? CGGetDisplaysWithPoint(point, count, &displays, nil) : counted
                    let refresh: Duration? = displays.compactMap { display in frames[display] }.max()
                    let subject = "input at \(SIMD2<Double>(point.x, point.y).coordinates)"
                    return switch (listed, count, refresh) {
                        case (.success, 0, _): throw ApplicationFailure(subject: subject, reason: .outsideDisplays)
                        case (.success, _, .some(let refresh)): refresh
                        case (.success, _, .none): throw ApplicationFailure(subject: "frame interval of \(subject)", reason: .absent)
                        case (let refused, _, _): throw ApplicationFailure(subject: subject, reason: .windowServer(refused))
                    }
                },
                doubleClick: doubleClick,
                keyRepeat: delay == .zero || interval == .zero ? nil : (delay: delay, interval: interval),
            )
            let clipboard: Int = await intern([Pasteboard.locator(of: .general)])[0]
            var outcomes: [Result<ActionStep.StepOutcome, ApplicationFailure>] = []
            var held: [Input.Contact: (clickState: Int64, route: InputRoute, path: [Input.Sample])] = [:]
            var generator = SystemRandomNumberGenerator()
            let popUps = { () throws(ApplicationFailure) -> [CGWindowID] in
                let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process.pid)
                return rows.filter { (row: InstanceState.Window) -> Bool in row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
            }
            var (previous, shown, opened, stopped): (AsyncStream<Message>?, [CGWindowID], [[CGWindowID]], ApplicationFailure?) = try (nil, popUps(), [], nil)
            for (index, step) in steps.enumerated() where stopped == nil && outcomes.last.map({ outcome in outcome[case: \.success].map { delivery in delivery.proof != .exit } == true }) ?? true {
                stepping(index)
                let events = await messages()
                var outcome = await Result { () async throws(ApplicationFailure) in
                    try await step.run(on: self, clipboard: clipboard, environment: environment, held: &held, source: source, using: &generator, clock: clock)
                }
                let reopened: Result<Bool, ApplicationFailure>? =
                    if let previous, outcome[case: \.failure]?.reason.is(\.notOpen) == true {
                        await Result { () async throws(ApplicationFailure) -> Bool in
                            try await next({ (change: InstanceEvent.Change) -> Void? in change[case: \.opened].map { _ in () } }, in: previous, clock: clock) != nil
                        }
                    } else {
                        nil
                    }
                switch reopened {
                    case .success(true):
                        outcome = await Result { () async throws(ApplicationFailure) in
                            try await step.run(on: self, clipboard: clipboard, environment: environment, held: &held, source: source, using: &generator, clock: clock)
                        }
                    case .failure(let failure): stopped = failure
                    case .success(false), .none: break
                }
                let reason: ApplicationFailure.Reason? = outcome[case: \.failure]?.reason
                let ended: ActionStep.StepOutcome.Proof? =
                    switch (reason == .unansweredMayHaveRun, reason == .system(.noSuchProcess) || reason == .cancelled && process.hasExited) {
                        case (true, _): .unanswered
                        case (_, true): .exit
                        case (false, false): nil
                    }
                outcomes.append(
                    ended.map { (proof: ActionStep.StepOutcome.Proof) -> Result<ActionStep.StepOutcome, ApplicationFailure> in .success(ActionStep.StepOutcome(proof: proof)) } ?? outcome
                )
                let after: [CGWindowID] = try popUps()
                let added: [CGWindowID] = after.filter { number in !shown.contains(number) }
                (previous, shown, opened) = (events, after, opened + [added])
            }
            let released: [ApplicationFailure] = await withTaskCancellationShield { () async -> [ApplicationFailure] in
                var failures: [ApplicationFailure] = []
                for (contact, hold) in held {
                    let release = Input(contact: contact, path: hold.path, hold: .zero, modifiers: [], schedule: once, edges: [.up])
                    let posted: Result<ApplicationFailure?, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> ApplicationFailure? in
                        try await hold.route.post(
                            release.timeline(
                                doubleClick: environment.doubleClick,
                                keyRepeat: environment.keyRepeat,
                                frame: environment.frame,
                                layout: environment.layout,
                                clickState: hold.clickState,
                                using: &generator,
                            ),
                            to: process.pid,
                            from: source,
                            clock: clock,
                            observing: { _ in () },
                        ).restoration
                    }
                    failures += [posted[case: \.success] ?? posted[case: \.failure]].compactMap(\.self)
                }
                return failures
            }
            if let stopped { throw stopped }
            let open: Set<CGWindowID> = try Set(popUps())
            for (index, numbers) in opened.enumerated() where !numbers.isEmpty {
                outcomes[index] = outcomes[index].map { outcome in
                    var stated = outcome
                    stated.popUps = numbers.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !open.contains(number)) }
                    return stated
                }
            }
            let last: InstanceState = await update()
            let stalled: Bool = last[case: \.running].map { activity in activity.status != .responding } == true
            let missed: Bool = outcomes.contains { outcome in outcome[case: \.success].map { delivery in delivery.proof == .unanswered } ?? true }
            let diagnosis: PerformedAction.Diagnosis? =
                if stalled || missed {
                    PerformedAction.Diagnosis(
                        usage: EncodedResult(began.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                        powerAssertions: EncodedResult(Result { () throws(HostFailure) in try SystemSleep.assertions(of: process) }),
                        load: EncodedResult(began.load.flatMap { start in Result { () throws(HostFailure) in try SystemLoad.Interval(since: start) } }),
                        faults: EncodedResult(await faults(since: started)),
                    )
                } else {
                    nil
                }
            return ActionBatchOutcome(outcomes: outcomes.map(EncodedResult.init), state: last, diagnosis: diagnosis, released: released)
        }
    }

    // --- [PERFORMING]

    package struct PerformedAction: Encodable, Sendable {
        struct Diagnosis: Encodable, Sendable {
            let usage: EncodedResult<ResourceUsage.Interval>
            let powerAssertions: EncodedResult<[String: [String]]>
            let load: EncodedResult<SystemLoad.Interval>
            let faults: EncodedResult<[LogEntry]>
        }

        let outcomes: [EncodedResult<ActionStep.StepOutcome>]
        let state: InstanceState
        let diagnosis: Diagnosis?
        let written: EncodedResult<[URL]>
        let pasteboard: EncodedResult<Pasteboard>?
        let frames: EncodedResult<[KeyFrame]>?
        let released: [ApplicationFailure]
    }

    package nonisolated func perform(
        steps: [ActionStep],
        record: RecordingOptions?,
    ) async throws(ApplicationFailure) -> PerformedAction {
        try LoginSession.require("acting")
        let pid = instance.process.pid
        let changeCount: Int = NSPasteboard.general.changeCount
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(ApplicationFailure) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async in
                    guard let record else {
                        return (await Result { () async throws(ApplicationFailure) in try await act(steps) }, Result<[KeyFrame], ApplicationFailure>?.none, ApplicationFailure?.none)
                    }
                    return await self.record(record.source, keyFrames: record.keyFrameLimit, longestSide: record.longestSide) {
                        (began: @escaping @Sendable (Int) -> Void) async throws(ApplicationFailure) in try await self.act(steps, stepping: began)
                    } as (Result<_, ApplicationFailure>, Result<[KeyFrame], ApplicationFailure>?, ApplicationFailure?)
                },
            )
        }
        let (outcome, frames, unrestored) = hold.value.get()
        let acted = try outcome.get()
        let copied: Result<Pasteboard, ApplicationFailure>? =
            switch await Result(catching: { () async throws(ApplicationFailure) -> Pasteboard? in try await Pasteboard(.general, since: changeCount, writer: pid) }) {
                case .success(let read): read.map { (read: Pasteboard) -> Result<Pasteboard, ApplicationFailure> in .success(read) }
                case .failure(let failure): .failure(failure)
            }
        return PerformedAction(
            outcomes: acted.outcomes,
            state: acted.state,
            diagnosis: acted.diagnosis,
            written: EncodedResult(written),
            pasteboard: copied.map(EncodedResult.init),
            frames: frames.map(EncodedResult.init),
            released: acted.released + [unrestored, hold.released].compactMap(\.self),
        )
    }
}
