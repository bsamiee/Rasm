internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Processes
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [ANCESTRY]

    static func nearest<Found>(
        along chain: some Sequence<Result<AXUIElement, WindowServerError>>, _ select: @escaping (AXUIElement) throws(AutomationError) -> Found?
    ) throws(AutomationError) -> Found? {
        try chain.lazy.map { link in Result { () throws(AutomationError) in try select(link.mapError(AutomationError.init).get()) } }.first { found in
            switch found {
            case .success(.none): false
            case .success(.some), .failure: true
            }
        }.flatMap { found throws(AutomationError) in try found.get() }
    }

    // --- [HIT_TESTING]

    static func window(
        holding sample: ActionStep.Sample, of process: pid_t, among numbers: [CGWindowID], windowRecords: [WindowRecord], connection: ServerConnection, policy: ActionPolicy
    ) throws(AutomationError) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let first = try hit(at: sample, in: AXUIElementCreateApplication(process))
        let start = try first.map { first throws(AutomationError) in
            let receiver = first.actualProcess ?? first.process
            return try receiver == process ? first : hit(at: sample, in: receiver.map(AXUIElementCreateApplication)) ?? first
        }
        let under = try start.map { start throws(AutomationError) in try descend(from: start, at: sample, depth: policy.hostDepth, seen: [start]) }
        let drawing = under?.drawingWindow(using: windowRecords)
        let reported = under?.drawingWindowID
        let presenting = first?.drawingWindowID
        let named = numbers.isEmpty || !Set(numbers).isDisjoint(with: [drawing, reported, presenting].compactMap(\.self))
        let reached = (named ? drawing : nil).flatMap { InstanceState.Window.described($0, in: connection) }.flatMap { row in row.onScreen && row.frame.contains(point) ? row : nil }
        let owned = try reached.map { row throws(AutomationError) in try InstanceState.Window.servers(among: [row], for: process).contains(row.owner) } ?? false
        let shown =
            (owned ? reached : nil).map { row in (number: row.number, owner: row.owner, element: under, host: presenting, frame: row.frame) }
            ?? InstanceState.Window.listed(in: connection, of: process, where: { row in row.onScreen && (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point) }).first.map {
                row in (number: row.number, owner: process, element: row.number == drawing || row.number == reported ? under : nil, host: Optional(row.number), frame: row.frame)
            }
        return switch shown {
        case let shown?: shown
        case nil:
            try InstanceState.Window.listed(in: connection) { bar in bar.statusBar && bar.owner != process && (numbers.isEmpty || numbers.contains(bar.number)) && bar.frame.contains(point) }.first
                .flatMap { bar throws(AutomationError) in
                    let element = try hit(at: sample, in: AXUIElementCreateSystemWide())
                    return (element?.actualProcess ?? element?.process) == process ? (bar.number, bar.owner, nil, nil, bar.frame) : nil
                }
        }
    }

    private static func hit(at sample: ActionStep.Sample, in root: AXUIElement?) throws(AutomationError) -> AXUIElement? {
        try root.flatMap { root throws(AutomationError) -> AXUIElement? in
            let found = root.element(at: CGPoint(x: sample.at.x, y: sample.at.y))
            return switch found.answer {
            case .cannotComplete: nil
            default: try root.answered(found.answer, found.element)
            }
        }
    }

    private static func descend(from host: AXUIElement, at sample: ActionStep.Sample, depth: Int, seen: Set<AXUIElement>) throws(AutomationError) -> AXUIElement {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let served = try (depth > 0 ? host.elements(.children) : []).first { child in child.actualProcess != host.actualProcess && child.frame?.contains(point) == true }
        let deeper = try served.flatMap { child throws(AutomationError) in try hit(at: sample, in: child.actualProcess.map(AXUIElementCreateApplication)) }
        return switch deeper {
        case let deeper? where deeper.actualProcess != host.actualProcess && !seen.contains(deeper): try descend(from: deeper, at: sample, depth: depth - 1, seen: seen.union([deeper]))
        case let deeper?: deeper
        case nil: host
        }
    }

    // --- [SCROLLING]

    private static let bars: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]
    private static let rowRequest = AXElementRequest(
        attributes: [.position, .size, .index, .title, .description, .attributedDescription, .filename, .children], includeActions: false, includeSettableValue: false, includeRowCount: false,
        includeWindowID: false)
    private static let cellRequest = AXElementRequest(
        attributes: [.title, .description, .attributedDescription, .filename, .value, .children], includeActions: false, includeSettableValue: false, includeRowCount: false, includeWindowID: false)

    func scrolled(
        _ mode: Scrolling, on session: ApplicationSession, windowRecords: [WindowRecord], policy: ActionPolicy
    ) async throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?)? {
        let process = session.instance.process.pid
        switch action {
        case .input(.wheel(let distance, let unit), let path, .none, let hold, let modifiers, let schedule, let edges, let windows):
            let atomic = unit == .pixel && (distance.x == 0 || distance.y == 0) && hold == .zero && modifiers.isEmpty && schedule.count == 1 && edges == Self.everyEdge
            let scrolling = mode == .writing && !atomic ? .reading : mode
            let step: (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) = try await session.perform(
                on: path.first?.binding
            ) { aimed throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) in
                let reached = try path.first?[case: \.point].flatMap { sample throws(AutomationError) in
                    try Self.window(holding: sample, of: process, among: windows, windowRecords: windowRecords, connection: session.connection, policy: policy)
                }
                let under = (reached?.owner == process ? nil : reached?.element) ?? aimed ?? reached?.element
                let window = under?.drawingWindow(using: windowRecords)
                return switch windows.isEmpty || windows.contains(where: { number in number == reached?.number || number == reached?.host || number == window }) {
                case false: (window: nil, host: nil, position: [], proof: nil, reporting: nil)
                case true:
                    try { () throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) in
                        let asked = Self.bars.indices.filter { axis in distance[axis] != 0 }
                        let area = try under.flatMap { under throws(AutomationError) in
                            try Self.nearest(along: under.parentChain) { ancestor throws(AutomationError) in
                                try Self.geometry(of: ancestor).flatMap { shape in
                                    (shape.span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true) ? (element: ancestor, frame: shape.frame, span: shape.span) : nil
                                }
                            }
                        }
                        return try area.map { area throws(AutomationError) in
                            let moving = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
                            let barAttributes = moving.map { axis in Self.bars[axis] }
                            let barBatch = barAttributes.isEmpty ? nil : area.element.attributeBatch(barAttributes)
                            let barValues: [NSAccessibility.Attribute: AttributeValue] =
                                switch barBatch?.answer {
                                case .success?: barBatch?.values ?? [:]
                                case let refused? where refused.isAbsent: [:]
                                case let refused?: throw area.element.failure(refused)
                                case nil: [:]
                                }
                            let scrollers = try moving.map { axis throws(AutomationError) in
                                try barValues[Self.bars[axis]]?.elements.first.flatMap { id in barBatch?.handles[id.rawValue] }.flatMap { bar throws(AutomationError) in
                                    try bar.value(.value)?.number.map { before in (axis: axis, bar: bar, before: before) }
                                }
                            }.compactMap(\.self)
                            let pending = (scrollers.count == moving.count ? area.span : nil).map { span in
                                scrollers.map { scroller in (bar: scroller.bar, before: scroller.before, goal: min(max(scroller.before - distance[scroller.axis] / span[scroller.axis], 0), 1)) }.filter
                                { scroller in scroller.goal != scroller.before }
                            }
                            let moved: Int? =
                                switch (scrolling, pending) {
                                case (.writing, let pending?):
                                    try pending.map { scroller throws(AutomationError) in try scroller.bar.settable(.value) }.allSatisfy(\.self)
                                        ? pending.count { scroller throws(AutomationError) in try scroller.bar.scroll(to: scroller.goal).map { after in after != scroller.before } ?? false } : nil
                                case (.reading, _), (.reporting, _), (.writing, nil): nil
                                }
                            let proof: StepOutcome.Proof? =
                                switch (scrolling, pending?.count, moved) {
                                case (.writing, 0, _): .scrollLimit
                                case (.writing, _, 0): throw .init(.readBack(nil))
                                case (.writing, _, _?): .value
                                default: nil
                                }
                            let reporting: (area: AXElementHandle, frame: CGRect?)? =
                                switch (scrolling, proof) {
                                case (.reading, _), (.writing, nil): nil
                                case (.reporting, _), (.writing, _?): (AXElementHandle(area.element), area.frame)
                                }
                            let host =
                                reached?.host
                                ?? area.frame.flatMap { frame in
                                    InstanceState.Window.listed(in: session.connection, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }.first?.number
                                }
                            let position = modifiers.isEmpty && edges == Self.everyEdge ? scrollers.map(\.before) : []
                            return (window: window, host: host, position: position, proof: proof, reporting: reporting)
                        } ?? (window: window, host: reached?.host, position: [], proof: nil, reporting: nil)
                    }()
                }
            }
            let scrolled: StepOutcome.Scrolled? =
                switch step.reporting {
                case let reporting?: try await Self.report(of: reporting.area.element, clipping: reporting.frame, within: policy.rowSearchBudget, using: session.axWorkers)
                case nil: nil
                }
            return (step.window, step.host, step.position, step.proof, scrolled)
        case .arrange, .press, .set, .select, .replace, .input: return nil
        }
    }

    static func reach(
        _ element: AXUIElement?, by contact: Input.Contact, revealing: Bool
    ) throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let element =
            switch element {
            case let element?: element
            case nil: throw AutomationError(.notOpen(nearest: nil))
            }
        let refusal = { (answer: AXError, refusing: AXUIElement) -> StepOutcome.Attempt in
            StepOutcome.Attempt(route: .accessibility, failure: AutomationError(answer, process: refusing.process, call: .action))
        }
        let initial = element.attributeBatch([.activationPoint, .position, .size, .window])
        let initialValues: [NSAccessibility.Attribute: AttributeValue] =
            switch initial.answer {
            case .success: initial.values
            case let answer: throw element.failure(answer)
            }
        let revealed = try (revealing ? initialValues.frame : nil).flatMap { aimed throws(AutomationError) in
            try nearest(along: element.parentChain.dropFirst()) { ancestor throws(AutomationError) in
                try geometry(of: ancestor).flatMap { shape in
                    shape.frame.flatMap { frame in shape.span.flatMap { span in frame.contains(CGPoint(x: aimed.midX, y: aimed.midY)) ? nil : (element: ancestor, frame: frame, span: span) } }
                }
            }.map { area throws(AutomationError) -> (tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) in
                let shown: AXError = area.element.parameterized(.scrollToShowDescendant, element).answer
                let offset = SIMD2<Double>(aimed.midX - area.frame.midX, aimed.midY - area.frame.midY)
                let tried: [StepOutcome.Attempt] =
                    switch shown {
                    case .success: []
                    case .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported, .notImplemented: [refusal(shown, area.element)]
                    case let answer: throw refusal(answer, area.element).failure
                    }
                let barBatch = area.element.attributeBatch(bars)
                let barValues: [NSAccessibility.Attribute: AttributeValue] =
                    switch barBatch.answer {
                    case .success: barBatch.values
                    case let answer where answer.isAbsent: [:]
                    case let answer: throw area.element.failure(answer)
                    }
                let moved = try bars.indices.map { axis throws(AutomationError) in
                    try barValues[bars[axis]]?.elements.first.map { id in barBatch.handles[id.rawValue] }.flatMap { bar throws(AutomationError) in
                        try bar.value(.value)?.number.flatMap { value throws(AutomationError) -> Double? in
                            switch shown {
                            case .success: value
                            case _: try area.span[axis] > 0 ? bar.scroll(to: min(max(value + offset[axis] / area.span[axis], 0), 1)) : nil
                            }
                        }
                    }
                }
                return (tried: tried, scrolled: moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil)
            }
        }
        let currentFrame: CGRect? = revealed == nil ? initialValues.frame : element.frame
        let surfaced: AXError? =
            switch currentFrame {
            case .some: nil
            case nil where revealing: try element.offers(.scrollToVisibleAction) ? element.performAction(.scrollToVisibleAction) : nil
            case nil: nil
            }
        let values: [NSAccessibility.Attribute: AttributeValue]
        switch (revealed, surfaced) {
        case (nil, nil): values = initialValues
        default:
            let read = element.attributeBatch([.activationPoint, .position, .size])
            switch read.answer {
            case .success: values = read.values
            case let answer: throw element.failure(answer)
            }
        }
        let sample =
            switch ActionStep.Sample.aimed(within: values.frame, at: values[.activationPoint]?.point) {
            case let sample?: sample
            case nil: throw AutomationError(.absent)
            }
        let alternate: AXError? =
            switch contact {
            case .hover where revealing: try element.offers(.showAlternateUI) ? element.performAction(.showAlternateUI) : nil
            case .hover: nil
            case .button, .wheel, .key, .text, .modifiers: nil
            }
        let refused = [surfaced, alternate].compactMap { answer in answer.flatMap { answer in answer == .success ? nil : refusal(answer, element) } }
        let window: CGWindowID? =
            switch element.drawingWindowID {
            case let number?: number
            case nil: initialValues[.window]?.elements.first.map { id in initial.handles[id.rawValue] }?.drawingWindowID
            }
        return (sample, window, (revealed?.tried ?? []) + refused, revealed?.scrolled)
    }

    private static func geometry(of element: AXUIElement) throws(AutomationError) -> (frame: CGRect?, span: SIMD2<Double>?)? {
        let read = element.attributeBatch([.role, .position, .size, .contentSize])
        return switch (read.answer, read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))) {
        case (.success, .some(.scrollArea)):
            (read.values.frame, read.values[.contentSize]?.size.flatMap { content in read.values.frame.map { frame in SIMD2<Double>(content.width - frame.width, content.height - frame.height) } })
        case (.success, _): nil
        case (let refused, _) where refused.isAbsent: nil
        case (let refused, _): throw element.failure(refused)
        }
    }

    private static func report(of area: AXUIElement, clipping clip: CGRect?, within budget: Int, using axWorkers: ProcessAXWorkerPool) async throws(AutomationError) -> StepOutcome.Scrolled {
        let areaRead = area.attributeBatch([.horizontalScrollBar, .verticalScrollBar, .contents])
        let areaValues: [NSAccessibility.Attribute: AttributeValue] =
            switch areaRead.answer {
            case .success: areaRead.values
            case let refused where refused.isAbsent: [:]
            case let refused: throw area.failure(refused)
            }
        let scrollBars: [AXUIElement?] = bars.map { attribute in areaValues[attribute]?.elements.first.map { id in areaRead.handles[id.rawValue] } }
        let liveBars = scrollBars.compactMap(\.self)
        let barReads = liveBars.isEmpty ? [] : await axWorkers.readAttributes(of: liveBars, attributes: [.value])
        let barValues: [AXUIElement: Double] = Dictionary(
            try zip(liveBars, barReads).map { bar, outcome throws(AutomationError) -> (AXUIElement, Double)? in
                switch outcome {
                case .success(let read): read.values[.value]?.number.map { value in (bar, value) }
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            }.compactMap(\.self)
        ) { first, _ in first }
        let values = scrollBars.map { bar in bar.flatMap { bar in barValues[bar] } }
        let contents = (areaValues[.contents]?.elements ?? []).map { id in areaRead.handles[id.rawValue] }
        let list: (document: AXUIElement, rows: [AXUIElement])? = try contents.lazy.map { document in
            Result { () throws(AutomationError) in (document: document, rows: try document.elements(.visibleRows)) }
        }.first { outcome in
            switch outcome {
            case .success(let listed): !listed.rows.isEmpty
            case .failure: true
            }
        }.flatMap { outcome throws(AutomationError) in try outcome.get() }
        let total: Int? =
            switch list?.document.valueCount(.rows) {
            case .some((.success, let count)): count
            case .some, nil: nil
            }
        let visibleRows = list?.rows ?? []
        let rowReads = visibleRows.isEmpty ? [] : await axWorkers.readElements(visibleRows, requesting: { _ in Self.rowRequest })
        let rows: [StepOutcome.Scrolled.Row] = try zip(visibleRows, rowReads).map { row, outcome throws(AutomationError) -> StepOutcome.Scrolled.Row? in
            switch outcome {
            case .success(let read):
                let placed = read.element
                let visible = placed.frame.map { frame in clip?.intersects(frame) ?? true } ?? true
                return try (visible ? placed.values[.index]?.number : nil).map { index throws(AutomationError) in
                    StepOutcome.Scrolled.Row(index: Int(index), label: try label(of: row, read: placed, handles: read.handles, within: budget)?.text)
                }
            case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: return nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }.compactMap(\.self)
        return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: total, showing: rows)
    }

    private static func label(of row: AXUIElement, read placed: AccessibilityElement, handles: [AXUIElement], within budget: Int) throws(AutomationError) -> Control.Label? {
        switch placed.label(recognized: nil) {
        case let label?: return label
        case nil:
            let initial = placed.children.map { id in handles[id.rawValue] }
            return try sequence(state: (pending: Array(initial.reversed()), seen: Set([row]))) { state -> Result<Control.Label?, AutomationError>? in
                state.pending.popLast().map { next in
                    Result { () throws(AutomationError) in
                        state.seen.insert(next)
                        let (cell, cellHandles) = try next.element(requesting: Self.cellRequest)
                        let label = cell.cellLabel()
                        let children = (label == nil ? cell.children.map { id in cellHandles[id.rawValue] } : []).filter { child in !state.seen.contains(child) }
                        state.pending.append(contentsOf: children.reversed())
                        return label
                    }
                }
            }.prefix(max(budget - 1, 0)).first { found in found != .success(nil) }.flatMap { found throws(AutomationError) in try found.get() }
        }
    }
}
