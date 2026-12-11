internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Errors
internal import Foundation
internal import KeyLayout
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [PLANNING]

    func plan(
        on element: AXUIElement?,
        presented: Bool,
        catalog: WindowCatalog,
        connectionID: Int32,
        policy: ActionPolicy,
        timeout: Duration,
        workAreas: [Display.WorkArea] = [],
        windowRecords: [WindowRecord] = [],
        beforeFrameWrite: (CGWindowID) -> CGRect? = { _ in nil },
        recordFrame: (CGWindowID, CGRect, CGRect) -> Void = { _, _, _ in },
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        guard let element else { throw DomainError<AutomationReason>(subject: action.ref.map { ref in "ref \(ref)" } ?? description, reason: .notOpen(nearest: [])) }
        let accessible: Bool = from.map { kind in kind == .accessibility } ?? true
        let initialRead = try element.element()
        let initialWindow = initialRead.element.window ?? element.drawingWindowID
        let secure: Bool =
            switch action {
                case .press: false
                case .arrange, .set, .select, .replace, .input: try initialRead.element.subrole == .secureTextField ? !element.settable(.value) : false
            }
        guard !secure else { throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .secureField) }
        if case .set(_, .rect(let frame)) = action {
            guard initialRead.element.values[.enabled]?.bool != false else { throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .disabled) }
            let before = element.frame
            let role = initialRead.element.role
            let window = role == .window ? element.drawingWindow(using: windowRecords) : nil
            let initial = window.flatMap(beforeFrameWrite) ?? before
            guard let targetWindow = window ?? initialWindow else {
                throw DomainError<AutomationReason>(subject: "window of \(element.diagnosticName)", reason: .absent)
            }
            let after = try await Self.applyFrame(frame, to: targetWindow, on: element, from: before, role: role, workAreas: workAreas, connectionID: connectionID, policy: policy.frameWrite)
            if let window, let initial { recordFrame(window, initial, after) }
            return (initialWindow, .proven(.value), [])
        }
        let point: CGPoint? = initialRead.element.activation ?? initialRead.element.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
        let sample: Input.Sample? = point.map { point in Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil) }
        let answering: pid_t? = element.process
        let drawn: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? =
            try initialWindow == nil
            ? answering.flatMap { process throws(DomainError<AutomationReason>) in
                try sample.flatMap { sample throws(DomainError<AutomationReason>) in
                    try Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, catalog: catalog, policy: policy)
                }
            }
            : nil
        let hosted: Bool = drawn.map { drawn in drawn.owner != answering } == true
        let resolvedWindow = initialWindow ?? drawn?.number
        let read: (element: AccessibilityElement, handles: [AXUIElement]) = (
            AccessibilityElement(
                id: initialRead.element.id,
                values: initialRead.element.values,
                actions: initialRead.element.actions,
                window: resolvedWindow,
                descriptions: initialRead.element.descriptions,
                settable: initialRead.element.settable,
                rows: initialRead.element.rows,
            ),
            initialRead.handles,
        )
        let drawing: CGWindowID? = drawn?.number ?? element.drawingWindow(using: windowRecords)
        let click: Result<ExecutionPlan, DomainError<AutomationReason>> =
            switch (sample, drawing) {
                case (.some(let sample), .some(let number)):
                    .success(
                        .posting(
                            route: .window(number: number),
                            inputs: [Input(contact: .button(.left), path: [sample], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)],
                            readBack: .change,
                        )
                    )
                case (.some(let sample), .none): .failure(DomainError<AutomationReason>(subject: "window at \(sample)", reason: .absent))
                case (.none, _): .failure(DomainError<AutomationReason>(subject: "position of \(element.diagnosticName)", reason: .absent))
            }
        let unpressable: Bool =
            switch action {
                case .press(_, NSAccessibility.Action.press): accessible && !read.element.actions.contains(.press) && read.element.role != .row
                case .arrange, .press, .set, .select, .replace, .input: false
            }
        let pressable: [AXUIElement] = try (unpressable ? element.elements(.children) : []).filter { (child: AXUIElement) throws(DomainError<AutomationReason>) -> Bool in
            let offered: (answer: AXError, actions: [NSAccessibility.Action]) = child.actions()
            return try child.answered(offered.answer, offered.actions, reading: "actions")?.contains(.press) == true
        }
        switch (action, read.element.values[.enabled]?.bool) {
            case (.press, false), (.set, false), (.select, false), (.replace, false): throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .disabled)
            case (.press, _) where presented: return (read.element.window, .proven(.change), [])
            case (.press, _) where pressable.count == 1:
                let inner: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) = try await plan(
                    on: pressable[0],
                    presented: presented,
                    catalog: catalog,
                    connectionID: connectionID,
                    policy: policy,
                    timeout: timeout,
                    windowRecords: windowRecords,
                )
                guard case .opening(let opening) = inner.plan else { return inner }
                let answer = try await ApplicationSession.press(pressable[0], action: opening, within: timeout)
                guard answer == .success else { throw DomainError<AutomationReason>(answer, subject: opening.rawValue, process: pressable[0].process, call: .action) }
                return (inner.window ?? read.element.window, .answered(.change), [])
            case (.press, _) where pressable.count > 1:
                throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .unmatched(SearchError(subject: "item", query: nil, candidates: pressable.map(\.diagnosticName))))
            case (.press(_, NSAccessibility.Action.press), _) where hosted: return try (read.element.window, click.get(), [])
            case (.press(_, let action), _)
            where action == .showMenu || accessible && action == .press && read.element.actions.contains(action) && read.element.opensPopup:
                return (read.element.window, .opening(action: action), [])
            case (.press(_, NSAccessibility.Action.press), _) where accessible && read.element.role == .row && !read.element.actions.contains(.press):
                return try select(element, read: read, click: click)
            case (.press(_, let action), _) where accessible || action != .press:
                let named: NSAccessibility.Action? =
                    read.element.actions.contains(action) ? action : read.element.descriptions.first { _, text in text == action.rawValue }?.key
                let answer: AXError = named.map { named in element.performAction(named) } ?? .actionUnsupported
                let refusal = DomainError<AutomationReason>(answer, subject: action.rawValue, process: answering, call: .action)
                switch (answer, action == .press, click) {
                    case (.success, _, _): return (read.element.window, .proven(.accepted), [])
                    case (.actionUnsupported, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (.actionUnsupported, _, _):
                        let taken: [String] = read.element.actions.filter { held in held != named }.map(\.rawValue)
                        throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .unmatched(SearchError(subject: "action", query: action.rawValue, candidates: taken)))
                    case (.failure, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (_, _, _): throw refusal
                }
            case (.press, _): return try (read.element.window, click.get(), [])
            case (.arrange, _): throw DomainError<AutomationReason>(subject: description, reason: .refused)
            case (.set(let ref, let value), _):
                return try await assign(
                    value,
                    to: element,
                    at: ref,
                    read: read,
                    click: click,
                    presented: presented,
                    accessible: accessible,
                    catalog: catalog,
                    connectionID: connectionID,
                    windowRecords: windowRecords,
                    policy: policy,
                    timeout: timeout,
                )
            case (.select(_, let range), _): return try select(range, in: element, read: read, replacing: nil)
            case (.replace(_, let range, let text), _): return try select(range, in: element, read: read, replacing: text)
            case (.input(let contact, _, _, let hold, let modifiers, let schedule, let edges, _), _):
                let typed = Input(contact: contact, path: [], hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
                return try aim([typed], at: element, read: read, click: click, accessible: accessible, readBack: ReadBack(contact: contact, edges: edges))
        }
    }

    // --- [CONTROL_ACTIONS]

    private func select(
        _ row: AXUIElement,
        read: (element: AccessibilityElement, handles: [AXUIElement]),
        click: Result<ExecutionPlan, DomainError<AutomationReason>>,
    ) throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let selecting: [NSAccessibility.Attribute] = [.selectedRows, .selectedChildren, .selectedCells]
        let findOwner = { () throws(DomainError<AutomationReason>) -> (element: AXUIElement, listed: [NSAccessibility.Attribute])? in
            for link in row.parentChain.dropFirst() {
                let ancestor: AXUIElement = try DomainError<AutomationReason>.mapping(link.get())
                let attributeResult = ancestor.attributeNames()
                guard attributeResult.answer == .success else { throw ancestor.failure(attributeResult.answer, reading: "attributes") }
                let names = Set(attributeResult.names)
                let listed = selecting.filter(names.contains)
                if !listed.isEmpty { return (ancestor, listed) }
            }
            return nil
        }
        let owner: (element: AXUIElement, listed: [NSAccessibility.Attribute])? = try findOwner()
        let settable: [NSAccessibility.Attribute] =
            try owner.map { owner throws(DomainError<AutomationReason>) in try owner.listed.filter { attribute throws(DomainError<AutomationReason>) in try owner.element.settable(attribute) } } ?? []
        let chosen: (element: AXUIElement, attribute: NSAccessibility.Attribute)? = owner.flatMap { owner in settable.first.map { attribute in (element: owner.element, attribute: attribute) } }
        let answer: AXError? = chosen.map { chosen in chosen.element.writeAttribute(chosen.attribute, value: [row] as CFArray) }
        let selected: Bool = try chosen.map { chosen throws(DomainError<AutomationReason>) in try chosen.element.elements(chosen.attribute).contains { held in CFEqual(held, row) } } ?? false
        guard !(answer == .success && selected) else { return (read.element.window, .proven(.value), []) }
        let subject = "selection of \(row.diagnosticName)"
        let refusal: DomainError<AutomationReason> =
            switch (owner, answer) {
                case (.none, _): DomainError<AutomationReason>(subject: subject, reason: .unmatched(SearchError(subject: "list", query: nil, candidates: selecting.map(\.rawValue))))
                case (.some, .none): DomainError<AutomationReason>(subject: subject, reason: .refused)
                case (.some, .success): DomainError<AutomationReason>(subject: subject, reason: .readBack(nil))
                case (.some(let owner), .some(let answer)): DomainError<AutomationReason>(answer, subject: subject, process: owner.element.process, call: .action)
            }
        return try (read.element.window, click.get(), [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
    }

    private func select(
        _ range: TextRange,
        in element: AXUIElement,
        read: (element: AccessibilityElement, handles: [AXUIElement]),
        replacing text: String?,
    ) throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let parameterized: Set<NSAccessibility.ParameterizedAttribute> = try element.readParameterizedAttributes()
        let unmatched = DomainError<AutomationReason>(subject: "text of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "text", query: "\(range)", candidates: [])))
        if case .text(let sought) = range, parameterized.contains(.selectTextWithCriteria) {
            let replacing: [String: Any] = text.map { text in [kAXSelectTextActivity: kAXSelectTextActivityFindAndReplace, kAXSelectTextReplacementString: text] } ?? [:]
            let criteria: [String: Any] = replacing.merging([kAXSelectTextSearchStrings: [sought]]) { first, _ in first }
            let rawCriteria: CFTypeRef? = try element.parameterized(.selectTextWithCriteria, criteria as CFDictionary)
            let chosen: String? = rawCriteria as? String
            guard let chosen, !chosen.isEmpty else { throw unmatched }
            let shown: String? = try element.value(.selectedText)?.text
            guard shown == chosen else { throw DomainError<AutomationReason>(subject: "selection of \(element.diagnosticName)", reason: .readBack(shown.map(AttributeValue.Scalar.text))) }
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
            throw DomainError<AutomationReason>(subject: "selection range", reason: .refused)
        }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(DomainError<AutomationReason>) -> AXError in
                try window.settable(.main) ? window.writeAttribute(.main, value: true as NSNumber) : .success
            } ?? .success
        let marked: Bool = parameterized.contains(.textMarkerRangeForUIElement)
        let ranged: Bool = try element.settable(.selectedTextRange)
        let whole: CFTypeRef? = try marked && !ranged ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
        let start: AXTextMarker? = whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker)
        let index = { (marker: AXTextMarker) throws(DomainError<AutomationReason>) -> Int? in
            let rawIndex: CFTypeRef? = try element.parameterized(.indexForTextMarker, marker)
            return (rawIndex as? NSNumber).map(\.intValue).flatMap { index in index == NSNotFound ? nil : index }
        }
        let base: Int? = try start.flatMap { marker throws(DomainError<AutomationReason>) -> Int? in try index(marker) }
        let offsets: [Int] = base.map { base in [base + span.location, base + span.location + span.length] } ?? []
        let markerPayloads: [CFTypeRef?] = try offsets.map { offset throws(DomainError<AutomationReason>) -> CFTypeRef? in
            try element.parameterized(.textMarkerForIndex, offset as NSNumber)
        }
        let markers: [AXTextMarker] = markerPayloads.compactMap { raw in raw.flatMap(AXTextMarker.decode) }
        let marking: AXTextMarkerRange? = markers.count == 2 ? AXTextMarkerRangeCreate(nil, markers[0], markers[1]) : nil
        let remote: Bool = element.isRemoteWebContent
        let focused: AXError =
            main != .success || read.element.values[.focused]?.bool == true || remote
            ? main : element.writeAttribute(.focused, value: true as NSNumber)
        let selected: AXError =
            switch (focused, marking) {
                case (.success, .some(let marking)): element.writeAttribute(.selectedTextMarkerRange, value: marking)
                case (.success, .none): element.writeAttribute(.selectedTextRange, value: boxed)
                case (let refused, _): refused
            }
        let reread: (answer: AXError, value: CFTypeRef?) = marking == nil ? (.noValue, nil) : element.rawAttribute(.selectedTextMarkerRange)
        guard [.success, .noValue, .attributeUnsupported].contains(reread.answer) else {
            throw element.failure(reread.answer, reading: NSAccessibility.Attribute.selectedTextMarkerRange.rawValue)
        }
        let selection: AXTextMarkerRange? = reread.value.flatMap(AXTextMarkerRange.decode)
        let ends: [AXTextMarker] = selection.map { selection in [AXTextMarkerRangeCopyStartMarker(selection), AXTextMarkerRangeCopyEndMarker(selection)] } ?? []
        let indexes: [Int] = try ends.map { marker throws(DomainError<AutomationReason>) -> Int? in try index(marker) }.compactMap(\.self)
        let shown: (location: Int, length: Int)? =
            switch (marking, base, indexes.count) {
                case (.some, .some(let origin), 2): (indexes[0] - origin, indexes[1] - indexes[0])
                case (.some, _, _): nil
                case (.none, _, _): try element.value(.selectedTextRange)?.range
            }
        let stated: (location: Int, length: Int)? = read.element.values[.selectedTextRange]?.range
        let held: AttributeValue.Scalar? = read.element.values[.selectedText]?.scalar
        let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
        let settled: Bool = shown.map { shown in shown == (span.location, span.length) } == true
        let unmoved: Bool = shown.flatMap { shown in stated.map { stated in shown == stated } } == true
        switch (selected, settled, unmoved) {
            case (.success, true, _), (.success, false, true): break
            case (.success, false, false): throw DomainError<AutomationReason>(subject: "selection of \(element.diagnosticName)", reason: .readBack(try element.value(.selectedText)?.scalar))
            case (let refused, _, _): throw DomainError<AutomationReason>(refused, subject: "selection of \(element.diagnosticName)", process: element.process, call: .action)
        }
        let pending: ReadBack = held == chosen || span.length == 0 ? .change : .value(attribute: .selectedText, before: held, after: chosen)
        guard let text else { return (read.element.window, settled ? .proven(.value) : .answered(pending), []) }
        let expected: String = (value as NSString).replacingCharacters(in: span, with: text)
        let inputs: [Input] =
            text.isEmpty
            ? Self.typing([(Key.special(.delete), [])])
            : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)]
        let keyed: ExecutionPlan = .posting(
            route: .process(receiver: element.actualProcess),
            inputs: inputs,
            readBack: .value(attribute: .value, before: .text(value), after: .text(expected), masked: read.element.subrole == .secureTextField),
        )
        guard settled, try window?.value(.document)?.text == nil else {
            let skipped: DomainError<AutomationReason> =
                settled
                ? DomainError<AutomationReason>(subject: "document undo", reason: .refused) : DomainError<AutomationReason>(subject: "selection of \(element.diagnosticName)", reason: .readBack(held))
            return (read.element.window, keyed, [StepOutcome.Attempt(route: .accessibility, failure: skipped)])
        }
        let written: AXError = element.writeAttribute(.selectedText, value: text as CFString)
        let after: String = try element.value(.value)?.text ?? ""
        guard written != .success || after != expected else { return (read.element.window, .proven(.value), []) }
        let attempt = StepOutcome.Attempt(
            route: .accessibility,
            failure: written == .success
                ? DomainError<AutomationReason>(subject: "text of \(element.diagnosticName)", reason: .readBack(.text(after)))
                : DomainError<AutomationReason>(written, subject: "replacing text of \(element.diagnosticName)", process: element.process, call: .action),
        )
        return (read.element.window, keyed, [attempt])
    }

    private static func typing(_ keys: [(key: Key, modifiers: Set<Modifier>)]) -> [Input] {
        keys.map { key, modifiers in Input(contact: .key(key), path: [], hold: .zero, modifiers: modifiers, schedule: Self.once, edges: Self.everyEdge) }
    }

    private func assign(
        _ target: AttributeValue.Scalar,
        to element: AXUIElement,
        at ref: Int,
        read: (element: AccessibilityElement, handles: [AXUIElement]),
        click: Result<ExecutionPlan, DomainError<AutomationReason>>,
        presented: Bool,
        accessible: Bool,
        catalog: WindowCatalog,
        connectionID: Int32,
        windowRecords: [WindowRecord],
        policy: ActionPolicy,
        timeout: Duration,
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let attribute: NSAccessibility.Attribute = read.element.role == .row ? .selected : .value
        let masked: Bool = read.element.subrole == .secureTextField
        let current = { () throws(DomainError<AutomationReason>) -> AttributeValue.Scalar? in try element.value(attribute)?.scalar }
        let shown: AttributeValue.Scalar? = read.element.values[attribute]?.scalar
        let settable: Bool = try accessible ? element.settable(attribute) : false
        let menus: [AXUIElement] = try !accessible || settable || target.text == nil ? [] : element.menus(maxDepth: policy.menuDepth)
        let opening: NSAccessibility.Action? =
            switch (read.element.actions.contains(.showMenu), read.element.role ?? .unknown) {
                case (true, _): .showMenu
                case (false, .popUpButton), (false, .comboBox), (false, .menuButton): .press
                case (false, _): nil
            }
        let stepping: Double? = accessible && read.element.actions.contains(.increment) && read.element.actions.contains(.decrement) ? target.number : nil
        let typed = { (tried: [StepOutcome.Attempt]) throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) in
            let text = target.text ?? ""
            let body: [Input] =
                text.isEmpty
                ? Self.typing([(Key.special(.delete), [])])
                : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)]
            let entry: [Input] = Self.typing([(Key.character("a"), [.command])]) + body + Self.typing([(Key.special(.return), [])])
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: target, masked: masked)
            return try aim(entry, at: element, read: read, click: click, accessible: accessible, readBack: readBack, tried: tried)
        }
        let date: Date? =
            if case .date? = shown, let text = target.text {
                switch Result(catching: { try Date(text, strategy: .iso8601) }) {
                    case .success(let parsed): parsed
                    case .failure(let error): throw DomainError<AutomationReason>(subject: "ISO 8601 date", reason: .foundation(error as NSError))
                }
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
            throw DomainError<AutomationReason>(
                subject: "value of \(element.diagnosticName)",
                reason: .unmatched(SearchError(subject: "value", query: value.description, candidates: allowed.map(\.description))),
            )
        }
        let toggled = { (tried: [StepOutcome.Attempt]) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) in
            let pressed: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) = try await ActionStep(action: .press(ref: ref, action: .press), from: from).plan(
                on: element,
                presented: presented,
                catalog: catalog,
                connectionID: connectionID,
                policy: policy,
                timeout: timeout,
                windowRecords: windowRecords,
            )
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: value)
            let plan: ExecutionPlan =
                switch pressed.plan {
                    case .posting(let route, let inputs, _): .posting(route: route, inputs: inputs, readBack: readBack)
                    case .proven, .answered: .answered(readBack)
                    case .opening: throw DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(shown))
                }
            return (pressed.window, plan, tried + pressed.tried)
        }
        if case .bool = value, shown?.states(value) == true { return (read.element.window, .proven(.unchanged), []) }
        func stepValue(from start: Double?, goal: Double) throws(DomainError<AutomationReason>) {
            var currentValue = start
            for _ in 0..<max(0, policy.stepLimit) {
                guard let reached = currentValue, reached != goal, !Task.isCancelled else { return }
                let answer = element.performAction(reached < goal ? .increment : .decrement)
                guard answer == .success else { throw DomainError<AutomationReason>(answer, subject: "stepping \(element.diagnosticName)", process: element.process, call: .action) }
                let next = try current()?.number ?? reached
                currentValue = abs(goal - next) < abs(goal - reached) ? next : nil
            }
        }
        switch (settable, target.text, accessible && (!menus.isEmpty || opening != nil), stepping) {
            case (true, _, _, _):
                guard let boxed = value.accessibility else { throw DomainError<AutomationReason>(subject: "value \(value)", reason: .refused) }
                let answer = element.writeAttribute(attribute, value: boxed as CFTypeRef)
                let after: AttributeValue.Scalar? = try answer == .success ? current() : nil
                let attempt = StepOutcome.Attempt(
                    route: .accessibility,
                    failure: answer == .success
                        ? DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(after))
                        : DomainError<AutomationReason>(answer, subject: "value of \(element.diagnosticName)", process: element.process, call: .action),
                )
                switch (answer, after?.states(value, within: step, masked: masked) == true, target.text, value) {
                    case (.success, true, _, _): return (read.element.window, .proven(.value), [])
                    case (_, false, .some, _): return try typed([attempt])
                    case (_, false, .none, .bool): return try await toggled([attempt])
                    case (.success, false, .none, _): throw DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(after))
                    case (_, _, _, _): throw DomainError<AutomationReason>(answer, subject: "value of \(element.diagnosticName)", process: element.process, call: .action)
                }
            case (false, .some(let item), true, _):
                return try await choose(item, on: element, listing: menus, opening: opening, read: read, click: click, presented: presented, policy: policy, timeout: timeout)
            case (false, _, _, .some(let goal)):
                try stepValue(from: shown?.number, goal: goal)
                let after: AttributeValue.Scalar? = try current()
                guard after?.states(.number(goal), within: step) == true else {
                    throw DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(after))
                }
                return (read.element.window, .proven(.value), [])
            case (false, .some, _, .none): return try typed([])
            case (false, .none, _, .none):
                guard case .bool = value else { throw DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(shown)) }
                return try await toggled([])
        }
    }

    private func choose(
        _ item: String,
        on element: AXUIElement,
        listing menus: [AXUIElement],
        opening action: NSAccessibility.Action?,
        read: (element: AccessibilityElement, handles: [AXUIElement]),
        click: Result<ExecutionPlan, DomainError<AutomationReason>>,
        presented: Bool,
        policy: ActionPolicy,
        timeout: Duration,
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let labeled = { (entries: [AXUIElement]) throws(DomainError<AutomationReason>) -> [(element: AXUIElement, label: String?)] in
            try entries.map { entry throws(DomainError<AutomationReason>) in
                let handles = Mutex<[AXUIElement]>([])
                let read = entry.attributes([.title, .description, .titleUIElement, .value]) { handle in
                    handles.withLock { held in
                        held.append(handle)
                        return held.count - 1
                    }
                }
                guard read.answer == .success else { throw entry.failure(read.answer, reading: "attributes") }
                let titled: String? = [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first { text in !text.isEmpty }
                let resolvedHandles = handles.withLock { held in held }
                let captioned: String? = try titled == nil ? read.values[.titleUIElement]?.element.map { id in resolvedHandles[id] }?.value(.value)?.text : nil
                return (entry, titled ?? captioned ?? read.values[.value]?.text)
            }
        }
        let items = { (menus: [AXUIElement]) throws(DomainError<AutomationReason>) -> [(element: AXUIElement, label: String?)] in
            let entries: [AXUIElement] = Array(try menus.map { menu throws(DomainError<AutomationReason>) -> [AXUIElement] in try menu.elements(.children) }.joined())
            return try labeled(entries)
        }
        let unmatched = { (cancelling: [AXUIElement], candidates: [String]) -> DomainError<AutomationReason> in
            let cancelled: (menu: AXUIElement, answer: AXError)? = cancelling.map { menu in (menu, menu.performAction(.cancel)) }.first { held in held.answer != .success }
            return cancelled.map { held in
                DomainError<AutomationReason>(held.answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(held.menu.diagnosticName)", process: held.menu.process, call: .action)
            } ?? DomainError<AutomationReason>(subject: "items of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "item", query: item, candidates: candidates)))
        }
        let before: AttributeValue.Scalar? = read.element.values[.value]?.scalar
        let listed = try items(menus)
        let opening: NSAccessibility.Action? = listed.isEmpty && !presented ? action : nil
        if let opening, opening == .showMenu || read.element.opensPopup {
            return (read.element.window, .opening(action: opening), [])
        }
        if let opening {
            let answer = try await ApplicationSession.press(element, action: opening, within: timeout)
            guard answer == .success else {
                throw DomainError<AutomationReason>(answer, subject: opening.rawValue, process: element.process, call: .action)
            }
        }
        let opened: [AXUIElement] = try opening == nil ? menus : element.menus(maxDepth: policy.menuDepth)
        let shown: [(element: AXUIElement, label: String?)] = try opening == nil ? listed : items(opened)
        let match: AXUIElement? = shown.first { entry in entry.label == item }?.element
        if match == nil, !shown.isEmpty {
            let candidates: [String] = shown.compactMap(\.label)
            throw unmatched(opening == nil ? [] : opened, candidates)
        }
        if let match {
            let answer: AXError = match.performAction(.press)
            guard answer == .success else { throw DomainError<AutomationReason>(answer, subject: "press of \(match.diagnosticName)", process: match.process, call: .action) }
            let chosen: ExecutionPlan = read.element.role == .menuButton ? .proven(.accepted) : .answered(.value(attribute: .value, before: before, after: .text(item)))
            return (read.element.window, chosen, [])
        }
        let state = try element.element()
        let childElements: [AXUIElement] = (state.element.values[.children]?.elements ?? []).map { id in state.handles[id] }
        let labeledChildren: [(element: AXUIElement, label: String?)] = try labeled(childElements)
        let owned: [(element: AXUIElement, label: String?)] = labeledChildren.filter { entry in entry.label != nil }
        let selected: [AXUIElement] = (state.element.values[.selectedChildren]?.elements ?? []).map { id in state.handles[id] }
        let selectedIndex: Int? = owned.firstIndex { entry in selected.contains { chosen in CFEqual(chosen, entry.element) } }
        let valueIndex: Int? = owned.firstIndex { entry in entry.label == state.element.text(.value) }
        let from: Int? = selectedIndex ?? valueIndex
        let goal: Int? = owned.firstIndex { entry in entry.label == item }
        guard let goal, let from else {
            let candidates: [String] = owned.compactMap(\.label)
            throw unmatched(opening == nil ? [] : [element], candidates)
        }
        let direction = Key.special(goal > from ? .down : .up)
        let arrow: (key: Key, modifiers: Set<Modifier>) = (direction, [])
        let returnKey: (key: Key, modifiers: Set<Modifier>) = (Key.special(.return), [])
        let moving: [(key: Key, modifiers: Set<Modifier>)] = Array(repeating: arrow, count: abs(goal - from)) + [returnKey]
        let readBack: ReadBack = .value(attribute: .value, before: state.element.values[.value]?.scalar, after: .text(item))
        return try aim(Self.typing(moving), at: element, read: read, click: click, accessible: true, readBack: readBack)
    }

    private func aim(
        _ typed: [Input],
        at element: AXUIElement,
        read: (element: AccessibilityElement, handles: [AXUIElement]),
        click: Result<ExecutionPlan, DomainError<AutomationReason>>,
        accessible: Bool,
        readBack: ReadBack,
        tried: [StepOutcome.Attempt] = [],
    ) throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let keyed: ExecutionPlan = .posting(route: .process(receiver: element.actualProcess), inputs: typed, readBack: readBack)
        guard read.element.values[.focused]?.bool != true else { return (read.element.window, keyed, tried) }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(DomainError<AutomationReason>) -> AXError in
                try (accessible ? window.settable(.main) : false) ? window.writeAttribute(.main, value: true as NSNumber) : .success
            } ?? .success
        let remote: Bool = element.isRemoteWebContent
        let selection: AXValue? = read.element.values[.selectedTextRange]?.range.flatMap { range in AXValue.encode(CFRange(location: range.location, length: range.length)) }
        let written: AXError =
            switch (accessible && main == .success, remote, selection) {
                case (false, _, _): main
                case (true, false, _): element.writeAttribute(.focused, value: true as NSNumber)
                case (true, true, .some(let selection)): element.writeAttribute(.selectedTextRange, value: selection)
                case (true, true, .none): .attributeUnsupported
            }
        let asked: Bool = written == .success && accessible
        let serving: OrderedSet<pid_t> = asked && !remote ? OrderedSet([element.process, element.actualProcess].compactMap(\.self)) : []
        let holders: [AXUIElement] = Array(try serving.map { process throws(DomainError<AutomationReason>) in try AXUIElement.application(for: process).elements(.focusedUIElement) }.joined())
        let holds = { (holder: AXUIElement) throws(DomainError<AutomationReason>) -> Bool in
            guard !CFEqual(holder, element) else { return true }
            guard let editor = try holder.parentElement() else { return false }
            return CFEqual(editor, element)
        }
        let focused: Bool = try asked && remote ? element.value(.focused)?.bool == true : holders.map(holds).contains(true)
        guard !focused else { return (read.element.window, keyed, tried) }
        if case .success(.posting(let route, let clicked, _)) = click { return (read.element.window, .posting(route: route, inputs: clicked + typed, readBack: readBack), tried) }
        let unheld = DomainError<AutomationReason>(subject: "focus of \(element.diagnosticName)", reason: .readBack(holders.first.map { holder in AttributeValue.Scalar.text(holder.diagnosticName) }))
        switch (written, holders.isEmpty) {
            case (.success, true) where !serving.isEmpty: return (read.element.window, keyed, tried + [StepOutcome.Attempt(route: .accessibility, failure: unheld)])
            case (.success, _): throw unheld
            case (let refused, _): throw DomainError<AutomationReason>(refused, subject: "focus of \(element.diagnosticName)", process: element.process, call: .action)
        }
    }
}

