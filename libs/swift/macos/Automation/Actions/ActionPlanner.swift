internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Errors
internal import Foundation
internal import KeyLayout
internal import Processes
internal import System
internal import Tagged
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [PLANNING]

    func plan(
        on element: AXUIElement, in session: ApplicationSession, presented: Bool, policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) {
        let (read, handles) = try element.element()
        let accessible = (from ?? .accessibility) == .accessibility
        let catalog = WindowCatalog(connection: session.connection)
        let window: AXUIElement? = read.values[.window]?.element.map { id in handles[id.rawValue] }
        let named: CGWindowID? = read.window ?? element.drawingWindowID
        let sample: Input.Sample? = (read.activation ?? read.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }).map { point in
            Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil)
        }
        let drawn: (number: CGWindowID, hosted: Bool)? =
            switch (named, element.process, sample) {
            case (.none, let process?, let sample?):
                try Self.window(holding: sample, of: process, among: [], windowRecords: catalog.allWindows(), catalog: catalog, policy: policy).map { found in
                    (number: found.number, hosted: found.owner != process)
                }
            case (.some, _, _), (.none, .none, _), (.none, .some, .none): nil
            }
        let masked = read.subrole == .secureTextField
        let secure = try masked ? !element.settable(.value) : false
        let pressable: [AXUIElement] =
            switch action {
            case .press(_, NSAccessibility.Action.press) where accessible && !read.actions.contains(.press) && read.role != .row:
                try element.elements(.children).filter { child throws(DomainError<AutomationReason>) in try child.offers(.press) }
            case .arrange, .press, .set, .select, .replace, .input: []
            }

        func click() throws(DomainError<AutomationReason>) -> ExecutionPlan {
            switch (sample, drawn?.number ?? element.drawingWindow(using: catalog.allWindows())) {
            case (let sample?, let number?): .posting(route: .window(number: number), inputs: [Input(.button(.left), at: [sample])], readBack: .change)
            case (let sample?, .none): throw .init(subject: "window at \(sample)", reason: .absent)
            case (.none, _): throw .init(subject: "position of \(element.diagnosticName)", reason: .absent)
            }
        }

        func makeMain() throws(DomainError<AutomationReason>) -> AXError {
            switch window {
            case let window?: try window.settable(.main) ? window.writeAttribute(.main, value: true as NSNumber) : .success
            case .none: .success
            }
        }

        @discardableResult func opened(_ target: AXUIElement, by action: NSAccessibility.Action) async throws(DomainError<AutomationReason>) -> ExecutionPlan {
            switch try await ApplicationSession.press(target, action: action, within: session.policy.messagingTimeout) {
            case .success: .answered(.change)
            case let refused: throw .init(refused, subject: action.rawValue, process: target.process, call: .action)
            }
        }

        func items(of containers: [AXUIElement]) throws(DomainError<AutomationReason>) -> [(element: AXUIElement, label: String?)] {
            try containers.map { container throws(DomainError<AutomationReason>) in try container.elements(.children) }.joined().map { entry throws(DomainError<AutomationReason>) in
                (element: entry, label: try entry.label())
            }
        }

        func aim(_ typed: [Input], readBack: ReadBack, tried: [StepOutcome.Attempt] = []) throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let keyed: ExecutionPlan = .posting(route: .process(receiver: element.actualProcess), inputs: typed, readBack: readBack)
            let remote = element.isRemoteWebContent
            let written: AXError? =
                switch (read.values[.focused]?.bool, accessible) {
                case (true?, _): nil
                case (_, false): .success
                case (_, true):
                    switch (try makeMain(), remote, read.values[.selectedTextRange]?.range.flatMap { range in AXValue.encode(CFRange(location: range.location, length: range.length)) }) {
                    case (.success, false, _): element.writeAttribute(.focused, value: true as NSNumber)
                    case (.success, true, let selection?): element.writeAttribute(.selectedTextRange, value: selection)
                    case (.success, true, .none): .attributeUnsupported
                    case (let refused, _, _): refused
                    }
                }
            let asked = written == .success && accessible
            let serving: pid_t? = asked && !remote ? element.process : nil
            let holders: [AXUIElement] = try serving.map { process throws(DomainError<AutomationReason>) in try AXUIElementCreateApplication(process).elements(.focusedUIElement) } ?? []
            let held: Bool =
                try asked && remote
                ? element.value(.focused)?.bool == true
                : holders.map { holder throws(DomainError<AutomationReason>) in try holder == element ? true : holder.elements(.parent).first == element }.contains(true)
            let unheld = {
                DomainError<AutomationReason>(subject: "focus of \(element.diagnosticName)", reason: .readBack(holders.first.map { holder in AttributeValue.Scalar.text(holder.diagnosticName) }))
            }
            return switch (written, written == nil || held ? nil : Result(catching: click), holders.isEmpty && serving != nil) {
            case (.none, _, _), (_, .none, _): (keyed, tried)
            case (_, .success(.posting(let route, let clicked, _)), _): (.posting(route: route, inputs: clicked + typed, readBack: readBack), tried)
            case (.success, _, true): (keyed, tried + [.accessibility(unheld())])
            case (.success, _, false): throw unheld()
            case (let refused?, _, _): throw .init(refused, subject: "focus of \(element.diagnosticName)", process: element.process, call: .action)
            }
        }

        func unlisted(_ item: String, cancelling menus: [AXUIElement], among candidates: [String]) -> DomainError<AutomationReason> {
            menus.map { menu in (menu: menu, answer: menu.performAction(.cancel)) }.first { cancelled in cancelled.answer != .success }.map { cancelled in
                DomainError<AutomationReason>(
                    cancelled.answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(cancelled.menu.diagnosticName)", process: cancelled.menu.process, call: .action)
            } ?? DomainError<AutomationReason>(subject: "items of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "item", query: item, candidates: candidates)))
        }

        func pick(
            _ item: String, among shown: [(element: AXUIElement, label: String?)], cancelling revealed: [AXUIElement]?
        ) throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            switch (shown.first(where: { entry in entry.label == item })?.element, shown.isEmpty) {
            case (let match?, _):
                return switch match.performAction(.press) {
                case .success: (read.role == .menuButton ? .proven(.accepted) : .answered(.value(attribute: .value, before: read.values[.value]?.scalar, after: .text(item))), [])
                case let refused: throw .init(refused, subject: "press of \(match.diagnosticName)", process: match.process, call: .action)
                }
            case (.none, false): throw unlisted(item, cancelling: revealed ?? [], among: shown.compactMap(\.label))
            case (.none, true):
                let owned = try items(of: [element]).filter { entry in entry.label != nil }
                let selected = try element.elements(.selectedChildren)
                let value: AttributeValue? = try element.value(.value)
                let current = owned.firstIndex(where: { entry in selected.contains(entry.element) }) ?? owned.firstIndex(where: { entry in entry.label == value?.text })
                return switch (current, owned.firstIndex(where: { entry in entry.label == item })) {
                case (let start?, let goal?):
                    try aim(
                        Array(repeating: Input(.key(.special(goal > start ? .down : .up))), count: abs(goal - start)) + [Input(.key(.special(.return)))],
                        readBack: .value(attribute: .value, before: value?.scalar, after: .text(item)))
                case (_, _): throw unlisted(item, cancelling: revealed.map { _ in [element] } ?? [], among: owned.compactMap(\.label))
                }
            }
        }

        func choose(_ item: String, listing menus: [AXUIElement], opening action: NSAccessibility.Action?) async throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let listed = try items(of: menus)
            switch (listed.isEmpty && !presented ? action : nil, read.opensPopup) {
            case (let opening?, let popup) where popup || opening == .showMenu: return (.opening(action: opening), [])
            case (let opening?, _):
                try await opened(element, by: opening)
                let revealed = try element.menus(maxDepth: policy.menuDepth)
                return try pick(item, among: items(of: revealed), cancelling: revealed)
            case (.none, _): return try pick(item, among: listed, cancelling: nil)
            }
        }

        func assign(_ target: AttributeValue.Scalar, at ref: Int) async throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let attribute: NSAccessibility.Attribute = read.role == .row ? .selected : .value
            let shown = read.values[attribute]?.scalar
            let step = read.values[.valueIncrement]?.number.flatMap { step in step > 0 ? step : nil }
            let allowed = read.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
            let value: AttributeValue.Scalar =
                switch (shown, target.number, target.text.flatMap(Bool.init), target.text) {
                case (.some(.bool), _, let flag?, _): .bool(flag)
                case (.some(.number), let number?, _, _): .number(number)
                case (.some(.date), _, _, let text?): .date(try DomainError<AutomationReason>.catching(subject: "ISO 8601 date") { try Date(text, strategy: .iso8601) })
                case (_, _, _, _): target
                }
            let settable = try accessible ? element.settable(attribute) : false
            let menus = try accessible && !settable && target.text != nil ? element.menus(maxDepth: policy.menuDepth) : []
            let opening: NSAccessibility.Action? =
                switch (read.actions.contains(.showMenu), read.role) {
                case (true, _): .showMenu
                case (false, .some(.popUpButton)), (false, .some(.comboBox)), (false, .some(.menuButton)): .press
                case (false, _): nil
                }
            let stepping: Double? = accessible && read.actions.contains(.increment) && read.actions.contains(.decrement) ? target.number : nil

            func typed(_ tried: [StepOutcome.Attempt]) throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
                try aim(
                    [Input(.key(.character("a")), modifiers: [.command]), Input(entering: target.text ?? ""), Input(.key(.special(.return)))],
                    readBack: .value(attribute: attribute, before: shown, after: target, masked: masked), tried: tried)
            }

            func toggled(_ tried: [StepOutcome.Attempt]) async throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
                let pressed = try await ActionStep(action: .press(ref: ref, action: .press), from: from).plan(on: element, in: session, presented: presented, policy: policy)
                return switch pressed.plan {
                case .posting(let route, let inputs, _): (.posting(route: route, inputs: inputs, readBack: .value(attribute: attribute, before: shown, after: value)), tried + pressed.tried)
                case .proven, .answered: (.answered(.value(attribute: attribute, before: shown, after: value)), tried + pressed.tried)
                case .opening: throw .init(subject: "value of \(element.diagnosticName)", reason: .readBack(shown))
                }
            }

            func approach(_ goal: Double, from reached: AttributeValue.Scalar?, within budget: Int) throws(DomainError<AutomationReason>) -> AttributeValue.Scalar? {
                switch reached?.number {
                case let number? where number != goal && budget > 0 && !Task.isCancelled:
                    switch element.performAction(number < goal ? .increment : .decrement) {
                    case .success:
                        let next = try element.value(attribute)?.scalar
                        return try abs(goal - (next?.number ?? number)) < abs(goal - number) ? approach(goal, from: next, within: budget - 1) : next
                    case let refused: throw .init(refused, subject: "stepping \(element.diagnosticName)", process: element.process, call: .action)
                    }
                case .some, .none: return reached
                }
            }

            switch (allowed.isEmpty || allowed.contains(where: { option in option.states(value) }), value, settable, target.text, accessible && (!menus.isEmpty || opening != nil), stepping) {
            case (false, _, _, _, _, _):
                throw .init(subject: "value of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "value", query: value.description, candidates: allowed.map(\.description))))
            case (true, .bool, _, _, _, _) where shown?.states(value) == true: return (.proven(.unchanged), [])
            case (true, _, true, _, _, _):
                let answer: AXError =
                    switch value.accessibility {
                    case let boxed?: element.writeAttribute(attribute, value: boxed as CFTypeRef)
                    case .none: throw .init(subject: "value \(value)", reason: .refused)
                    }
                let after = try answer == .success ? element.value(attribute)?.scalar : nil
                let failure = {
                    answer == .success
                        ? DomainError<AutomationReason>(subject: "value of \(element.diagnosticName)", reason: .readBack(after))
                        : DomainError<AutomationReason>(answer, subject: "value of \(element.diagnosticName)", process: element.process, call: .action)
                }
                return switch (after?.states(value, within: step, masked: masked) == true, target.text, value) {
                case (true, _, _): (.proven(.value), [])
                case (false, .some, _): try typed([.accessibility(failure())])
                case (false, .none, .bool): try await toggled([.accessibility(failure())])
                case (false, .none, _): throw failure()
                }
            case (true, _, false, let item?, true, _): return try await choose(item, listing: menus, opening: opening)
            case (true, _, false, _, _, let goal?):
                return switch try approach(goal, from: shown, within: policy.stepLimit) {
                case let after? where after.states(.number(goal), within: step): (.proven(.value), [])
                case let after: throw .init(subject: "value of \(element.diagnosticName)", reason: .readBack(after))
                }
            case (true, _, false, .some, _, .none): return try typed([])
            case (true, .bool, false, .none, _, .none): return try await toggled([])
            case (true, _, false, .none, _, .none): throw .init(subject: "value of \(element.diagnosticName)", reason: .readBack(shown))
            }
        }

        func selectRow() throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let selecting: [NSAccessibility.Attribute] = [.selectedRows, .selectedChildren, .selectedCells]
            let owner = try Self.nearest(along: element.parentChain.dropFirst()) { ancestor throws(DomainError<AutomationReason>) -> (element: AXUIElement, attribute: NSAccessibility.Attribute?)? in
                let names = ancestor.attributeNames()
                let listed =
                    switch names.answer {
                    case .success: selecting.filter(names.names.contains)
                    case let refused: throw ancestor.failure(refused, reading: "attributes")
                    }
                return try listed.isEmpty ? nil : (element: ancestor, attribute: zip(listed, listed.map(ancestor.settable)).first { _, settable in settable }?.0)
            }
            return switch owner {
            case .none:
                (
                    try click(),
                    [.accessibility(.init(subject: "selection of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "list", query: nil, candidates: selecting.map(\.rawValue)))))]
                )
            case .some((_, .none)): (try click(), [.accessibility(.init(subject: "selection of \(element.diagnosticName)", reason: .refused))])
            case .some((let ancestor, let attribute?)):
                switch ancestor.writeAttribute(attribute, value: [element] as CFArray) {
                case .success:
                    try ancestor.elements(attribute).contains(element)
                        ? (.proven(.value), []) : (click(), [.accessibility(.init(subject: "selection of \(element.diagnosticName)", reason: .readBack(nil)))])
                case let refused: (try click(), [.accessibility(.init(refused, subject: "selection of \(element.diagnosticName)", process: ancestor.process, call: .action))])
                }
            }
        }

        func perform(_ action: NSAccessibility.Action) throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let named: NSAccessibility.Action? = read.actions.contains(action) ? action : read.descriptions.first { _, text in text == action.rawValue }?.key
            let answer: AXError = named.map(element.performAction) ?? .actionUnsupported
            return switch (answer, answer == .success || action != .press ? nil : Result(catching: click)) {
            case (.success, _): (.proven(.accepted), [])
            case (.actionUnsupported, .success(let clicked)), (.failure, .success(let clicked)):
                (clicked, [.accessibility(.init(answer, subject: action.rawValue, process: element.process, call: .action))])
            case (.actionUnsupported, _):
                throw .init(
                    subject: element.diagnosticName,
                    reason: .unmatched(SearchError(subject: "action", query: action.rawValue, candidates: read.actions.filter { held in held != named }.map(\.rawValue))))
            case (let refused, _): throw .init(refused, subject: action.rawValue, process: element.process, call: .action)
            }
        }

        func selectText(_ range: TextRange, replacing text: String?) throws(DomainError<AutomationReason>) -> (ExecutionPlan, [StepOutcome.Attempt]) {
            let parameterized = try element.readParameterizedAttributes()
            let value = read.text(.value) ?? ""
            let unmatched = { DomainError<AutomationReason>(subject: "text of \(element.diagnosticName)", reason: .unmatched(SearchError(subject: "text", query: "\(range)", candidates: []))) }
            let found: NSRange? =
                switch range {
                case .characters(let span): span.upperBound <= value.utf16.count ? NSRange(span) : nil
                case .text(let sought): value.range(of: sought).map { match in NSRange(match, in: value) }
                }

            func index(_ marker: AXTextMarker) throws(DomainError<AutomationReason>) -> Int? {
                let raw: CFTypeRef? = try element.parameterized(.indexForTextMarker, marker)
                return (raw as? NSNumber).map(\.intValue).flatMap { index in index == NSNotFound ? nil : index }
            }

            switch (range, parameterized.contains(.selectTextWithCriteria), found) {
            case (.text(let sought), true, _):
                let replacing: [String: Any] = text.map { text in [kAXSelectTextActivity: kAXSelectTextActivityFindAndReplace, kAXSelectTextReplacementString: text] } ?? [:]
                let chosen: CFTypeRef? = try element.parameterized(.selectTextWithCriteria, replacing.merging([kAXSelectTextSearchStrings: [sought]]) { first, _ in first } as CFDictionary)
                return switch chosen as? String {
                case .none, .some(""): throw unmatched()
                case let chosen?:
                    switch try element.value(.selectedText)?.text {
                    case chosen: (.proven(.value), [])
                    case let shown: throw .init(subject: "selection of \(element.diagnosticName)", reason: .readBack(shown.map(AttributeValue.Scalar.text)))
                    }
                }
            case (_, _, .none): throw unmatched()
            case (_, _, let span?):
                let whole: CFTypeRef? =
                    try (parameterized.contains(.textMarkerRangeForUIElement) ? !element.settable(.selectedTextRange) : false) ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
                let base: Int? = try whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker).flatMap(index)
                let ends: [AXTextMarker] = try (base.map { base in [base + span.location, base + NSMaxRange(span)] } ?? []).map { offset throws(DomainError<AutomationReason>) -> CFTypeRef? in
                    try element.parameterized(.textMarkerForIndex, offset as NSNumber)
                }.compactMap { raw in raw.flatMap(AXTextMarker.decode) }
                let marking: AXTextMarkerRange? = ends.count == 2 ? AXTextMarkerRangeCreate(nil, ends[0], ends[1]) : nil
                let focused: AXError =
                    switch (try makeMain(), read.values[.focused]?.bool == true || element.isRemoteWebContent) {
                    case (.success, false): element.writeAttribute(.focused, value: true as NSNumber)
                    case (let main, _): main
                    }
                let selected: AXError =
                    switch (focused, marking) {
                    case (.success, let marking?): element.writeAttribute(.selectedTextMarkerRange, value: marking)
                    case (.success, .none):
                        AXValue.encode(CFRange(location: span.location, length: span.length)).map { boxed in element.writeAttribute(.selectedTextRange, value: boxed) } ?? .illegalArgument
                    case (let refused, _): refused
                    }
                let shown: (location: Int, length: Int)? =
                    switch (marking, base) {
                    case (.none, _): try element.value(.selectedTextRange)?.range
                    case (.some, .none): nil
                    case (.some, let origin?):
                        switch element.rawAttribute(.selectedTextMarkerRange) {
                        case (.success, let raw), (.noValue, let raw), (.attributeUnsupported, let raw):
                            try raw.flatMap(AXTextMarkerRange.decode).flatMap { selection throws(DomainError<AutomationReason>) -> (location: Int, length: Int)? in
                                switch (try index(AXTextMarkerRangeCopyStartMarker(selection)), try index(AXTextMarkerRangeCopyEndMarker(selection))) {
                                case (let start?, let end?): (start - origin, end - start)
                                case (_, _): nil
                                }
                            }
                        case (let refused, _): throw element.failure(refused, reading: NSAccessibility.Attribute.selectedTextMarkerRange.rawValue)
                        }
                    }
                let held = read.values[.selectedText]?.scalar
                let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
                let settled = shown.map { shown in shown == (span.location, span.length) } == true
                let unmoved = shown.flatMap { shown in read.values[.selectedTextRange]?.range.map { stated in shown == stated } } == true
                let keyed = { (replacement: (text: String, expected: String)) -> ExecutionPlan in
                    .posting(
                        route: .process(receiver: element.actualProcess), inputs: [Input(entering: replacement.text)],
                        readBack: .value(attribute: .value, before: .text(value), after: .text(replacement.expected), masked: masked))
                }
                switch (selected, settled, unmoved, text.map { text in (text: text, expected: (value as NSString).replacingCharacters(in: span, with: text)) }) {
                case (.success, false, false, _): throw .init(subject: "selection of \(element.diagnosticName)", reason: .readBack(try element.value(.selectedText)?.scalar))
                case (.success, true, _, .none): return (.proven(.value), [])
                case (.success, false, true, .none): return (.answered(held == chosen || span.length == 0 ? .change : .value(attribute: .selectedText, before: held, after: chosen)), [])
                case (.success, false, true, let replacement?): return (keyed(replacement), [.accessibility(.init(subject: "selection of \(element.diagnosticName)", reason: .readBack(held)))])
                case (.success, true, _, let replacement?):
                    return switch try window?.value(.document)?.text {
                    case .some: (keyed(replacement), [.accessibility(.init(subject: "document undo", reason: .refused))])
                    case .none:
                        switch element.writeAttribute(.selectedText, value: replacement.text as CFString) {
                        case .success:
                            switch try element.value(.value)?.text ?? "" {
                            case replacement.expected: (.proven(.value), [])
                            case let after: (keyed(replacement), [.accessibility(.init(subject: "text of \(element.diagnosticName)", reason: .readBack(.text(after))))])
                            }
                        case let refused: (keyed(replacement), [.accessibility(.init(refused, subject: "replacing text of \(element.diagnosticName)", process: element.process, call: .action))])
                        }
                    }
                case (let refused, _, _, _): throw .init(refused, subject: "selection of \(element.diagnosticName)", process: element.process, call: .action)
                }
            }
        }

        let (planned, tried): (ExecutionPlan, [StepOutcome.Attempt]) =
            switch (action, read.values[.enabled]?.bool, secure) {
            case (.set, _, true), (.select, _, true), (.replace, _, true), (.input, _, true), (.arrange, _, true): throw .init(subject: element.diagnosticName, reason: .secureField)
            case (.press, false?, _), (.set, false?, _), (.select, false?, _), (.replace, false?, _): throw .init(subject: element.diagnosticName, reason: .disabled)
            case (.press, _, _) where presented: (.proven(.change), [])
            case (.press, _, _) where pressable.count == 1:
                switch try await plan(on: pressable[0], in: session, presented: presented, policy: policy) {
                case (_, .opening(let opening), _): (try await opened(pressable[0], by: opening), [])
                case (_, let delegated, let attempts): (delegated, attempts)
                }
            case (.press, _, _) where pressable.count > 1:
                throw .init(subject: element.diagnosticName, reason: .unmatched(SearchError(subject: "item", query: nil, candidates: pressable.map(\.diagnosticName))))
            case (.press(_, NSAccessibility.Action.press), _, _) where drawn?.hosted == true: (try click(), [])
            case (.press(_, let action), _, _) where action == .showMenu || accessible && action == .press && read.actions.contains(action) && read.opensPopup: (.opening(action: action), [])
            case (.press(_, NSAccessibility.Action.press), _, _) where accessible && read.role == .row && !read.actions.contains(.press): try selectRow()
            case (.press(_, let action), _, _) where accessible || action != .press: try perform(action)
            case (.press, _, _): (try click(), [])
            case (.arrange, _, _): throw .init(subject: description, reason: .refused)
            case (.set(let ref, let value), _, _): try await assign(value, at: ref)
            case (.select(_, let range), _, _): try selectText(range, replacing: nil)
            case (.replace(_, let range, let text), _, _): try selectText(range, replacing: text)
            case (.input(let contact, _, _, let hold, let modifiers, let schedule, let edges, _), _, _):
                try aim([Input(contact: contact, path: [], hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)], readBack: ReadBack(contact: contact, edges: edges))
            }
        return (named ?? drawn?.number, planned, tried)
    }
}

