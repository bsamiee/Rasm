internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [HIT_TESTING]

    static func window(
        holding sample: Input.Sample,
        of process: pid_t,
        among numbers: [CGWindowID],
        windowRecords: [WindowRecord],
        catalog: WindowCatalog,
        policy: ActionPolicy,
    ) throws(DomainError<AutomationReason>) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let hit = { (root: AXUIElement) throws(DomainError<AutomationReason>) -> AXUIElement? in
            var found: AXUIElement?
            let answer: AXError = unsafe AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
            return switch answer {
                case .success: found
                case .noValue, .notImplemented: nil
                case let error: throw root.failure(error, reading: "element at \(sample)")
            }
        }
        let within = { (element: AXUIElement) throws(DomainError<AutomationReason>) -> AXUIElement? in
            try element.actualProcess.flatMap { (serving: pid_t) throws(DomainError<AutomationReason>) -> AXUIElement? in try hit(AXUIElement.application(for: serving)) }
        }
        let first: AXUIElement? = try hit(AXUIElement.application(for: process))
        let entered: AXUIElement? = try first.flatMap { first throws(DomainError<AutomationReason>) -> AXUIElement? in try first.actualProcess == process ? nil : within(first) }
        let start: AXUIElement? = entered ?? first
        var currentHost = start
        var under = start
        var seen: Set<AXUIElement> = start.map { [$0] } ?? []
        for _ in 0..<max(0, policy.hostDepth) {
            guard let host = currentHost else { break }
            let served: [AXUIElement] = try host.elements(.children).filter { child in child.actualProcess != host.actualProcess }
            let deeper: AXUIElement? = try served.lazy.first(where: { child in child.frame?.contains(point) == true }).flatMap { child throws(DomainError<AutomationReason>) in try within(child) }
            under = deeper ?? under
            currentHost = deeper.flatMap { candidate in candidate.actualProcess != host.actualProcess && seen.insert(candidate).inserted ? candidate : nil }
        }
        let drawing: CGWindowID? = under?.drawingWindow(using: windowRecords)
        let presenting: CGWindowID? = first?.drawingWindowID
        let described: InstanceState.Window? = try drawing.flatMap { drawing throws(DomainError<AutomationReason>) -> InstanceState.Window? in
            try InstanceState.Window.all(.optionIncludingWindow, catalog: catalog, relativeTo: drawing).first
        }
        let candidates: [CGWindowID?] = [drawing, under?.drawingWindowID, presenting]
        let named: Bool = numbers.isEmpty || candidates.contains { window in window.map(numbers.contains) == true }
        let frame: CGRect? = under?.frame
        if let drawing, let described, named { return (drawing, described.owner, under, presenting, frame) }
        let own: CGWindowID? = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog, of: process).first { row in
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
    ) throws(DomainError<AutomationReason>) -> (element: AXUIElement, frame: CGRect?, content: CGSize?, span: SIMD2<Double>?)? {
        for link in element.parentChain.dropFirst(skipSelf ? 1 : 0) {
            let ancestor: AXUIElement = try DomainError<AutomationReason>.mapping(link.get())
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
        policy: ActionPolicy,
    ) throws(DomainError<AutomationReason>) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let reached: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? = try sample.flatMap { sample throws(DomainError<AutomationReason>) in
            try Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, catalog: catalog, policy: policy)
        }
        let deep: AXUIElement? = reached.flatMap { reached in reached.owner != process ? reached.element : nil }
        let under: AXUIElement? = deep ?? aimed ?? reached?.element
        let window: CGWindowID? = under?.drawingWindow(using: windowRecords)
        let asked: [Int] = scrollBarAttributes.indices.filter { axis in distance[axis] != 0 }
        let area = try under.flatMap { under throws(DomainError<AutomationReason>) in
            try scrollArea(from: under) { _, _, span in span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true }
        }
        guard let area else { return (window, reached?.host, [], nil, [], nil) }
        let host: CGWindowID? =
            if let hosting = reached?.host { hosting } else {
                try area.frame.flatMap { (frame: CGRect) throws(DomainError<AutomationReason>) -> CGWindowID? in
                    let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog, of: process)
                    return rows.first { row in row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }?.number
                }
            }
        func rowLabel(startingFrom row: AXUIElement) throws(DomainError<AutomationReason>) -> Control.Label? {
            var pending = Array(try row.elements(.children).reversed())
            var seen: Set<AXUIElement> = [row]
            while seen.count < policy.rowSearchBudget, let next = pending.popLast() {
                guard seen.insert(next).inserted else { continue }
                if let label = try next.element().element.rowLabel(over: [], in: [:]) { return label }
                pending.append(contentsOf: try next.elements(.children).reversed())
            }
            return nil
        }
        let showing = { () throws(DomainError<AutomationReason>) -> StepOutcome.Scrolled? in
            guard scrolling != .reading else { return nil }
            let values: [Double?] = try scrollBarAttributes.map { attribute throws(DomainError<AutomationReason>) in try area.element.elements(attribute).first?.value(.value)?.number }
            let documents: [(document: AXUIElement, rows: [AXUIElement])] = try area.element.elements(.contents).map {
                (document: AXUIElement) throws(DomainError<AutomationReason>) -> (document: AXUIElement, rows: [AXUIElement]) in (document, try document.elements(.visibleRows))
            }
            let list: (rows: [AXUIElement], total: Int?)? = documents.first { entry in !entry.rows.isEmpty }.map { entry in
                var total: CFIndex = 0
                let answer: AXError = unsafe AXUIElementGetAttributeValueCount(entry.document, NSAccessibility.Attribute.rows.rawValue as CFString, &total)
                return (rows: entry.rows, total: answer == .success ? total : nil)
            }
            let rows: [StepOutcome.Scrolled.Row] = try (list?.rows ?? []).map { row throws(DomainError<AutomationReason>) -> StepOutcome.Scrolled.Row? in
                let placed: AccessibilityElement = try row.element().element
                let index: Int? = placed.values[.index]?.number.map(Int.init)
                guard let index, placed.frame.map({ frame in area.frame?.intersects(frame) ?? true }) ?? true else { return nil }
                let direct = placed.rowLabel(over: [], in: [:])
                let label: Control.Label? =
                    if let direct { direct } else { try rowLabel(startingFrom: row) }
                return StepOutcome.Scrolled.Row(index: index, label: label?.text)
            }.compactMap(\.self)
            return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: list?.total, showing: rows)
        }
        let moving: [Int] = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
        let scrollers: [(axis: Int, bar: AXUIElement, before: Double)] = try moving.map { axis throws(DomainError<AutomationReason>) -> (axis: Int, bar: AXUIElement, before: Double)? in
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
        let settable: [Bool] = try (scrolling == .writing ? pending : []).map { axis throws(DomainError<AutomationReason>) in try axis.bar.settable(.value) }
        guard scrolling == .writing, settable.allSatisfy(\.self) else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let moved: [Bool] = try pending.map { axis throws(DomainError<AutomationReason>) in
            let answer: AXError = axis.bar.writeAttribute(.value, value: axis.goal as NSNumber)
            guard answer == .success else {
                throw DomainError<AutomationReason>(answer, subject: "scroll bar of \(axis.bar.diagnosticName)", process: axis.bar.process, call: .action)
            }
            let after: Double? = try axis.bar.value(.value)?.number
            return after.map { after in after != axis.before } ?? false
        }
        guard moved.contains(true) else { throw DomainError<AutomationReason>(subject: "scroll bars of \(aimed?.diagnosticName ?? "process \(process)")", reason: .readBack(nil)) }
        return (window, host, position, .value, [], try showing())
    }

    static func reach(
        _ element: AXUIElement?,
        at ref: Int,
        revealing: Bool,
    ) throws(DomainError<AutomationReason>) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        guard let element else { throw DomainError<AutomationReason>(subject: "ref \(ref)", reason: .notOpen(nearest: [])) }
        let aimed: CGRect? = element.frame
        let foundArea = try aimed.flatMap { aimed throws(DomainError<AutomationReason>) -> (element: AXUIElement, frame: CGRect, content: CGSize)? in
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
                try scrollDescendantIntoView(element: element, aimed: aimed, in: area)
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
            throw DomainError<AutomationReason>(subject: "position of \(element.diagnosticName)", reason: .absent)
        }
        let tried: [StepOutcome.Attempt] =
            revealed == .success
            ? []
            : [
                StepOutcome.Attempt(
                    route: .accessibility,
                    failure: DomainError<AutomationReason>(
                        revealed,
                        subject: "\(NSAccessibility.Action.showAlternateUI.rawValue) on \(element.diagnosticName)",
                        process: element.process,
                        call: .action,
                    ),
                )
            ]
        return (Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil), element.drawingWindowID, descended + tried, scrolled)
    }

    private static func scrollDescendantIntoView(
        element: AXUIElement,
        aimed: CGRect,
        in area: (element: AXUIElement, frame: CGRect, content: CGSize),
    ) throws(DomainError<AutomationReason>) -> ([StepOutcome.Attempt], StepOutcome.Scrolled?) {
        let showResult: (answer: AXError, value: CFTypeRef?) = area.element.parameterized(.scrollToShowDescendant, element)
        let refusal: DomainError<AutomationReason>? =
            switch showResult.answer {
                case .success, .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported: nil
                case let answer:
                    DomainError<AutomationReason>(
                        answer,
                        subject: "\(NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue) of \(area.element.diagnosticName)",
                        process: area.element.process,
                        call: .action,
                    )
            }
        let attempt = refusal.map { failure in [StepOutcome.Attempt(route: .accessibility, failure: failure)] } ?? []
        let moved: [Double?] = try scrollBarAttributes.indices.map { axis throws(DomainError<AutomationReason>) -> Double? in
            guard let bar = try area.element.elements(scrollBarAttributes[axis]).first else { return nil }
            guard showResult.answer != .success else { return try bar.value(.value)?.number }
            let (start, size, extent, center): (Double, Double, Double, Double) =
                axis == 0 ? (area.frame.minX, area.frame.width, area.content.width, aimed.midX) : (area.frame.minY, area.frame.height, area.content.height, aimed.midY)
            guard extent > size, let value = try bar.value(.value)?.number else { return nil }
            let goal: Double = min(max((center - start + value * (extent - size) - size / 2) / (extent - size), 0), 1)
            let answer: AXError = bar.writeAttribute(.value, value: goal as NSNumber)
            guard answer == .success else {
                throw DomainError<AutomationReason>(answer, subject: "scroll bar of \(bar.diagnosticName)", process: bar.process, call: .action)
            }
            return try bar.value(.value)?.number
        }
        let scrolled = moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil
        return (attempt, scrolled)
    }
}