extension ApplicationSession {
    // --- [SESSION_PLANNING]

    func plan(
        _ step: ActionStep,
        on ref: Int,
        presented: Bool,
        policy: ActionPolicy,
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ActionStep.ExecutionPlan, tried: [ActionStep.StepOutcome.Attempt]) {
        let workAreas: [Display.WorkArea] = if case .set(_, .rect) = step.action { await Display.workAreas() } else { [] }
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        let element = try await resolve(ref)
        guard !closed else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(.noSuchProcess)) }
        if case .set(_, .rect) = step.action, Task.isCancelled { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled) }
        return try await step.plan(
            on: element,
            presented: presented,
            catalog: catalog,
            connectionID: connection.sharedConnectionID,
            policy: policy,
            timeout: self.policy.messagingTimeout,
            workAreas: workAreas,
            windowRecords: windowRecords,
            beforeFrameWrite: { number in
                guard element.process == instance.process.pid else { return nil }
                if let previous = arrangement.arrangementWindows[number], previous != element { forgetArrangement(of: number) }
                return arrangement.windowLedger.entries[number]?.lastAppliedFrame
            },
            recordFrame: { number, before, after in
                guard before != after, element.process == instance.process.pid else { return }
                if let previous = arrangement.arrangementWindows[number], previous != element { forgetArrangement(of: number) }
                let displays = workAreas.map(\.displayFrame)
                guard let display = DisplayFrame.greatestOverlap(for: before, in: displays) ?? DisplayFrame.stackTarget(for: after, in: displays) else { return }
                arrangement.windowLedger = arrangement.windowLedger.recording(after, previousFrame: before, for: number, in: display)
                arrangement.arrangementWindows[number] = element
            },
        )
    }
}