extension ApplicationSession {
    // --- [SESSION_PLANNING]

    func plan(
        _ step: ActionStep, on ref: Int, presented: Bool, policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ActionStep.ExecutionPlan, tried: [ActionStep.StepOutcome.Attempt]) {
        let element = try await resolve(ref)
        return switch (step.action, closed, Task.isCancelled) {
        case (_, true, _): throw .init(subject: instance.displayName, reason: .system(.noSuchProcess))
        case (.set(_, .rect), false, true): throw .init(subject: instance.displayName, reason: .cancelled)
        case (.set(_, .rect(let frame)), false, false): try await place(element, at: frame, within: Display.workAreas(), policy: policy)
        case (.arrange, false, _), (.press, false, _), (.set, false, _), (.select, false, _), (.replace, false, _), (.input, false, _):
            try await step.plan(on: element, in: self, presented: presented, policy: policy)
        }
    }

    private func place(
        _ element: AXUIElement, at frame: CGRect, within workAreas: [Display.WorkArea], policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, plan: ActionStep.ExecutionPlan, tried: [ActionStep.StepOutcome.Attempt]) {
        let read = try element.element().element
        let named: CGWindowID? = read.window ?? element.drawingWindowID
        let window: CGWindowID? = read.role == .window ? element.drawingWindow(using: WindowCatalog(connection: connection).allWindows()) : nil
        let target: CGWindowID =
            switch (read.values[.enabled]?.bool, window ?? named) {
            case (false?, _): throw .init(subject: element.diagnosticName, reason: .disabled)
            case (_, .none): throw .init(subject: "window of \(element.diagnosticName)", reason: .absent)
            case (_, let number?): number
            }
        let owned: CGWindowID? = element.process == instance.process.pid ? window : nil
        let before = element.frame
        let initial: CGRect? = owned.flatMap { number in arrangement.arrangementWindows[number] == element ? arrangement.windowLedger.entries[number]?.lastAppliedFrame : nil } ?? before
        let after = try await ActionStep.applyFrame(
            frame, to: target, on: element, from: before, role: read.role, workAreas: workAreas, connectionID: connection.sharedConnectionID, policy: policy.frameWrite)
        let displays = workAreas.map(\.displayFrame)
        let recorded: (number: CGWindowID, initial: CGRect, display: DisplayFrame)? =
            switch (owned, initial) {
            case (let number?, let initial?) where initial != after:
                (DisplayFrame.greatestOverlap(for: initial, in: displays) ?? DisplayFrame.stackTarget(for: after, in: displays)).map { display in (number: number, initial: initial, display: display) }
            case (_, _): nil
            }
        _ = recorded.map { entry in
            _ = arrangement.arrangementWindows[entry.number].flatMap { held in held == element ? nil : entry.number }.map { stale in forgetArrangement(of: stale) }
            arrangement.windowLedger = arrangement.windowLedger.recording(after, previousFrame: entry.initial, for: entry.number, in: entry.display)
            arrangement.arrangementWindows[entry.number] = element
        }
        return (named, .proven(.value), [])
    }
}

