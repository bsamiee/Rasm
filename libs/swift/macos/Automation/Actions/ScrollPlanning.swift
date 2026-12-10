import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
import CoreGraphics
import Foundation
import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let maxHostDepth: Int = 16

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [HIT_TESTING]

    static func window(
        holding sample: Input.Sample,
        of process: pid_t,
        among numbers: [CGWindowID],
        windowRecords: [WindowRecord],
        catalog: WindowCatalog,
    ) throws(AutomationError) -> HitTarget? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let hit = { (root: AXUIElement) throws(AutomationError) -> AXUIElement? in
            var found: AXUIElement?
            let answer: AXError = unsafe AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
            return switch answer {
                case .success: found
                case .noValue, .notImplemented: nil
                case let error: throw root.failure(error, reading: "element at \(sample)")
            }
        }
        let within = { (element: AXUIElement) throws(AutomationError) -> AXUIElement? in
            try element.actualProcess.flatMap { (serving: pid_t) throws(AutomationError) -> AXUIElement? in try hit(AXUIElement.application(for: serving)) }
        }
        let first: AXUIElement? = try hit(AXUIElement.application(for: process))
        let entered: AXUIElement? = try first.flatMap { first throws(AutomationError) -> AXUIElement? in try first.actualProcess == process ? nil : within(first) }
        let start: AXUIElement? = entered ?? first
        func descend(host: AXUIElement?, under: AXUIElement?, seen: Set<AXUIElement>, depth: Int) throws(AutomationError) -> AXUIElement? {
            guard let host, depth < maxHostDepth else { return under }
            let served: [AXUIElement] = try host.elements(.children).filter { child in child.actualProcess != host.actualProcess }
            let deeper: AXUIElement? = try served.lazy.first(where: { child in child.frame?.contains(point) == true }).flatMap { child throws(AutomationError) in try within(child) }
            let nextUnder = deeper ?? under
            var nextSeen = seen
            let nextHost = deeper.flatMap { candidate in candidate.actualProcess != host.actualProcess && nextSeen.insert(candidate).inserted ? candidate : nil }
            return try descend(host: nextHost, under: nextUnder, seen: nextSeen, depth: depth + 1)
        }
        let under: AXUIElement? = try descend(host: start, under: start, seen: start.map { [$0] } ?? [], depth: 0)
        let drawing: CGWindowID? = under?.drawingWindow(using: windowRecords)
        let presenting: CGWindowID? = first?.drawingWindowID
        let described: InstanceState.Window? = try drawing.flatMap { drawing throws(AutomationError) -> InstanceState.Window? in
            try InstanceState.Window.all(.optionIncludingWindow, relativeTo: drawing, catalog: catalog).first
        }
        let candidates: [CGWindowID?] = [drawing, under?.drawingWindowID, presenting]
        let named: Bool = numbers.isEmpty || candidates.contains { window in window.map(numbers.contains) == true }
        let frame: CGRect? = under?.frame
        if let drawing, let described, named { return (drawing, described.owner, under, presenting, frame) }
        let own: CGWindowID? = try InstanceState.Window.all(.optionOnScreenOnly, of: process, catalog: catalog).first { row in
            (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point)
        }?.number
        if let own { return (own, process, under, own, frame) }
        let bars = try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll, catalog: catalog))
            .filter { bar in bar.owner != process && bar.frame.contains(point) }
        for bar in bars where try hit(AXUIElement.application(for: bar.owner))?.actualProcess == process {
            return (bar.number, bar.owner, nil, nil, nil)
        }
        return nil
    }

    // --- [SCROLLING]

    private static let scrollBarAttributes: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]

    private static func scrollArea(
        from element: AXUIElement,
        skipSelf: Bool = false,
        matching: (CGRect?, CGSize?, SIMD2<Double>?) -> Bool,
    ) throws(AutomationError) -> (element: AXUIElement, frame: CGRect?, content: CGSize?, span: SIMD2<Double>?)? {
        for link in element.ancestorChain.dropFirst(skipSelf ? 1 : 0) {
            let ancestor: AXUIElement = try link.get()
            guard ancestor.role == .scrollArea else { continue }
            let read = ancestor.attributes([.position, .size, .contentSize])
            guard read.answer == .success else { throw ancestor.failure(read.answer, reading: "attributes") }
            let frame: CGRect? = read.values.frame
            let content: CGSize? = read.values[.contentSize]?.size
            let span: SIMD2<Double>? = content.flatMap { content in frame.map { frame in SIMD2(content.width - frame.width, content.height - frame.height) } }
            if matching(frame, content, span) { return (ancestor, frame, content, span) }
        }
        return nil
    }

    static func scroll(
        _ aimed: AXUIElement?,
        at sample: Input.Sample?,
        of process: pid_t,
        by distance: SIMD2<Double>,
        scrolling: Scrolling,
        windowRecords: [WindowRecord],
        catalog: WindowCatalog,
    ) throws(AutomationError) -> Scroll {
        let reached: HitTarget? = try sample.flatMap { sample throws(AutomationError) in
            try Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, catalog: catalog)
        }
        let deep: AXUIElement? = reached.flatMap { reached in reached.owner != process ? reached.element : nil }
        let under: AXUIElement? = deep ?? aimed ?? reached?.element
        let window: CGWindowID? = under?.drawingWindow(using: windowRecords)
        let asked: [Int] = scrollBarAttributes.indices.filter { axis in distance[axis] != 0 }
        let area = try under.flatMap { under throws(AutomationError) in
            try scrollArea(from: under) { _, _, span in span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true }
        }
        guard let area else { return (window, reached?.host, [], nil, [], nil) }
        let host: CGWindowID? =
            if let hosting = reached?.host { hosting } else {
                try area.frame.flatMap { (frame: CGRect) throws(AutomationError) -> CGWindowID? in
                    let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process, catalog: catalog)
                    return rows.first { row in row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }?.number
                }
            }
        func rowLabel(pending: [AXUIElement], seen: Set<AXUIElement>) throws(AutomationError) -> Control.Label? {
            guard seen.count < maxStepIterations, let next = pending.last else { return nil }
            let rest = Array(pending.dropLast())
            var nextSeen = seen
            guard nextSeen.insert(next).inserted else { return try rowLabel(pending: rest, seen: nextSeen) }
            if let label = try next.element().element.rowLabel(over: [], in: [:]) { return label }
            let children = try next.elements(.children).reversed()
            return try rowLabel(pending: rest + children, seen: nextSeen)
        }
        let showing = { () throws(AutomationError) -> StepOutcome.Scrolled? in
            guard scrolling != .reading else { return nil }
            let values: [Double?] = try scrollBarAttributes.map { attribute throws(AutomationError) in try area.element.elements(attribute).first?.value(.value)?.number }
            let documents: [(document: AXUIElement, rows: [AXUIElement])] = try area.element.elements(.contents).map {
                (document: AXUIElement) throws(AutomationError) -> (document: AXUIElement, rows: [AXUIElement]) in (document, try document.elements(.visibleRows))
            }
            let list: (rows: [AXUIElement], total: Int?)? = documents.first { entry in !entry.rows.isEmpty }.map { entry in
                var total: CFIndex = 0
                let answer: AXError = unsafe AXUIElementGetAttributeValueCount(entry.document, NSAccessibility.Attribute.rows.rawValue as CFString, &total)
                return (rows: entry.rows, total: answer == .success ? total : nil)
            }
            let rows: [StepOutcome.Scrolled.Row] = try (list?.rows ?? []).map { row throws(AutomationError) -> StepOutcome.Scrolled.Row? in
                let placed: Element = try row.element().element
                let index: Int? = placed.values[.index]?.number.map(Int.init)
                guard let index, placed.frame.map({ frame in area.frame?.intersects(frame) ?? true }) ?? true else { return nil }
                let direct = placed.rowLabel(over: [], in: [:])
                let label: Control.Label? =
                    if let direct { direct } else { try rowLabel(pending: Array(row.elements(.children).reversed()), seen: [row]) }
                return StepOutcome.Scrolled.Row(index: index, label: label?.text)
            }.compactMap(\.self)
            return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: list?.total, showing: rows)
        }
        let moving: [Int] = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
        let scrollers: [(axis: Int, bar: AXUIElement, before: Double)] = try moving.map { axis throws(AutomationError) -> (axis: Int, bar: AXUIElement, before: Double)? in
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
        let settable: [Bool] = try (scrolling == .writing ? pending : []).map { axis throws(AutomationError) in try axis.bar.settable(.value) }
        guard scrolling == .writing, settable.allSatisfy(\.self) else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let moved: [Bool] = try pending.map { axis throws(AutomationError) in
            let answer: AXError = axis.bar.writeAttribute(.value, value: axis.goal as NSNumber)
            let after: Double? = try answer == .success ? axis.bar.value(.value)?.number : nil
            return after.map { after in after != axis.before } ?? false
        }
        guard moved.contains(true) else { throw AutomationError(subject: "scroll bars of \(aimed?.diagnosticName ?? "process \(process)")", reason: .readBack(nil)) }
        return (window, host, position, .value, [], try showing())
    }

    static func reach(
        _ element: AXUIElement?,
        at ref: Int,
        revealing: Bool,
    ) throws(AutomationError) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        guard let element else { throw AutomationError(subject: "ref \(ref)", reason: .notOpen(nearest: [])) }
        let aimed: CGRect? = element.frame
        let foundArea = try aimed.flatMap { aimed throws(AutomationError) -> (element: AXUIElement, frame: CGRect, content: CGSize)? in
            guard
                let area = try scrollArea(
                    from: element,
                    skipSelf: true,
                    matching: { frame, content, _ in
                        guard let frame, content != nil else { return false }
                        return !frame.contains(CGPoint(x: aimed.midX, y: aimed.midY))
                    },
                ), let frame = area.frame, let content = area.content
            else { return nil }
            return (area.element, frame, content)
        }
        let (descended, scrolled): ([StepOutcome.Attempt], StepOutcome.Scrolled?) =
            if let aimed, let area = foundArea {
                try { () throws(AutomationError) -> ([StepOutcome.Attempt], StepOutcome.Scrolled?) in
                    let showResult: (answer: AXError, value: CFTypeRef?) = area.element.parameterized(.scrollToShowDescendant, element)
                    let refusal: AutomationError? =
                        switch showResult.answer {
                            case .success, .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported: nil
                            case let answer:
                                AutomationError(
                                    answer,
                                    subject: "\(NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue) of \(area.element.diagnosticName)",
                                    process: area.element.process,
                                    call: .action,
                                )
                        }
                    let attempt = refusal.map { failure in [StepOutcome.Attempt(route: .accessibility, failure: failure)] } ?? []
                    let moved: [Double?] = try scrollBarAttributes.indices.map { axis throws(AutomationError) -> Double? in
                        guard let bar = try area.element.elements(scrollBarAttributes[axis]).first else { return nil }
                        guard showResult.answer != .success else { return try bar.value(.value)?.number }
                        let (start, size, extent, center): (Double, Double, Double, Double) =
                            axis == 0 ? (area.frame.minX, area.frame.width, area.content.width, aimed.midX) : (area.frame.minY, area.frame.height, area.content.height, aimed.midY)
                        guard extent > size, let value = try bar.value(.value)?.number else { return nil }
                        let goal: Double = min(max((center - start + value * (extent - size) - size / 2) / (extent - size), 0), 1)
                        let answer: AXError = bar.writeAttribute(.value, value: goal as NSNumber)
                        return answer == .success ? try bar.value(.value)?.number : nil
                    }
                    let scrolled = moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil
                    return (attempt, scrolled)
                }()
            } else {
                ([], nil)
            }
        let read = element.attributes([.activationPoint, .position, .size])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "position") }
        let frame: CGRect? = read.values.frame
        let offered: (answer: AXError, actions: [NSAccessibility.Action]) = revealing ? element.actions() : (.success, [])
        let alternate: Bool = try element.answered(offered.answer, offered.actions, reading: "actions")?.contains(.showAlternateUI) == true
        let revealed: AXError = alternate ? element.performAction(.showAlternateUI) : .success
        guard let point = read.values[.activationPoint]?.point ?? frame.map({ frame in CGPoint(x: frame.midX, y: frame.midY) }) else {
            throw AutomationError(subject: "position of \(element.diagnosticName)", reason: .absent)
        }
        let tried: [StepOutcome.Attempt] =
            revealed == .success
            ? []
            : [
                StepOutcome.Attempt(
                    route: .accessibility,
                    failure: AutomationError(revealed, subject: "\(NSAccessibility.Action.showAlternateUI.rawValue) on \(element.diagnosticName)", process: element.process, call: .action),
                )
            ]
        return (Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil), element.drawingWindowID, descended + tried, scrolled)
    }
}