extension AttributeValue.Scalar {
    func states(_ asked: Self, within step: Double? = nil, masked: Bool = false) -> Bool {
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
    fileprivate func menus(maxDepth: Int) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let initial: [(element: AXUIElement, depth: Int)] = try elements(.children).reversed().map { child in (child, 1) }
        let walked = sequence(state: (pending: initial, seen: Set<AXUIElement>([self]), failed: false)) { state -> Result<AXUIElement?, DomainError<AutomationReason>>? in
            guard !state.failed else { return nil }
            while let current = state.pending.popLast() {
                guard current.depth <= maxDepth, state.seen.insert(current.element).inserted else { continue }
                switch current.element.role {
                    case .some(.menu), .some(.list):
                        return .success(current.element)
                    case .some(.scrollArea):
                        switch Result(catching: { () throws(DomainError<AutomationReason>) in try current.element.elements(.children) }) {
                            case .success(let children):
                                state.pending.append(contentsOf: children.reversed().map { child in (child, current.depth + 1) })
                            case .failure(let error):
                                state.failed = true
                                return .failure(error)
                        }
                    case .some, .none:
                        continue
                }
            }
            return nil
        }
        return try Array(walked).map { item throws(DomainError<AutomationReason>) in try item.get() }.compactMap(\.self)
    }
}
