internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Processes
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
        holding sample: ActionStep.Sample, of process: pid_t, among numbers: [CGWindowID], windowRecords: [WindowRecord], connection: ServerConnection, policy: ActionPolicy,
        timeout: Duration = AXWorkerPolicy.default.messagingTimeout
    ) throws(AutomationError) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let first = try hit(at: sample, in: AXUIElementCreateApplication(process), timeout: timeout)
        let start = try first.map { first throws(AutomationError) in
            try first.actualProcess == process ? first : hit(at: sample, in: first.actualProcess.map(AXUIElementCreateApplication), timeout: timeout) ?? first
        }
        let under = try start.map { start throws(AutomationError) in try descend(from: start, at: sample, depth: policy.hostDepth, seen: [start], timeout: timeout) }
        let drawing = under?.drawingWindow(using: windowRecords)
        let presenting = first?.drawingWindowID
        let frame = under?.frame
        let named = numbers.isEmpty || !Set(numbers).isDisjoint(with: [drawing, under?.drawingWindowID, presenting].compactMap(\.self))
        let shown =
            (named ? drawing : nil).flatMap { drawing in InstanceState.Window.described(drawing, in: connection) }.flatMap { row in
                row.onScreen ? (number: row.number, owner: row.owner, element: under, host: presenting, frame: frame) : nil
            }
            ?? InstanceState.Window.listed(in: connection, of: process, where: { row in row.onScreen && (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point) }).first.map {
                row in (number: row.number, owner: process, element: under, host: Optional(row.number), frame: frame)
            }
        return switch shown {
        case let shown?: shown
        case nil:
            try InstanceState.Window.listed(in: connection) { bar in bar.statusBar && bar.owner != process && bar.frame.contains(point) }.first.flatMap { bar throws(AutomationError) in
                try hit(at: sample, in: AXUIElementCreateSystemWide(), timeout: timeout)?.actualProcess == process ? (bar.number, bar.owner, nil, nil, nil) : nil
            }
        }
    }

    private static func hit(at sample: ActionStep.Sample, in root: AXUIElement?, timeout: Duration) throws(AutomationError) -> AXUIElement? {
        try root.flatMap { root throws(AutomationError) -> AXUIElement? in
            _ = AXUIElementSetMessagingTimeout(root, Float(timeout / .seconds(1)))
            var found: AXUIElement?
            return switch unsafe AXUIElementCopyElementAtPosition(root, Float(sample.at.x), Float(sample.at.y), &found) {
            case .success: found
            case .noValue, .notImplemented, .cannotComplete: nil
            case let error: throw root.failure(error)
            }
        }
    }

    private static func descend(from host: AXUIElement, at sample: ActionStep.Sample, depth: Int, seen: Set<AXUIElement>, timeout: Duration) throws(AutomationError) -> AXUIElement {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let served = try (depth > 0 ? host.elements(.children) : []).first { child in child.actualProcess != host.actualProcess && child.frame?.contains(point) == true }
        let deeper = try served.flatMap { child throws(AutomationError) in try hit(at: sample, in: child.actualProcess.map(AXUIElementCreateApplication), timeout: timeout) }
        return switch deeper {
        case let deeper? where deeper.actualProcess != host.actualProcess && !seen.contains(deeper):
            try descend(from: deeper, at: sample, depth: depth - 1, seen: seen.union([deeper]), timeout: timeout)
        case let deeper?: deeper
        case nil: host
        }
    }

    // --- [SCROLLING]

    private static let bars: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]

    func scrolled(
        _ mode: Scrolling, on session: ApplicationSession, windowRecords: [WindowRecord], policy: ActionPolicy
    ) async throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?)? {
        let process = session.instance.process.pid
        return switch action {
        case .input(.wheel(let distance, let unit), let path, .none, _, _, _, _, _):
            try await session.perform(on: path.first?.binding) {
                aimed throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?) in
                let scrolling = unit == .line && mode == .writing ? .reading : mode
                let reached = try path.first?[case: \.point].flatMap { sample throws(AutomationError) in
                    try Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, connection: session.connection, policy: policy, timeout: session.policy.messagingTimeout)
                }
                let under = (reached?.owner == process ? nil : reached?.element) ?? aimed ?? reached?.element
                let window = under?.drawingWindow(using: windowRecords)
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
                    let scrollers = try moving.map { axis throws(AutomationError) in
                        try area.element.elements(Self.bars[axis]).first.flatMap { bar throws(AutomationError) in try bar.value(.value)?.number.map { before in (axis: axis, bar: bar, before: before) }
                        }
                    }.compactMap(\.self)
                    let pending = (scrollers.count == moving.count ? area.span : nil).map { span in
                        scrollers.map { scroller in (bar: scroller.bar, before: scroller.before, goal: min(max(scroller.before - distance[scroller.axis] / span[scroller.axis], 0), 1)) }.filter {
                            scroller in scroller.goal != scroller.before
                        }
                    }
                    let moved: Int? =
                        switch (scrolling, pending) {
                        case (.writing, let pending?):
                            try pending.map { scroller throws(AutomationError) in try scroller.bar.settable(.value) }.allSatisfy(\.self)
                                ? pending.count { scroller throws(AutomationError) in try scroller.bar.scroll(to: scroller.goal).map { after in after != scroller.before } ?? false } : nil
                        case (.reading, _), (.reporting, _), (.writing, nil): nil
                        }
                    let proof: StepOutcome.Proof? =
                        switch (pending?.count, moved) {
                        case (0, _): .scrollLimit
                        case (_, 0): throw .init(.readBack(nil))
                        case (_, _?): .value
                        case (_, nil): nil
                        }
                    let scrolled: StepOutcome.Scrolled? =
                        switch (scrolling, proof) {
                        case (.reading, _), (.writing, nil): nil
                        case (.reporting, _), (.writing, _?): try Self.report(of: area.element, clipping: area.frame, within: policy.rowSearchBudget)
                        }
                    let host =
                        reached?.host
                        ?? area.frame.flatMap { frame in
                            InstanceState.Window.listed(in: session.connection, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }.first?.number
                        }
                    return (window, host, scrollers.map(\.before), proof, scrolled)
                } ?? (window, reached?.host, [], nil, nil)
            }
        case .arrange, .press, .set, .select, .replace, .input: nil
        }
    }

    static func reach(
        _ element: AXUIElement?, by contact: Input.Contact
    ) throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let element =
            switch element {
            case let element?: element
            case nil: throw AutomationError(.notOpen(nearest: nil))
            }
        let refusal = { (answer: AXError, refusing: AXUIElement) -> StepOutcome.Attempt in
            StepOutcome.Attempt(route: .accessibility, failure: AutomationError(answer, process: refusing.process, call: .action))
        }
        let revealed = try element.frame.flatMap { aimed throws(AutomationError) in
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
                let moved = try bars.indices.map { axis throws(AutomationError) in
                    try area.element.elements(bars[axis]).first.flatMap { bar throws(AutomationError) in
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
        let values =
            switch element.attributes([.activationPoint, .position, .size]) {
            case (.success, let values): values
            case (let answer, _): throw element.failure(answer)
            }
        let point =
            switch (values.frame, values[.activationPoint]?.point) {
            case (let frame?, _) where frame.isEmpty: throw AutomationError(.absent)
            case (let frame?, let activation?) where frame.contains(activation): activation
            case (let frame?, _): CGPoint(x: frame.midX, y: frame.midY)
            case (nil, let activation?): activation
            case (nil, nil): throw AutomationError(.absent)
            }
        let alternate: AXError? =
            switch contact {
            case .hover: try element.offers(.showAlternateUI) ? element.performAction(.showAlternateUI) : nil
            case .button, .wheel, .key, .text, .modifiers: nil
            }
        let refused = alternate.flatMap { answer in answer == .success ? nil : refusal(answer, element) }
        let window: CGWindowID? =
            switch element.drawingWindowID {
            case let number?: number
            case nil: try element.elements(.window).first?.drawingWindowID
            }
        return (Self.Sample(at: SIMD2(point.x, point.y)), window, (revealed?.tried ?? []) + [refused].compactMap(\.self), revealed?.scrolled)
    }

    private static func geometry(of element: AXUIElement) throws(AutomationError) -> (frame: CGRect?, span: SIMD2<Double>?)? {
        switch element.role == .scrollArea ? element.attributes([.position, .size, .contentSize]) : nil {
        case .none: nil
        case .some((.success, let values)):
            (values.frame, values[.contentSize]?.size.flatMap { content in values.frame.map { frame in SIMD2<Double>(content.width - frame.width, content.height - frame.height) } })
        case .some((let answer, _)): throw element.failure(answer)
        }
    }

    private static func report(of area: AXUIElement, clipping clip: CGRect?, within budget: Int) throws(AutomationError) -> StepOutcome.Scrolled {
        let values = try bars.map { attribute throws(AutomationError) in try area.elements(attribute).first?.value(.value)?.number }
        let list = try area.elements(.contents).map { document throws(AutomationError) in (document: document, rows: try document.elements(.visibleRows)) }.first { listed in !listed.rows.isEmpty }
        let total: Int? =
            switch list?.document.valueCount(.rows) {
            case .some((.success, let count)): count
            case .some, nil: nil
            }
        let rows = try (list?.rows ?? []).map { row throws(AutomationError) -> StepOutcome.Scrolled.Row? in
            let placed = try row.element().element
            let visible = placed.frame.map { frame in clip?.intersects(frame) ?? true } ?? true
            return try (visible ? placed.values[.index]?.number : nil).map { index throws(AutomationError) in
                StepOutcome.Scrolled.Row(index: Int(index), label: try label(of: row, read: placed, within: budget)?.text)
            }
        }.compactMap(\.self)
        return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: total, showing: rows)
    }

    private static func label(of row: AXUIElement, read placed: AccessibilityElement, within budget: Int) throws(AutomationError) -> Control.Label? {
        switch placed.label(recognized: nil) {
        case let label?: label
        case nil:
            try sequence(state: (pending: Array(row.elements(.children).reversed()), seen: Set([row]))) { state -> Result<Control.Label?, AutomationError>? in
                state.pending.popLast().map { next in
                    Result { () throws(AutomationError) in
                        state.seen.insert(next)
                        let cell = try next.element().element
                        let label = cell.cellLabel()
                        let children = try (label == nil ? next.elements(.children) : []).filter { child in !state.seen.contains(child) }
                        state.pending.append(contentsOf: children.reversed())
                        return label
                    }
                }
            }.prefix(max(budget - 1, 0)).first { found in found != .success(nil) }.flatMap { found throws(AutomationError) in try found.get() }
        }
    }
}