extension ActionStep.StepOutcome.Attempt { fileprivate static func accessibility(_ failure: DomainError<AutomationReason>) -> Self { Self(route: .accessibility, failure: failure) } }

extension Input {
    fileprivate init(_ contact: Contact, at path: [Sample] = [], modifiers: Set<Modifier> = []) {
        self.init(contact: contact, path: path, hold: .zero, modifiers: modifiers, schedule: ActionStep.once, edges: ActionStep.everyEdge)
    }

    fileprivate init(entering text: String) { self.init(text.isEmpty ? .key(.special(.delete)) : .text(text)) }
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
    fileprivate func menus(maxDepth depth: Int) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        try depth > 0
            ? Array(
                elements(.children).map { child throws(DomainError<AutomationReason>) -> [AXUIElement] in
                    switch child.role {
                    case .some(.menu), .some(.list): [child]
                    case .some(.scrollArea): try child.menus(maxDepth: depth - 1)
                    case .some, .none: []
                    }
                }.joined().uniqued()) : []
    }

    fileprivate func label() throws(DomainError<AutomationReason>) -> String? {
        let read = attributes([.title, .description, .value])
        return switch (read.answer, [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first(where: { text in !text.isEmpty })) {
        case (.success, let titled?): titled
        case (.success, .none): try elements(.titleUIElement).first?.value(.value)?.text ?? read.values[.value]?.text
        case (let refused, _): throw failure(refused, reading: "attributes")
        }
    }
}
