internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Processes
internal import Search
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    fileprivate struct Planner {
        // --- [CONTEXT]

        let step: ActionStep
        let element: AXUIElement
        let read: AccessibilityElement
        let session: ApplicationSession
        let presented: Bool
        let policy: ActionPolicy
        let window: AXUIElement?
        let sample: ActionStep.Sample?
        let located: CGWindowID?
        let drawn: (number: CGWindowID, host: pid_t?)?

        var from: InputRoute.Kind { step.from ?? .accessibility }

        func planned(_ plan: ExecutionPlan, _ tried: [StepOutcome.Attempt] = []) -> Planned { Planned(window: located, plan: plan, tried: tried) }
        var accessible: Bool { from == .accessibility }
        var masked: Bool { read.subrole == .secureTextField }
        var emptyAllowsNewline: Bool { read.role == .textArea || asyncValueWrite }
        var asyncValueWrite: Bool { read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil || element.isRemoteWebContent }
        var attribute: NSAccessibility.Attribute { read.role == .row ? .selected : .value }
        var shown: AttributeValue.Scalar? { read.values[attribute]?.scalar }
        var increment: Double? { read.values[.valueIncrement]?.number.flatMap { increment in increment > 0 ? increment : nil } }

        // --- [FOCUS]

        var clicking: ExecutionPlan? {
            switch (sample, located ?? element.drawingWindow(using: session.connection.windows())) {
            case (let sample?, let number?): .posting(route: .window(number: number), inputs: [Input(.button(.left), at: [sample])], readBack: .change)
            case (.some, nil), (nil, _): nil
            }
        }

        var receiving: InputRoute {
            get throws(AutomationError) {
                switch element.drawingWindow(using: session.connection.windows()) {
                case let number?: .window(number: number)
                case nil: throw .init(.absent)
                }
            }
        }

        func click() throws(AutomationError) -> ExecutionPlan {
            let revealed: ActionStep.Sample? =
                switch sample {
                case let sample?: sample
                case nil:
                    switch try element.offers(.scrollToVisibleAction) ? element.performAction(.scrollToVisibleAction) : nil {
                    case .success?: ActionStep.Sample.aimed(within: element.frame, at: element.attributeBatch([.activationPoint]).values[.activationPoint]?.point)
                    case .some, nil: nil
                    }
                }
            return switch (revealed, located ?? element.drawingWindow(using: session.connection.windows())) {
            case (let sample?, let number?): .posting(route: .window(number: number), inputs: [Input(.button(.left), at: [sample])], readBack: .change)
            case (nil, _), (.some, nil): throw .init(.absent)
            }
        }

        func raised(then write: () -> AXError) throws(AutomationError) -> AXError {
            switch try window.map({ window throws(AutomationError) in try window.becomeMain() }) ?? .success {
            case .success: write()
            case let refused: refused
            }
        }

        func opened<Value>(_ target: AXUIElement, by action: NSAccessibility.Action, then: () throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
            switch try await session.press(target, action: action) {
            case .success: try then()
            case let refused: throw .init(refused, process: target.process, call: .action)
            }
        }

        func aim(_ typed: [Input], readBack: ReadBack, tried: [StepOutcome.Attempt] = []) throws(AutomationError) -> Planned {
            let remote = element.isRemoteWebContent
            let selection = read.values[.selectedTextRange]?.range.flatMap { range in AXValue.encode(CFRange(location: range.location, length: range.length)) }
            let written: AXError? =
                switch from {
                case _ where try element.acceptsKeyboardFocus(): .success
                case .accessibility:
                    try raised {
                        remote
                            ? selection.map { selection in element.writeAttribute(.selectedTextRange, value: selection) } ?? .attributeUnsupported
                            : element.writeAttribute(.focused, value: true as NSNumber)
                    }
                case .source, .window, .focused: nil
                }
            return switch written {
            case .success: Planned(window: located, plan: .posting(route: try receiving, inputs: typed, readBack: readBack), tried: tried, focusRef: step.action.ref)
            case .attributeUnsupported, .notImplemented, nil:
                switch try click() {
                case .posting(let route, let clicked, _): Planned(window: located, plan: .posting(route: route, inputs: clicked + typed, readBack: readBack), tried: tried, focusRef: step.action.ref)
                case .proven, .answered, .opening: throw .init(.refused)
                }
            case let refused?: throw .init(refused, process: element.process, call: .action)
            }
        }

        // --- [PRESSING]

        func press(_ action: NSAccessibility.Action) async throws(AutomationError) -> Planned {
            let pressable: [AXUIElement] =
                try !presented && accessible && action == .press && !read.actions.contains(.press) && read.role != .row
                ? element.elements(.children).filter { child throws(AutomationError) in try child.offers(.press) } : []
            return switch (action, from, pressable.count) {
            case _ where presented: planned(.proven(.change))
            case (_, _, 1): try await delegated(to: pressable[0])
            case (_, _, 2...): throw .init(.unmatched(SearchError(subject: "item", query: nil, candidates: pressable.map(\.diagnosticName))))
            case (.press, _, _) where drawn?.host != nil && read.role != .menuBarItem: planned(try click())
            case (.showMenu, _, _): planned(.opening(action: action))
            case (.press, .accessibility, _) where read.actions.contains(.press) && read.opensPopup: planned(.opening(action: action))
            case (.press, .accessibility, _) where read.role == .row && !read.actions.contains(.press): try selectRow()
            case (.press, .source, _), (.press, .window, _), (.press, .focused, _): planned(try click())
            case (_, .accessibility, _), (_, .source, _), (_, .window, _), (_, .focused, _): try perform(action)
            }
        }

        func delegated(to child: AXUIElement) async throws(AutomationError) -> Planned {
            let inner = try await step.plan(on: child, in: session, presented: presented, policy: policy)
            return switch inner.plan {
            case .opening(let opening): Planned(window: inner.window ?? located, plan: try await opened(child, by: opening) { () -> ExecutionPlan in .answered(.change) })
            case .proven, .answered, .posting: inner
            }
        }

        func selectRow() throws(AutomationError) -> Planned {
            let selecting: [NSAccessibility.Attribute] = [.selectedRows, .selectedChildren, .selectedCells]
            let owner = try ActionStep.nearest(along: element.parentChain.dropFirst()) { ancestor throws(AutomationError) -> (element: AXUIElement, attribute: NSAccessibility.Attribute?)? in
                let names = ancestor.attributeNames()
                let listed: [NSAccessibility.Attribute] =
                    switch names.answer {
                    case .success: selecting.filter(names.names.contains)
                    case let refused: throw ancestor.failure(refused)
                    }
                return try listed.isEmpty ? nil : (element: ancestor, attribute: zip(listed, listed.map(ancestor.settable)).first { _, settable in settable }?.0)
            }
            let failure: AutomationError? =
                switch owner {
                case .none: .init(.unmatched(SearchError(subject: "list", query: nil, candidates: selecting.map(\.rawValue))))
                case .some((_, .none)): .init(.refused)
                case .some((let ancestor, let attribute?)):
                    switch ancestor.writeAttribute(attribute, value: [element] as CFArray) {
                    case .success:
                        switch try ancestor.elements(attribute).first(where: { selected in selected == element }) {
                        case .some: nil
                        case nil: throw .init(.readBack(nil))
                        }
                    case let refused where [.attributeUnsupported, .notImplemented].contains(refused): .init(refused, process: ancestor.process, call: .action)
                    case let refused: throw .init(refused, process: ancestor.process, call: .action)
                    }
                }
            return try failure.map { failure throws(AutomationError) -> Planned in planned(try click(), [.accessibility(failure)]) } ?? planned(.proven(.value))
        }

        func perform(_ action: NSAccessibility.Action) throws(AutomationError) -> Planned {
            let answer = element.performAction(action)
            let pressing: AXUIElement? =
                try answer == .actionUnsupported && action == .press
                ? ActionStep.nearest(along: element.parentChain.dropFirst()) { ancestor throws(AutomationError) -> AXUIElement?? in
                    switch ancestor.role {
                    case .some(.window), .some(.application), .some(.webAreaRole): .some(nil)
                    case _ where try ancestor.offers(.press): .some(ancestor)
                    case .some, nil: nil
                    }
                }.flatMap(\.self) : nil
            return switch (answer, action, pressing.map { ancestor in (ancestor, ancestor.performAction(.press)) }) {
            case (.success, _, _): Planned(window: located, plan: .proven(changed(by: action) ? .value : .accepted), fallback: action == .press && read.subrole == .closeButton ? clicking : nil)
            case (.actionUnsupported, .press, (_, .success)?): planned(.proven(.accepted), [.accessibility(.init(answer, process: element.process, call: .action))])
            case (.actionUnsupported, .press, (let ancestor, let refused)?): throw .init(refused, process: ancestor.process, call: .action)
            case (.actionUnsupported, .press, nil): planned(try click(), [.accessibility(.init(answer, process: element.process, call: .action))])
            case (.actionUnsupported, _, _): try namedAction(after: action)
            case (let refused, _, _): throw .init(refused, process: element.process, call: .action)
            }
        }

        private func changed(by action: NSAccessibility.Action) -> Bool {
            let mark: (answer: AXError, value: AttributeValue?)? = action == .press && read.role == .menuItem ? element.value(.menuItemMarkChar) : nil
            let shown: (answer: AXError, value: AttributeValue?)? = action == .press && read.values[.value] != nil ? element.value(.value) : nil
            let marked = mark.map { mark in (mark.answer == .success || mark.answer == .noValue) && mark.value?.text.flatMap { text in text.isEmpty ? nil : text } != read.text(.menuItemMarkChar) }
            let valued = shown.map { shown in shown.answer == .success && shown.value?.scalar != read.values[.value]?.scalar }
            return marked == true || valued == true
        }

        private func namedAction(after requested: NSAccessibility.Action) throws(AutomationError) -> Planned {
            let actions = element.actions().actions
            let labels = element.actionDescriptions(for: actions)
            let matching = actions.filter { action in action != requested && labels[action] == requested.rawValue }
            return switch (matching.count, matching.first) {
            case (1, let action?):
                switch element.performAction(action) {
                case .success: planned(.proven(.accepted))
                case let refused: throw .init(refused, process: element.process, call: .action)
                }
            case (0, _): throw .init(.unmatched(SearchError(subject: "action", reason: .missing, query: requested.rawValue, candidates: actions.map(\.rawValue))))
            case (_, _): throw .init(.unmatched(SearchError(subject: "action", reason: .ambiguous, query: requested.rawValue, candidates: matching.map(\.rawValue))))
            }
        }

        // --- [VALUES]

        func assign(_ target: AttributeValue.Scalar, at ref: Int) async throws(AutomationError) -> Planned {
            let allowed = read.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
            let value: AttributeValue.Scalar =
                switch shown {
                case .bool: target.text.flatMap(Bool.init).map(AttributeValue.Scalar.bool) ?? target
                case .number: target.number.map(AttributeValue.Scalar.number) ?? target
                case .date: try target.text.map { text throws(AutomationError) -> AttributeValue.Scalar in .date(try AutomationError.foundation { try Date(text, strategy: .iso8601) }) } ?? target
                case .text, .rect, nil: target
                }
            let settable = try accessible ? element.settable(attribute) : false
            let menus = try accessible && !settable && target.text != nil ? element.menus(maxDepth: policy.menuDepth) : []
            let opening: NSAccessibility.Action? =
                switch read.role {
                case _ where read.actions.contains(.showMenu): .showMenu
                case .some(.popUpButton), .some(.comboBox), .some(.menuButton): .press
                case .some, .none: nil
                }
            let stepping: Double? = accessible && read.actions.contains(.increment) && read.actions.contains(.decrement) ? target.number : nil
            return switch (value, shown, target.text, stepping) {
            case _ where !allowed.isEmpty && !allowed.contains(where: { option in option.states(value) }):
                throw .init(.unmatched(SearchError(subject: "value", query: value.description, candidates: allowed.map(\.description))))
            case (.bool, let held?, _, _) where held.states(value): planned(.proven(.unchanged))
            case _ where settable:
                switch try written(value) {
                case nil: planned(.proven(.value))
                case let failure? where asyncValueWrite && stepping == nil && failure.reason.is(\.readBack):
                    try await entered(value, as: target, at: ref, after: [], awaiting: .value(attribute: attribute, before: shown, after: value, masked: masked))
                case let failure?
                where [.accessibility(AccessibilityStatus(.attributeUnsupported)), .accessibility(AccessibilityStatus(.notImplemented))].contains(failure.reason) || failure.reason.is(\.readBack):
                    switch stepping {
                    case let goal?: try approach(goal)
                    case nil: try await entered(value, as: target, at: ref, after: [.accessibility(failure)])
                    }
                case let failure?: throw failure
                }
            case (_, _, let item?, _) where accessible && (!menus.isEmpty || opening != nil): try await choose(item, listing: menus, opening: opening)
            case (_, _, _, let goal?): try approach(goal)
            case (_, _, _, nil): try await entered(value, as: target, at: ref, after: [])
            }
        }

        func written(_ value: AttributeValue.Scalar) throws(AutomationError) -> AutomationError? {
            let answer: AXError =
                switch value.accessibility {
                case let boxed?: element.writeAttribute(attribute, value: boxed)
                case nil: throw .init(.refused)
                }
            let after = try answer == .success ? element.value(attribute)?.scalar : nil
            let tokenized: Bool =
                switch (answer, after, value) {
                case (.success, .text(let shown)?, .text(let goal)) where !goal.isEmpty && shown.contains("\u{FFFC}"): try tokens().contains { token in token.localizedCaseInsensitiveContains(goal) }
                default: false
                }
            return switch (answer, after, tokenized) {
            case (.success, _, true): nil
            case (.success, let after, false) where after.states(value, within: increment, masked: masked, emptyAllowsNewline: emptyAllowsNewline): nil
            case (.success, _, false): .init(.readBack(after))
            case (let refused, _, _): .init(refused, process: element.process, call: .action)
            }
        }

        private func tokens() throws(AutomationError) -> [String] {
            let children: [AXUIElement] = try element.elements(.children)
            let nested: [AXUIElement] = Array(try children.map { child throws(AutomationError) -> [AXUIElement] in try child.elements(.children) }.joined())
            return (children + nested).flatMap { token in
                let values = token.attributeBatch([.title, .value, .description]).values
                return [values[.title]?.text, values[.value]?.text, values[.description]?.text].compactMap(\.self)
            }
        }

        func entered(
            _ value: AttributeValue.Scalar, as target: AttributeValue.Scalar, at ref: Int, after tried: [StepOutcome.Attempt], awaiting: ReadBack? = nil
        ) async throws(AutomationError) -> Planned {
            let commit: [Input] = read.role == .textArea || read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil ? [] : [Input(.key(.special(.return)))]
            let result: Planned =
                switch (target.text, value) {
                case (let text?, _):
                    try aim(
                        [Input(.key(.character("a")), modifiers: [.command]), Input(entering: text)] + commit, readBack: .value(attribute: attribute, before: shown, after: target, masked: masked),
                        tried: tried)
                case (nil, .bool):
                    switch try await ActionStep(action: .press(ref: ref, action: .press), from: step.from).plan(on: element, in: session, presented: presented, policy: policy).reading(
                        .value(attribute: attribute, before: shown, after: value), after: tried)
                    {
                    case let planned?: planned
                    case nil: throw .init(.readBack(shown))
                    }
                case (nil, .number), (nil, .text), (nil, .date), (nil, .rect): throw tried.last?.failure ?? .init(.readBack(shown))
                }
            return awaiting.map { readBack in Planned(window: result.window ?? located, plan: .answered(readBack), focusRef: result.focusRef, fallback: result.plan) } ?? result
        }

        func approach(_ goal: Double) throws(AutomationError) -> Planned {
            let reads = sequence(state: (reached: shown, budget: policy.stepLimit)) {
                (state: inout (reached: AttributeValue.Scalar?, budget: Int)) -> Result<AttributeValue.Scalar?, AutomationError>? in
                let stepped: (read: Result<AttributeValue.Scalar?, AutomationError>, next: (reached: AttributeValue.Scalar?, budget: Int))? =
                    switch state.reached?.number {
                    case let number? where number != goal && state.budget > 0 && !Task.isCancelled:
                        switch Result(catching: { () throws(AutomationError) -> AttributeValue.Scalar? in
                            switch element.performAction(number < goal ? .increment : .decrement) {
                            case .success: try element.value(attribute)?.scalar
                            case let refused: throw .init(refused, process: element.process, call: .action)
                            }
                        }) {
                        case .success(let next) where abs(goal - (next?.number ?? number)) < abs(goal - number): (.success(next), (next, state.budget - 1))
                        case .success(let next): (.success(next), (next, 0))
                        case .failure(let failure): (.failure(failure), (state.reached, 0))
                        }
                    case .some, nil: nil
                    }
                state = stepped?.next ?? state
                return stepped?.read
            }
            return switch try Array(reads).last?.get() ?? shown {
            case let after? where after.states(.number(goal), within: increment): planned(.proven(.value))
            case let after: throw .init(.readBack(after))
            }
        }

        // --- [MENUS]

        func choose(_ item: String, listing menus: [AXUIElement], opening action: NSAccessibility.Action?) async throws(AutomationError) -> Planned {
            let listed = try menus.items()
            return switch listed.isEmpty && !presented ? action : nil {
            case let opening? where opening == .showMenu || read.opensPopup: planned(.opening(action: opening))
            case let opening?: try await pick(item, among: listed, revealed: opened(element, by: opening) { () throws(AutomationError) in try element.menus(maxDepth: policy.menuDepth) })
            case nil: try pick(item, among: listed, revealed: nil)
            }
        }

        func pick(_ item: String, among listed: [(element: AXUIElement, label: String?)], revealed: [AXUIElement]?) throws(AutomationError) -> Planned {
            let entries = try revealed?.items() ?? listed
            let matches = entries.filter { entry in entry.label == item }.map(\.element)
            return switch (matches.count, matches.first, entries.isEmpty) {
            case (1, let match?, _):
                switch (match.performAction(.press), read.role) {
                case (.success, .some(.menuButton)): planned(.proven(.accepted))
                case (.success, _): planned(.answered(.value(attribute: .value, before: read.values[.value]?.scalar, after: .text(item))))
                case (let refused, _): throw .init(refused, process: match.process, call: .action)
                }
            case (_, _, false): throw unlisted(item, cancelling: revealed ?? [], among: entries.compactMap(\.label))
            case (_, _, true): try navigate(to: item, cancelling: revealed.map { _ in [element] } ?? [])
            }
        }

        func navigate(to item: String, cancelling menus: [AXUIElement]) throws(AutomationError) -> Planned {
            let owned = try [element].items().filter { entry in entry.label != nil }
            let selected: [AXUIElement] = try element.elements(.selectedChildren)
            let value: AttributeValue? = try element.value(.value)
            let current = owned.firstIndex(where: { entry in selected.contains(entry.element) }) ?? owned.firstIndex(where: { entry in entry.label == value?.text })
            let targets = owned.indices.filter { index in owned[index].label == item }
            return switch (current, targets.count == 1 ? targets.first : nil) {
            case (let start?, let goal?):
                try aim(
                    Array(repeating: Input(.key(.special(goal > start ? .down : .up))), count: abs(goal - start)) + [Input(.key(.special(.return)))],
                    readBack: .value(attribute: .value, before: value?.scalar, after: .text(item)))
            case (nil, _), (_, nil): throw unlisted(item, cancelling: menus, among: owned.compactMap(\.label))
            }
        }

        func unlisted(_ item: String, cancelling menus: [AXUIElement], among candidates: [String]) -> AutomationError {
            menus.map { menu in (menu: menu, answer: menu.performAction(.cancel)) }.first { cancelled in cancelled.answer != .success }.map { cancelled in
                AutomationError(cancelled.answer, process: cancelled.menu.process, call: .action)
            } ?? AutomationError(.unmatched(SearchError(subject: "item", query: item, candidates: candidates)))
        }

        // --- [TEXT]

        func select(_ range: TextRange, replacing text: String?) throws(AutomationError) -> Planned {
            let parameterized = try element.readParameterizedAttributes()
            let value = read.text(.value) ?? ""
            let unmatched = { AutomationError(.unmatched(SearchError(subject: "text", query: "\(range)", candidates: []))) }
            let (criteria, found): ([String: Any?]?, NSRange?) =
                switch range {
                case .text(let sought) where parameterized.contains(.selectTextWithCriteria):
                    ([kAXSelectTextSearchStrings: [sought], kAXSelectTextActivity: text.map { _ in kAXSelectTextActivityFindAndReplace }, kAXSelectTextReplacementString: text], nil)
                case .text(let sought): (nil, value.range(of: sought).map { match in NSRange(match, in: value) })
                case .characters(let span): (nil, span.upperBound <= value.utf16.count ? NSRange(span) : nil)
                }
            return switch (criteria, found) {
            case (let criteria?, _):
                switch try (element.parameterized(.selectTextWithCriteria, criteria.compactMapValues(\.self) as CFDictionary) as CFTypeRef?) as? String {
                case .none, .some(""): throw unmatched()
                case let chosen?:
                    switch try element.value(.selectedText)?.text {
                    case chosen: planned(.proven(.value))
                    case let held: throw .init(.readBack(held.map(AttributeValue.Scalar.text)))
                    }
                }
            case (nil, nil): throw unmatched()
            case (nil, let span?): try select(span, of: value, replacing: text, offering: parameterized)
            }
        }

        func select(_ span: NSRange, of value: String, replacing text: String?, offering parameterized: Set<NSAccessibility.ParameterizedAttribute>) throws(AutomationError) -> Planned {
            let marked = try parameterized.contains(.textMarkerRangeForUIElement) ? !element.settable(.selectedTextRange) : false
            let whole: CFTypeRef? = try marked ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
            let origin: Int? = try whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker).flatMap(element.index(of:))
            let ends: [AXTextMarker] = try (origin.map { origin in [origin + span.location, origin + NSMaxRange(span)] } ?? []).map { offset throws(AutomationError) -> CFTypeRef? in
                try element.parameterized(.textMarkerForIndex, offset as NSNumber)
            }.compactMap { raw in raw.flatMap(AXTextMarker.decode) }
            let marking: (range: AXTextMarkerRange, origin: Int)? = origin.flatMap { origin in ends.count == 2 ? (AXTextMarkerRangeCreate(nil, ends[0], ends[1]), origin) : nil }
            let hasFocus = try element.isRemoteWebContent ? true : element.acceptsKeyboardFocus()
            let selected: AXError =
                switch (try raised(then: { hasFocus ? .success : element.writeAttribute(.focused, value: true as NSNumber) }), marking) {
                case (.success, let marking?): element.writeAttribute(.selectedTextMarkerRange, value: marking.range)
                case (.success, nil):
                    AXValue.encode(CFRange(location: span.location, length: span.length)).map { boxed in element.writeAttribute(.selectedTextRange, value: boxed) } ?? .illegalArgument
                case (let refused, _): refused
                }
            let landed: (location: Int, length: Int)? =
                switch marking {
                case .none: try element.value(.selectedTextRange)?.range
                case .some((_, let origin)):
                    switch element.rawAttribute(.selectedTextMarkerRange) {
                    case (.success, let raw), (.noValue, let raw), (.attributeUnsupported, let raw):
                        try raw.flatMap(AXTextMarkerRange.decode).flatMap { selection throws(AutomationError) -> (location: Int, length: Int)? in
                            try element.index(of: AXTextMarkerRangeCopyStartMarker(selection)).flatMap { start throws(AutomationError) -> (location: Int, length: Int)? in
                                try element.index(of: AXTextMarkerRangeCopyEndMarker(selection)).map { end in (location: start - origin, length: end - start) }
                            }
                        }
                    case (let refused, _): throw element.failure(refused)
                    }
                }
            let held = read.values[.selectedText]?.scalar
            let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
            let settled = landed.map { landed in landed == (span.location, span.length) } == true
            let unmoved = landed.flatMap { landed in read.values[.selectedTextRange]?.range.map { stated in landed == stated } } == true
            let answered: ReadBack = held == chosen || span.length == 0 ? .change : .value(attribute: .selectedText, before: held, after: chosen)
            let keyed = { (replacement: (text: String, expected: String), refusal: AutomationError) throws(AutomationError) -> Planned in
                Planned(
                    window: located,
                    plan: .posting(
                        route: try receiving, inputs: [Input(entering: replacement.text)],
                        readBack: .value(attribute: .value, before: .text(value), after: .text(replacement.expected), masked: masked)), tried: [.accessibility(refusal)], focusRef: step.action.ref)
            }
            return switch (selected, text.map { text in (text: text, expected: (value as NSString).replacingCharacters(in: span, with: text)) }) {
            case (.success, nil) where settled: planned(.proven(.value))
            case (.success, nil) where unmoved: planned(.answered(answered))
            case (.success, let replacement?) where settled:
                switch try window?.value(.document)?.text {
                case .some: try keyed(replacement, .init(.refused))
                case .none:
                    switch element.writeAttribute(.selectedText, value: replacement.text as CFString) {
                    case .success:
                        switch try element.value(.value)?.text ?? "" {
                        case replacement.expected: planned(.proven(.value))
                        case let after: throw .init(.readBack(.text(after)))
                        }
                    case let refused where [.attributeUnsupported, .notImplemented].contains(refused): try keyed(replacement, .init(refused, process: element.process, call: .action))
                    case let refused: throw .init(refused, process: element.process, call: .action)
                    }
                }
            case (.success, _): throw .init(.readBack(try element.value(.selectedText)?.scalar))
            case (let refused, _): throw .init(refused, process: element.process, call: .action)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [PLANNING]

    func plan(on element: AXUIElement, in session: ApplicationSession, presented: Bool, policy: ActionPolicy) async throws(AutomationError) -> Planned {
        let (read, handles) = try element.element()
        let window = read.values[.window]?.element.map { id in handles[id.rawValue] }
        let named: CGWindowID? = read.window ?? element.drawingWindowID ?? window?.drawingWindowID
        let sample = Sample.aimed(within: read.frame, at: read.activation)
        let drawn: (number: CGWindowID, host: pid_t?)? =
            switch (named, element.process, sample) {
            case (nil, let process?, let sample?):
                try Self.window(holding: sample, of: process, among: [], windowRecords: session.connection.windows(), connection: session.connection, policy: policy).map { found in
                    (number: found.number, host: found.owner == process ? nil : found.owner)
                }
            case (.some, _, _), (nil, nil, _), (nil, .some, nil): nil
            }
        let planner = Planner(
            step: self, element: element, read: read, session: session, presented: presented, policy: policy, window: window, sample: sample, located: named ?? drawn?.number, drawn: drawn)
        return switch (action, read.secured, read.disabled) {
        case (.set, let reason?, _), (.select, let reason?, _), (.replace, let reason?, _), (.input, let reason?, _), (.arrange, let reason?, _), (.press, _, let reason?), (.set, _, let reason?),
            (.select, _, let reason?), (.replace, _, let reason?):
            throw .init(reason)
        case (.arrange, _, _): throw .init(.refused)
        case (.press(_, let action), _, _): try await planner.press(action)
        case (.set(let ref, let value), _, _): try await planner.assign(value, at: ref)
        case (.select(_, let range), _, _): try planner.select(range, replacing: nil)
        case (.replace(_, let range, let text), _, _): try planner.select(range, replacing: text)
        case (.input(let contact, _, _, let hold, let modifiers, let schedule, let edges, _), _, _):
            try planner.aim([Input(contact: contact, path: [], hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)], readBack: ReadBack(contact: contact, edges: edges))
        }
    }
}

extension ApplicationSession {
    // --- [SESSION_PLANNING]

    func plan(_ step: ActionStep, on ref: Int, presented: Bool, policy: ActionPolicy) async throws(AutomationError) -> ActionStep.Planned {
        let element = try await resolve(ref)
        return switch step.action {
        case _ where closed: throw .init(.system(.noSuchProcess))
        case .set(_, .rect) where Task.isCancelled: throw .init(.cancelled)
        case .set(_, .rect(let frame)): try await place(element, at: frame, within: Display.workAreas(), policy: policy)
        case .arrange, .press, .set, .select, .replace, .input: try await step.plan(on: element, in: self, presented: presented, policy: policy)
        }
    }

    private func place(_ element: AXUIElement, at frame: CGRect, within workAreas: [Display.WorkArea], policy: ActionPolicy) async throws(AutomationError) -> ActionStep.Planned {
        let read = try element.element().element
        let named: CGWindowID? = read.window ?? element.drawingWindowID
        let window: CGWindowID? = read.role == .window ? element.drawingWindow(using: connection.windows()) : nil
        let target: CGWindowID =
            switch (read.secured ?? read.disabled, window ?? named) {
            case (let reason?, _): throw .init(reason)
            case (nil, nil): throw .init(.absent)
            case (nil, let number?): number
            }
        let owned: CGWindowID? = element.process == instance.process.pid ? window : nil
        arrangement = owned.map { number in arrangement.holding(element, at: number) } ?? arrangement
        let initial: CGRect? = owned.flatMap { number in arrangement.windowLedger.entries[number]?.lastAppliedFrame } ?? element.frame
        let restorations = Mutex<[AutomationError]>([])
        let written = await Result { () async throws(AutomationError) -> CGRect in
            try await applyFrame(frame, to: target, on: element, role: read.role, workAreas: workAreas, policy: policy.frameWrite) { failure in restorations.withLock { held in held.append(failure) } }
        }
        let restored = AutomationError.joined(restorations.withLock { held in held })
        let observed: CGRect? =
            switch written[case: \.failure]?.reason[case: \.readBack].flatMap(\.self) {
            case .rect(let actual)?: actual
            case .bool?, .number?, .text?, .date?, nil: nil
            }
        let displays = workAreas.map(\.displayFrame)
        arrangement =
            switch (owned, initial, written) {
            case (let number?, let initial?, .success(let after)) where initial != after:
                (DisplayFrame.greatestOverlap(for: initial, in: displays) ?? DisplayFrame.stackTarget(for: after, in: displays)).map { display in
                    arrangement.recording(after, from: initial, of: element, at: number, in: display)
                } ?? arrangement
            case (.some, .some, _), (nil, _, _), (_, nil, _): arrangement
            }
        return switch (written, observed, restored) {
        case (.success(let after), _, _): ActionStep.Planned(window: named, plan: .proven(.value), frame: after, restored: restored)
        case (.failure(let failure), nil, nil): throw failure
        case (.failure(let failure), _, _): ActionStep.Planned(window: named, plan: .proven(.unanswered), tried: [.accessibility(failure)], frame: observed, restored: restored)
        }
    }
}

extension ActionStep.StepOutcome.Attempt { fileprivate static func accessibility(_ failure: AutomationError) -> Self { Self(route: .accessibility, failure: failure) } }

extension Input {
    fileprivate init(_ contact: Contact, at path: [ActionStep.Sample] = [], modifiers: Set<Modifier> = []) {
        self.init(contact: contact, path: path, hold: .zero, modifiers: modifiers, schedule: ActionStep.once, edges: ActionStep.everyEdge)
    }

    fileprivate init(entering text: String) { self.init(text.isEmpty ? .key(.special(.delete)) : .text(text)) }
}

extension AttributeValue.Scalar {
    func states(_ asked: Self, within step: Double? = nil, masked: Bool = false, emptyAllowsNewline: Bool = false) -> Bool {
        let numericPair: (Double, Double)? = number.flatMap { shown in asked.number.map { goal in (shown, goal) } }
        return switch (self, asked, numericPair) {
        case (.text(let shown), .text(let goal), _) where masked: shown.utf16.count == goal.utf16.count
        case (.text(let shown), .text(""), _) where emptyAllowsNewline: shown.trimmingCharacters(in: .newlines).isEmpty
        case (.text(let shown), .text(let goal), _) where shown != goal && URL(string: goal)?.scheme.map(["http", "https"].contains) == true:
            URL(string: goal).flatMap { (written: URL) -> Bool? in
                URL(string: "\(written.scheme ?? "")://\(shown)").map { (displayed: URL) -> Bool in
                    let paths: [[String]] = [written, displayed].map { url in url.pathComponents.filter { component in component != "/" } }
                    let parts: [[String?]] = [written, displayed].map { url in [url.host(), url.query(), url.fragment()] }
                    return paths[0] == paths[1] && parts[0] == parts[1]
                }
            } == true
        case (.number(let shown), .bool(let flag), _): (shown != 0) == flag
        case (_, _, (let shown, let goal)?): step.map { step in abs(shown - goal) < step } ?? (Float(shown) == Float(goal))
        case (_, _, nil): self == asked
        }
    }
}

extension AttributeValue.Scalar? {
    func states(_ asked: AttributeValue.Scalar, within step: Double? = nil, masked: Bool = false, emptyAllowsNewline: Bool = false) -> Bool {
        switch (self, asked) {
        case (let held?, _): held.states(asked, within: step, masked: masked, emptyAllowsNewline: emptyAllowsNewline)
        case (nil, .text("")): true
        case (nil, _): false
        }
    }
}

extension AccessibilityElement {
    fileprivate var secured: AutomationError.Reason? { subrole == .secureTextField && settable != true ? .secureField : nil }
    fileprivate var disabled: AutomationError.Reason? { values[.enabled]?.bool == false ? .disabled : nil }
}

extension AXUIElement {
    func acceptsKeyboardFocus() throws(AutomationError) -> Bool {
        let holders: [AXUIElement] = try process.map { process throws(AutomationError) in try AXUIElementCreateApplication(process).elements(.focusedUIElement) } ?? []
        let windowRef: [AXUIElement] = try drawingWindowID == nil ? elements(.window) : []
        let ownWindow = drawingWindowID ?? windowRef.first?.drawingWindowID
        return switch holders.contains(where: { holder in holder.ancestors.contains(self) }) {
        case true: true
        case false:
            try value(.focused)?.bool == true
                && holders.allSatisfy { holder in
                    let window = holder.role == .window ? holder : holder.rawAttribute(.window).value.flatMap(Self.decode)
                    return ancestors.contains(holder)
                        || window.map { window in window.drawingWindowID != ownWindow && window.value(.subrole).value?.text.map(NSAccessibility.Subrole.init(rawValue:)) != .standardWindow } == true
                }
        }
    }

    fileprivate func menus(maxDepth depth: Int) throws(AutomationError) -> [AXUIElement] {
        try depth > 0
            ? Array(
                elements(.children).map { child throws(AutomationError) -> [AXUIElement] in
                    switch child.role {
                    case .some(.menu), .some(.list): [child]
                    case .some(.scrollArea): try child.menus(maxDepth: depth - 1)
                    case .some, .none: []
                    }
                }.joined().uniqued()) : []
    }

    fileprivate func index(of marker: AXTextMarker) throws(AutomationError) -> Int? {
        let raw: CFTypeRef? = try parameterized(.indexForTextMarker, marker)
        return (raw as? NSNumber).map(\.intValue).flatMap { index in index == NSNotFound ? nil : index }
    }
}

extension [AXUIElement] {
    fileprivate func items() throws(AutomationError) -> [(element: AXUIElement, label: String?)] {
        try map { container throws(AutomationError) in try container.elements(.children) }.joined().map { entry throws(AutomationError) -> (element: AXUIElement, label: String?) in
            let read = entry.attributeBatch([.title, .description, .value])
            return switch (read.answer, [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first(where: { text in !text.isEmpty })) {
            case (.success, let titled?): (entry, titled)
            case (.success, .none): (entry, try entry.elements(.titleUIElement).first?.value(.value)?.text ?? read.values[.value]?.text)
            case (let refused, _): throw entry.failure(refused)
            }
        }
    }
}
