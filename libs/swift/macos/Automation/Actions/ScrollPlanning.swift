internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Processes
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [ANCESTRY]

    static func nearest<Found>(
        along chain: some Sequence<Result<AXUIElement, DomainError<WindowServerReason>>>, _ select: @escaping (AXUIElement) throws(DomainError<AutomationReason>) -> Found?
    ) throws(DomainError<AutomationReason>) -> Found? {
        try chain.lazy.map { link in Result { () throws(DomainError<AutomationReason>) in try select(DomainError<AutomationReason>.catching { try link.get() }) } }.first { found in
            switch found {
            case .success(.none): false
            case .success(.some), .failure: true
            }
        }.flatMap { found throws(DomainError<AutomationReason>) in try found.get() }
    }

    // --- [HIT_TESTING]

    static func window(
        holding sample: Input.Sample, of process: pid_t, among numbers: [CGWindowID], windowRecords: [WindowRecord], catalog: WindowCatalog, policy: ActionPolicy
    ) throws(DomainError<AutomationReason>) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let hit = { (serving: pid_t) throws(DomainError<AutomationReason>) -> AXUIElement? in
            let root = AXUIElementCreateApplication(serving)
            var found: AXUIElement?
            return switch unsafe AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found) {
            case .success: found
            case .noValue, .notImplemented: nil
            case let error: throw root.failure(error, reading: "element at \(sample)")
            }
        }
        let within = { (element: AXUIElement) throws(DomainError<AutomationReason>) -> AXUIElement? in try element.actualProcess.flatMap(hit) }
        func descend(from host: AXUIElement, depth: Int, seen: Set<AXUIElement>) throws(DomainError<AutomationReason>) -> AXUIElement? {
            try (depth > 0 ? host.elements(.children) : []).first { child in child.actualProcess != host.actualProcess && child.frame?.contains(point) == true }.flatMap(within).map {
                deeper throws(DomainError<AutomationReason>) in
                try (deeper.actualProcess == host.actualProcess || seen.contains(deeper) ? nil : descend(from: deeper, depth: depth - 1, seen: seen.union([deeper]))) ?? deeper
            }
        }
        let first = try hit(process)
        let start = try first.map { first throws(DomainError<AutomationReason>) in try first.actualProcess == process ? first : within(first) ?? first }
        let under = try start.map { start throws(DomainError<AutomationReason>) in try descend(from: start, depth: policy.hostDepth, seen: [start]) ?? start }
        let drawing = under?.drawingWindow(using: windowRecords)
        let presenting = first?.drawingWindowID
        let frame = under?.frame
        let candidates: [CGWindowID?] = [drawing, under?.drawingWindowID, presenting]
        let named: Bool = numbers.isEmpty || candidates.contains { (window: CGWindowID?) -> Bool in window.map { (number: CGWindowID) -> Bool in numbers.contains(number) } ?? false }
        let shown = (named ? drawing : nil).flatMap { drawing in
            InstanceState.Window.described(drawing, in: catalog).map { row in (number: drawing, owner: row.owner, element: under, host: presenting, frame: frame) }
        }
        return switch shown {
        case let shown?: shown
        case nil:
            switch InstanceState.Window.listed(in: catalog, of: process, where: { row in row.onScreen && (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point) }).first {
            case let row?: (row.number, process, under, row.number, frame)
            case nil:
                try InstanceState.Window.listed(in: catalog) { bar in bar.statusBar && bar.owner != process && bar.frame.contains(point) }.filter { bar throws(DomainError<AutomationReason>) in
                    try hit(bar.owner)?.actualProcess == process
                }.map { bar in (bar.number, bar.owner, nil, nil, nil) }.first
            }
        }
    }

    // --- [SCROLLING]

    private static let bars: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]

    func scrolled(
        _ mode: Scrolling, on session: ApplicationSession, windowRecords: [WindowRecord], catalog: WindowCatalog, policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?)? {
        let process = session.instance.process.pid
        return switch action {
        case .input(.wheel(let distance, let unit), let path, .none, _, _, _, _, _):
            try await session.perform(on: path.first?[case: \.element]) {
                aimed throws(DomainError<AutomationReason>) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?) in
                let scrolling = unit == .line && mode == .writing ? .reading : mode
                let reached = try path.first?[case: \.point].flatMap { sample throws(DomainError<AutomationReason>) in
                    try Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, catalog: catalog, policy: policy)
                }
                let under = (reached?.owner == process ? nil : reached?.element) ?? aimed ?? reached?.element
                let window = under?.drawingWindow(using: windowRecords)
                let asked = Self.bars.indices.filter { axis in distance[axis] != 0 }
                let area = try under.flatMap { under throws(DomainError<AutomationReason>) in
                    try Self.nearest(along: under.parentChain) { ancestor throws(DomainError<AutomationReason>) in
                        try Self.geometry(of: ancestor).flatMap { shape in
                            shape.span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true ? (element: ancestor, frame: shape.frame, span: shape.span) : nil
                        }
                    }
                }
                return try area.map { area throws(DomainError<AutomationReason>) in
                    let centered = (reached?.host == nil ? area.frame : nil).flatMap { frame in
                        InstanceState.Window.listed(in: catalog, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }.first?.number
                    }
                    let moving = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
                    let scrollers = try moving.map { axis throws(DomainError<AutomationReason>) in
                        try area.element.elements(Self.bars[axis]).first.flatMap { bar throws(DomainError<AutomationReason>) in
                            try bar.value(.value)?.number.map { before in (axis: axis, bar: bar, before: before) }
                        }
                    }.compactMap(\.self)
                    let pending = (scrollers.count == moving.count ? area.span : nil).map { span in
                        scrollers.map { scroller in (bar: scroller.bar, before: scroller.before, goal: (scroller.before - distance[scroller.axis] / span[scroller.axis]).clamped(to: 0...1)) }.filter {
                            scroller in scroller.goal != scroller.before
                        }
                    }
                    let writes = try (scrolling == .writing ? pending : nil).flatMap { pending throws(DomainError<AutomationReason>) in
                        try pending.map { scroller throws(DomainError<AutomationReason>) in try scroller.bar.settable(.value) }.allSatisfy(\.self) ? pending : nil
                    }
                    let moved = try writes.map { writes throws(DomainError<AutomationReason>) in
                        try writes.map { scroller throws(DomainError<AutomationReason>) in try scroller.bar.scroll(to: scroller.goal).map { after in after != scroller.before } ?? false }
                    }
                    let proof: StepOutcome.Proof? =
                        switch (pending?.isEmpty, moved?.contains(true)) {
                        case (true?, _): .scrollLimit
                        case (_, true?): .value
                        case (_, false?): throw .init(subject: "scroll bars of \(aimed?.diagnosticName ?? "process \(process)")", reason: .readBack(nil))
                        case (false?, nil), (nil, _): nil
                        }
                    let report = { () throws(DomainError<AutomationReason>) -> StepOutcome.Scrolled in
                        let values = try Self.bars.map { attribute throws(DomainError<AutomationReason>) in try area.element.elements(attribute).first?.value(.value)?.number }
                        let list = try area.element.elements(.contents).map { document throws(DomainError<AutomationReason>) in (document: document, rows: try document.elements(.visibleRows)) }.first
                        { listed in !listed.rows.isEmpty }
                        let total: CFIndex? = list.flatMap { list in
                            var count: CFIndex = 0
                            return unsafe AXUIElementGetAttributeValueCount(list.document, NSAccessibility.Attribute.rows.rawValue as CFString, &count) == .success ? count : nil
                        }
                        let rows = try (list?.rows ?? []).map { row throws(DomainError<AutomationReason>) -> StepOutcome.Scrolled.Row? in
                            let placed = try row.element().element
                            return switch (placed.values[.index]?.number, placed.frame.map { frame in area.frame?.intersects(frame) ?? true } ?? true) {
                            case (let index?, true): StepOutcome.Scrolled.Row(index: Int(index), label: try Self.label(of: row, read: placed, within: policy.rowSearchBudget)?.text)
                            case (nil, _), (_, false): nil
                            }
                        }.compactMap(\.self)
                        return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: total, showing: rows)
                    }
                    let scrolled: StepOutcome.Scrolled? =
                        switch (scrolling, proof) {
                        case (.reading, _), (.writing, nil): nil
                        case (.reporting, _), (.writing, _?): try report()
                        }
                    return (window, reached?.host ?? centered, scrollers.map(\.before), proof, scrolled)
                } ?? (window, reached?.host, [], nil, nil)
            }
        case .arrange, .press, .set, .select, .replace, .input: nil
        }
    }

    static func reach(
        _ element: AXUIElement?, at ref: Int, revealing: Bool
    ) throws(DomainError<AutomationReason>) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let element =
            switch element {
            case let element?: element
            case nil: throw DomainError<AutomationReason>(subject: "ref \(ref)", reason: .notOpen(nearest: []))
            }
        let refusal = { (answer: AXError, subject: String, refusing: AXUIElement) in
            StepOutcome.Attempt(route: .accessibility, failure: DomainError<AutomationReason>(answer, subject: subject, process: refusing.process, call: .action))
        }
        let revealed = try element.frame.flatMap { aimed throws(DomainError<AutomationReason>) in
            try nearest(along: element.parentChain.dropFirst()) { ancestor throws(DomainError<AutomationReason>) in
                try geometry(of: ancestor).flatMap { shape in
                    shape.frame.flatMap { frame in shape.span.flatMap { span in frame.contains(CGPoint(x: aimed.midX, y: aimed.midY)) ? nil : (element: ancestor, frame: frame, span: span) } }
                }
            }.map { area throws(DomainError<AutomationReason>) in
                let shown = area.element.parameterized(.scrollToShowDescendant, element).answer
                let origin = SIMD2<Double>(area.frame.minX, area.frame.minY)
                let size = SIMD2<Double>(area.frame.width, area.frame.height)
                let center = SIMD2<Double>(aimed.midX, aimed.midY)
                let tried: [StepOutcome.Attempt] =
                    switch shown {
                    case .success, .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported: []
                    case let answer: [refusal(answer, "\(NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue) of \(area.element.diagnosticName)", area.element)]
                    }
                let moved = try bars.indices.map { axis throws(DomainError<AutomationReason>) in
                    try area.element.elements(bars[axis]).first.flatMap { bar throws(DomainError<AutomationReason>) -> Double? in
                        switch (shown, area.span[axis] > 0) {
                        case (.success, _): try bar.value(.value)?.number
                        case (_, true):
                            try bar.value(.value)?.number.flatMap { value throws(DomainError<AutomationReason>) in
                                try bar.scroll(to: ((center[axis] - origin[axis] + value * area.span[axis] - size[axis] / 2) / area.span[axis]).clamped(to: 0...1))
                            }
                        case (_, false): nil
                        }
                    }
                }
                return (tried: tried, scrolled: moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil)
            }
        }
        let values =
            switch element.attributes([.activationPoint, .position, .size]) {
            case (.success, let values): values
            case (let answer, _): throw element.failure(answer, reading: "position")
            }
        let point =
            switch values[.activationPoint]?.point ?? values.frame.map({ frame in CGPoint(x: frame.midX, y: frame.midY) }) {
            case let point?: point
            case nil: throw DomainError<AutomationReason>(subject: "position of \(element.diagnosticName)", reason: .absent)
            }
        let alternate: NSAccessibility.Action? = try (revealing ? element.offers(.showAlternateUI) : false) ? .showAlternateUI : nil
        let refused = alternate.map { action in (action, element.performAction(action)) }.flatMap { action, answer in
            answer == .success ? nil : refusal(answer, "\(action.rawValue) on \(element.diagnosticName)", element)
        }
        return (Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil), element.drawingWindowID, (revealed?.tried ?? []) + [refused].compactMap(\.self), revealed?.scrolled)
    }

    private static func geometry(of element: AXUIElement) throws(DomainError<AutomationReason>) -> (frame: CGRect?, span: SIMD2<Double>?)? {
        switch element.role == .scrollArea ? element.attributes([.position, .size, .contentSize]) : nil {
        case .none: nil
        case .some((.success, let values)):
            (values.frame, values[.contentSize]?.size.flatMap { content in values.frame.map { frame in SIMD2<Double>(content.width - frame.width, content.height - frame.height) } })
        case .some((let answer, _)): throw element.failure(answer, reading: "attributes")
        }
    }

    private static func label(of row: AXUIElement, read placed: AccessibilityElement, within budget: Int) throws(DomainError<AutomationReason>) -> Control.Label? {
        switch placed.label(recognized: nil) {
        case let label?: label
        case nil:
            try sequence(state: (pending: Array(row.elements(.children).reversed()), seen: Set([row]))) { state -> Result<Control.Label?, DomainError<AutomationReason>>? in
                state.pending.popLast().map { next in
                    Result { () throws(DomainError<AutomationReason>) in
                        state.seen.insert(next)
                        let label = try next.element().element.label(recognized: nil)
                        let children = try (label == nil ? next.elements(.children) : []).filter { child in !state.seen.contains(child) }
                        state.pending.append(contentsOf: children.reversed())
                        return label
                    }
                }
            }.prefix(max(budget - 1, 0)).first { found in found != .success(nil) }.flatMap { found throws(DomainError<AutomationReason>) in try found.get() }
        }
    }
}
