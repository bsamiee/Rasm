internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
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

        private static let windowChromeSubroles: Set<NSAccessibility.Subrole> = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton]

        let step: ActionStep
        let element: AXUIElement
        let read: AccessibilityElement
        let handles: [AXUIElement]
        let session: ApplicationSession
        let presented: Bool
        let policy: ActionPolicy
        let sample: ActionStep.Sample?
        let located: CGWindowID?
        let drawn: (number: CGWindowID, host: pid_t?)?

        var from: InputRoute.Kind { step.from ?? .accessibility }

        func planned(_ plan: ExecutionPlan, _ tried: [StepOutcome.Attempt] = []) -> Planned { Planned(window: located, plan: plan, tried: tried) }
        var accessible: Bool { from == .accessibility }
        var masked: Bool { read.subrole == .secureTextField }
        var emptyAllowsNewline: Bool { read.role == .textArea || asyncValueWrite }
        var asyncValueWrite: Bool { read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil || element.isRemoteWebContent }
        var nonAtomicEditable: Bool { read.values[.chromeAXNodeId] != nil && read.values[.editableAncestor] != nil && (!read.children.isEmpty || (read.role != .textField && read.role != .textArea)) }
        var attribute: NSAccessibility.Attribute { read.role == .row ? .selected : .value }
        var shown: AttributeValue.Scalar? { read.values[attribute]?.scalar }
        var increment: Double? { read.values[.valueIncrement]?.number.flatMap { increment in increment > 0 ? increment : nil } }

        // --- [FOCUS]

        var receiving: InputRoute {
            get throws(AutomationError) {
                switch try element.inputWindow(using: session.connection.windows(), fallback: located) {
                case let number?: .window(number: number)
                case nil: throw .init(.absent)
                }
            }
        }

        func click() throws(AutomationError) -> ExecutionPlan {
            let revealed: ActionStep.Sample?
            switch sample {
            case let sample?: revealed = sample
            case nil:
                switch try element.offers(.scrollToVisibleAction) ? element.performAction(.scrollToVisibleAction) : nil {
                case .success?:
                    let batch = element.attributeBatch([.activationPoint, .position, .size])
                    revealed = ActionStep.Sample.aimed(within: batch.values.frame, at: batch.values[.activationPoint]?.point)
                case .some, nil: revealed = nil
                }
            }
            return switch (revealed, try element.inputWindow(using: session.connection.windows(), fallback: located)) {
            case (let sample?, let number?): .posting(route: .window(number: number), inputs: [Input(.button(.left), at: [sample])], readBack: .change)
            case (nil, _), (.some, nil): throw .init(.absent)
            }
        }

        func opened<Value>(_ target: AXUIElement, by action: NSAccessibility.Action, then: () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
            switch try await session.press(target, action: action) {
            case .success: try await then()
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
                    remote
                        ? selection.map { selection in element.writeAttribute(.selectedTextRange, value: selection) } ?? .attributeUnsupported
                        : element.writeAttribute(.focused, value: true as NSNumber)
                case .source, .window, .focused: nil
                }
            return switch written {
            case .success: Planned(window: located, plan: .posting(route: try receiving, inputs: typed, readBack: readBack), tried: tried, focusRef: step.action.ref)
            case .attributeUnsupported, .notImplemented, nil:
                switch try click() {
                case .posting(let route, let clicked, _): Planned(window: located, plan: .posting(route: route, inputs: clicked + typed, readBack: readBack), tried: tried, focusRef: step.action.ref)
                case .proven, .answered, .pressing, .opening: throw .init(.refused)
                }
            case let refused?: throw .init(refused, process: element.process, call: .action)
            }
        }

        // --- [PRESSING]

        func press(_ action: NSAccessibility.Action) async throws(AutomationError) -> Planned {
            let children: [AXUIElement] = !presented && accessible && action == .press && !read.actions.contains(.press) && read.role != .row ? read.children.map { id in handles[id.rawValue] } : []
            let checks =
                children.isEmpty
                ? []
                : await session.axWorkers.accessBatch(of: children) { target throws(WindowServerError) -> Bool in
                    let listed = target.actions()
                    return try listed.answer.answered(listed.actions, process: target.process)?.contains(.press) == true
                }
            let pressable: [AXUIElement] = try zip(children, checks).map { child, outcome throws(AutomationError) -> AXUIElement? in
                switch outcome {
                case .success(true): child
                case .success(false): nil
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            }.compactMap(\.self)
            return switch (action, from, pressable.count) {
            case _ where presented: planned(.proven(.change))
            case (_, _, 1): try await delegated(to: pressable[0])
            case (_, _, 2...): throw .init(.unmatched(SearchError(subject: "item", query: nil, candidates: pressable.map(\.diagnosticName))))
            case (.press, _, _) where drawn?.host != nil && read.role != .menuBarItem: planned(try click())
            case (.showMenu, _, _): planned(.opening(action: action))
            case (.press, .accessibility, _) where read.actions.contains(.press) && read.opensPopup: planned(.opening(action: action))
            case (.press, .accessibility, _) where read.role == .row && !read.actions.contains(.press): try selectRow()
            case (.press, .source, _), (.press, .window, _), (.press, .focused, _): planned(try click())
            case (_, .accessibility, _), (_, .source, _), (_, .window, _), (_, .focused, _): try await perform(action)
            }
        }

        func delegated(to child: AXUIElement) async throws(AutomationError) -> Planned {
            let inner = try await step.plan(on: child, in: session, presented: presented, policy: policy)
            return switch inner.plan {
            case .opening(let opening): Planned(window: inner.window ?? located, plan: try await opened(child, by: opening) { () -> ExecutionPlan in .answered(.change) })
            case .proven, .answered, .pressing, .posting: inner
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
                let writable: NSAccessibility.Attribute? = try listed.lazy.map { attribute in Result { () throws(AutomationError) in try ancestor.settable(attribute) ? attribute : nil } }.first {
                    outcome in outcome != .success(nil)
                }.flatMap { outcome throws(AutomationError) in try outcome.get() }
                return listed.isEmpty ? nil : (element: ancestor, attribute: writable)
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

        func perform(_ action: NSAccessibility.Action) async throws(AutomationError) -> Planned {
            let expectation = PressExpectation(checkMark: read.role == .menuItem, beforeMark: read.text(.menuItemMarkChar), beforeValue: read.values[.value]?.scalar)
            let deferred: ExecutionPlan? =
                action == .press && read.actions.contains(.press) && (read.role == .menuItem || read.subrole.map(Self.windowChromeSubroles.contains) == true)
                ? .pressing(element: AXElementHandle(element), action: action, readBack: nil, expectation: expectation) : nil
            switch deferred {
            case let plan?: return planned(plan)
            case nil:
                let answer = try await session.press(element, action: action)
                let pressing: AXUIElement? =
                    try answer == .actionUnsupported && action == .press
                    ? ActionStep.nearest(along: element.parentChain.dropFirst()) { ancestor throws(AutomationError) -> AXUIElement?? in
                        switch ancestor.role {
                        case .some(.window), .some(.application), .some(.webAreaRole): .some(nil)
                        case _ where try ancestor.offers(.press): .some(ancestor)
                        case .some, nil: nil
                        }
                    }.flatMap(\.self) : nil
                return switch (answer, action, pressing) {
                case (.success, _, _): planned(.proven(element.changed(by: action, expectation: expectation) ? .value : .accepted))
                case (.actionUnsupported, .press, let ancestor?):
                    try await acknowledged(session.press(ancestor, action: .press), by: ancestor, after: [.accessibility(.init(answer, process: element.process, call: .action))])
                case (.actionUnsupported, .press, nil): planned(try click(), [.accessibility(.init(answer, process: element.process, call: .action))])
                case (.actionUnsupported, _, _): try await namedAction(after: action)
                case (let result, _, _): try acknowledged(result, by: element)
                }
            }
        }

        private func acknowledged(_ result: AXError, by target: AXUIElement, after tried: [StepOutcome.Attempt] = []) throws(AutomationError) -> Planned {
            switch result {
            case .success: return planned(.proven(.accepted), tried)
            case let refused:
                let failure = AutomationError(refused, process: target.process, call: .action)
                return switch failure.reason {
                case .unansweredMayHaveRun: planned(.answered(.change), tried + [.accessibility(failure)])
                default: throw failure
                }
            }
        }

        private func namedAction(after requested: NSAccessibility.Action) async throws(AutomationError) -> Planned {
            let actions = element.actions().actions
            let labels = element.actionDescriptions(for: actions)
            let matching = actions.filter { action in action != requested && labels[action] == requested.rawValue }
            return switch (matching.count, matching.first) {
            case (1, let action?): try await acknowledged(session.press(element, action: action), by: element)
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
            let settable = try accessible && !(nonAtomicEditable && target.text != nil) ? element.settable(attribute) : false
            let menus = try await accessible && !settable && target.text != nil ? element.menus(maxDepth: policy.menuDepth, using: session.axWorkers) : []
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
                switch try await written(value) {
                case nil: planned(.proven(.value))
                case let failure? where asyncValueWrite && stepping == nil && failure.reason.is(\.readBack):
                    planned(.answered(.value(attribute: attribute, before: shown, after: value, masked: masked)))
                case let failure?
                where [.accessibility(AccessibilityStatus(.attributeUnsupported)), .accessibility(AccessibilityStatus(.notImplemented))].contains(failure.reason) || failure.reason.is(\.readBack):
                    switch (stepping, failure.reason[case: \.readBack]) {
                    case (let goal?, _): try approach(goal)
                    case (nil, .some(let after)) where after != shown: throw failure
                    case (nil, _): try await entered(value, as: target, at: ref, after: [.accessibility(failure)])
                    }
                case let failure?: throw failure
                }
            case (_, _, let item?, _) where accessible && (!menus.isEmpty || opening != nil): try await choose(item, listing: menus, opening: opening)
            case (_, _, _, let goal?): try approach(goal)
            case (_, _, _, nil): try await entered(value, as: target, at: ref, after: [])
            }
        }

        func written(_ value: AttributeValue.Scalar) async throws(AutomationError) -> AutomationError? {
            let answer: AXError =
                switch value.accessibility {
                case let boxed?: element.writeAttribute(attribute, value: boxed)
                case nil: throw .init(.refused)
                }
            let after = try answer == .success ? element.value(attribute)?.scalar : nil
            let tokenized: Bool =
                switch (answer, after, value) {
                case (.success, .text(let shown)?, .text(let goal)) where !goal.isEmpty && shown.contains("\u{FFFC}"):
                    try await tokens().contains { token in token.localizedCaseInsensitiveContains(goal) }
                default: false
                }
            return switch (answer, after, tokenized) {
            case (.success, _, true): nil
            case (.success, let after, false) where after.states(value, within: increment, masked: masked, emptyAllowsNewline: emptyAllowsNewline): nil
            case (.success, _, false): .init(.readBack(after))
            case (let refused, _, _): .init(refused, process: element.process, call: .action)
            }
        }

        private func tokens() async throws(AutomationError) -> [String] {
            let children: [AXUIElement] = try element.elements(.children)
            let childReads = children.isEmpty ? [] : await session.axWorkers.readAttributes(of: children, attributes: [.children, .title, .value, .description])
            let decoded: [(labels: [String], nested: [AXUIElement])] = try childReads.map { outcome throws(AutomationError) in
                switch outcome {
                case .success(let read):
                    (
                        labels: [read.values[.title]?.text, read.values[.value]?.text, read.values[.description]?.text].compactMap(\.self),
                        nested: (read.values[.children]?.elements ?? []).map { id in read.handles[id.rawValue] }
                    )
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: ([], [])
                case .failure(let failure): throw AutomationError(failure)
                }
            }
            let nested = decoded.flatMap(\.nested)
            let nestedReads = nested.isEmpty ? [] : await session.axWorkers.readAttributes(of: nested, attributes: [.title, .value, .description])
            let nestedLabels: [String] = Array(
                try nestedReads.map { outcome throws(AutomationError) -> [String] in
                    switch outcome {
                    case .success(let read): [read.values[.title]?.text, read.values[.value]?.text, read.values[.description]?.text].compactMap(\.self)
                    case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: []
                    case .failure(let failure): throw AutomationError(failure)
                    }
                }.joined())
            return decoded.flatMap(\.labels) + nestedLabels
        }

        func entered(_ value: AttributeValue.Scalar, as target: AttributeValue.Scalar, at ref: Int, after tried: [StepOutcome.Attempt]) async throws(AutomationError) -> Planned {
            let commit: [Input] = read.role == .textArea || read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil ? [] : [Input(.key(.special(.return)))]
            switch (target.text, value) {
            case (let text?, _):
                let current: AttributeValue.Scalar? =
                    switch (nonAtomicEditable, shown) {
                    case (true, nil), (true, .text("")): try element.textViaMarkers().map(AttributeValue.Scalar.text) ?? shown
                    default: shown
                    }
                let clear: [Input] = current.map { current in current.states(.text(""), emptyAllowsNewline: emptyAllowsNewline) } == true ? [] : [Input(.key(.character("a")), modifiers: [.command])]
                return try aim(clear + [Input(entering: text)] + commit, readBack: .value(attribute: attribute, before: current, after: target, masked: masked), tried: tried)
            case (nil, .bool):
                switch try await ActionStep(action: .press(ref: ref, action: .press), from: step.from).plan(on: element, in: session, presented: presented, policy: policy).reading(
                    .value(attribute: attribute, before: shown, after: value), after: tried)
                {
                case let planned?: return planned
                case nil: throw .init(.readBack(shown))
                }
            case (nil, .number), (nil, .text), (nil, .date), (nil, .rect): throw tried.last?.failure ?? .init(.readBack(shown))
            }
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
            let listed = try await menus.items(using: session.axWorkers)
            return switch listed.isEmpty && !presented ? action : nil {
            case let opening? where opening == .showMenu || read.opensPopup: planned(.opening(action: opening))
            case let opening?:
                try await pick(
                    item, among: listed, revealed: opened(element, by: opening) { () async throws(AutomationError) in try await element.menus(maxDepth: policy.menuDepth, using: session.axWorkers) })
            case nil: try await pick(item, among: listed, revealed: nil)
            }
        }

        func pick(_ item: String, among listed: [(element: AXUIElement, label: String?)], revealed: [AXUIElement]?) async throws(AutomationError) -> Planned {
            let entries: [(element: AXUIElement, label: String?)] =
                switch revealed {
                case let revealed?: try await revealed.items(using: session.axWorkers)
                case nil: listed
                }
            let matches = entries.filter { entry in entry.label == item }.map(\.element)
            return switch (matches.count, matches.first, entries.isEmpty) {
            case (1, let match?, _):
                switch (match.performAction(.press), read.role) {
                case (.success, .some(.menuButton)): planned(.proven(.accepted))
                case (.success, _): planned(.answered(.value(attribute: .value, before: read.values[.value]?.scalar, after: .text(item))))
                case (let refused, _): throw .init(refused, process: match.process, call: .action)
                }
            case (_, _, false): throw unlisted(item, cancelling: revealed ?? [], among: entries.compactMap(\.label))
            case (_, _, true): try await navigate(to: item, cancelling: revealed.map { _ in [element] } ?? [])
            }
        }

        func navigate(to item: String, cancelling menus: [AXUIElement]) async throws(AutomationError) -> Planned {
            let owned = try await [element].items(using: session.axWorkers).filter { entry in entry.label != nil }
            let state = element.attributeBatch([.selectedChildren, .value])
            let stateValues: [NSAccessibility.Attribute: AttributeValue] =
                switch state.answer {
                case .success: state.values
                case let refused where refused.isAbsent: [:]
                case let refused: throw element.failure(refused)
                }
            let selected: [AXUIElement] = (stateValues[.selectedChildren]?.elements ?? []).map { id in state.handles[id.rawValue] }
            let value: AttributeValue? = stateValues[.value]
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
            let value =
                switch read.text(.value) {
                case let text?: text
                case nil where !masked: try element.textViaMarkers() ?? ""
                case nil: ""
                }
            let unmatched = { AutomationError(.unmatched(SearchError(subject: "text", query: "\(range)", candidates: []))) }
            let found: NSRange? =
                switch range {
                case .text(let sought): value.range(of: sought).map { match in NSRange(match, in: value) }
                case .characters(let span)
                where span.lowerBound >= 0 && span.upperBound <= value.utf16.count
                    && [span.lowerBound, span.upperBound].allSatisfy({ offset in String.Index(utf16Offset: offset, in: value).samePosition(in: value.unicodeScalars) != nil }):
                    NSRange(span)
                case .characters: nil
                }
            let explicit = found.map { span in Result { () throws(AutomationError) in try select(span, of: value, replacing: text, offering: parameterized) } }
            switch (range, explicit) {
            case (_, .success(let plan)?): return plan
            case (_, .failure(let failure)?) where failure.reason[case: \.accessibility].map({ [.attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented].contains($0.code) }) != true:
                throw failure
            case (.text(let sought), _) where parameterized.contains(.selectTextWithCriteria):
                let criteria = [kAXSelectTextSearchStrings: [sought]] as CFDictionary
                let returned: CFTypeRef? = try element.parameterized(.selectTextWithCriteria, criteria)
                let selected = try element.value(.selectedText)?.text
                return switch (selected, text) {
                case (sought?, nil): planned(.proven(.value))
                case (sought?, let text?):
                    switch try element.value(.selectedTextRange)?.range {
                    case let actual?
                    where actual.length == sought.utf16.count && actual.location + actual.length <= value.utf16.count
                        && (value as NSString).substring(with: NSRange(location: actual.location, length: actual.length)) == sought:
                        try replaceSelection(with: text, at: NSRange(location: actual.location, length: actual.length), in: value)
                    case .some, nil: try replaceSelected(text, readBack: .change)
                    }
                case _ where (returned as? String) == sought: throw .init(.readBack(selected.map(AttributeValue.Scalar.text)))
                default: throw unmatched()
                }
            case (_, .failure(let failure)?): throw failure
            case (_, nil): throw unmatched()
            }
        }

        func select(_ span: NSRange, of value: String, replacing text: String?, offering parameterized: Set<NSAccessibility.ParameterizedAttribute>) throws(AutomationError) -> Planned {
            let marked = try parameterized.contains(.textMarkerRangeForUIElement) ? !element.settable(.selectedTextRange) : false
            let whole: CFTypeRef? = try marked ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
            let origin: Int? = try whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker).flatMap(element.index(of:))
            let offsets =
                origin.flatMap { origin -> [Int]? in
                    let end = origin.addingReportingOverflow(NSMaxRange(span))
                    return origin >= 0 && !end.overflow ? [origin + span.location, end.partialValue] : nil
                } ?? []
            let ends: [AXTextMarker] = try offsets.map { offset throws(AutomationError) -> CFTypeRef? in try element.parameterized(.textMarkerForIndex, offset as NSNumber) }.compactMap { raw in
                raw.flatMap(AXTextMarker.decode)
            }
            let marking: (range: AXTextMarkerRange, origin: Int)? = origin.flatMap { origin in ends.count == 2 ? (AXTextMarkerRangeCreate(nil, ends[0], ends[1]), origin) : nil }
            let selected: AXError =
                switch marking {
                case let marking?: element.writeAttribute(.selectedTextMarkerRange, value: marking.range)
                case nil: AXValue.encode(CFRange(location: span.location, length: span.length)).map { boxed in element.writeAttribute(.selectedTextRange, value: boxed) } ?? .illegalArgument
                }
            let landed: (location: Int, length: Int)? =
                switch (selected, marking) {
                case (.success, nil): try element.value(.selectedTextRange)?.range
                case (.success, (_, let origin)?):
                    switch element.rawAttribute(.selectedTextMarkerRange) {
                    case (.success, let raw), (.noValue, let raw), (.attributeUnsupported, let raw):
                        try raw.flatMap(AXTextMarkerRange.decode).flatMap { selection throws(AutomationError) -> (location: Int, length: Int)? in
                            try element.index(of: AXTextMarkerRangeCopyStartMarker(selection)).flatMap { start throws(AutomationError) -> (location: Int, length: Int)? in
                                try element.index(of: AXTextMarkerRangeCopyEndMarker(selection)).map { end in (location: start - origin, length: end - start) }
                            }
                        }
                    case (let refused, _): throw element.failure(refused)
                    }
                case (_, _): nil
                }
            let held = read.values[.selectedText]?.scalar
            let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
            let settled = landed.map { landed in landed == (span.location, span.length) } == true
            let unmoved = landed.flatMap { landed in read.values[.selectedTextRange]?.range.map { stated in landed == stated } } == true
            return switch (selected, settled, text) {
            case (.success, true, nil): planned(.proven(.value))
            case (.success, true, let inserted?): try replaceSelection(with: inserted, at: span, in: value)
            case (.success, false, nil) where unmoved && held != chosen && span.length > 0: planned(.answered(.value(attribute: .selectedText, before: held, after: chosen)))
            case (.success, false, _): throw .init(.readBack(try element.value(.selectedText)?.scalar))
            case (let refused, _, _): throw .init(refused, process: element.process, call: .action)
            }
        }

        private func replaceSelection(with inserted: String, at span: NSRange, in value: String) throws(AutomationError) -> Planned {
            let expected = (value as NSString).replacingCharacters(in: span, with: inserted)
            return switch expected == value {
            case true: planned(.proven(.unchanged))
            case false: try replaceSelected(inserted, readBack: .value(attribute: .value, before: .text(value), after: .text(expected), masked: masked))
            }
        }

        private func replaceSelected(_ inserted: String, readBack: ReadBack) throws(AutomationError) -> Planned {
            switch try element.settable(.selectedText) ? element.writeAttribute(.selectedText, value: inserted as CFString) : .attributeUnsupported {
            case .success: planned(readBack.is(\.change) ? .proven(.accepted) : .answered(readBack))
            case let refused where refused == .attributeUnsupported || refused == .notImplemented:
                Planned(
                    window: located, plan: .posting(route: try receiving, inputs: [Input(entering: inserted)], readBack: readBack),
                    tried: [.accessibility(AutomationError(refused, process: element.process, call: .action))], focusRef: step.action.ref)
            case let refused: throw .init(refused, process: element.process, call: .action)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [PLANNING]

    private static let planRequest = AXElementRequest(
        attributes: [
            .role, .subrole, .position, .size, .activationPoint, .window, .enabled, .chromeAXNodeId, .domIdentifier, .editableAncestor, .hasPopup, .value, .selected, .valueIncrement, .allowedValues,
            .selectedTextRange, .selectedText, .menuItemMarkChar, .children
        ], includeActions: true, includeSettableValue: true, includeRowCount: false, includeWindowID: true)

    func plan(on element: AXUIElement, in session: ApplicationSession, presented: Bool, policy: ActionPolicy) async throws(AutomationError) -> Planned {
        let (read, handles) = try element.element(requesting: Self.planRequest)
        let window = read.values[.window]?.element.map { id in handles[id.rawValue] }
        let modal = await session.modalWindow(for: action.ref)
        let named = modal ?? read.window ?? element.drawingWindowID ?? window?.drawingWindowID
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
            step: self, element: element, read: read, handles: handles, session: session, presented: presented, policy: policy, sample: sample, located: named ?? drawn?.number, drawn: drawn)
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

    private static let placeRequest = AXElementRequest(
        attributes: [.role, .subrole, .enabled, .position, .size], includeActions: false, includeSettableValue: true, includeRowCount: false, includeWindowID: true)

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
        let read = try element.element(requesting: Self.placeRequest).element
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
        let initial: CGRect? = owned.flatMap { number in arrangement.windowLedger.entries[number]?.lastAppliedFrame } ?? read.frame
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
    func inputWindow(using records: [WindowRecord], fallback: CGWindowID?) throws(AutomationError) -> CGWindowID? {
        let raw: CGWindowID? =
            switch drawingWindowID {
            case let id?: id
            case nil: try elements(.window).first?.drawingWindowID
            }
        let direct: CGWindowID? = raw.flatMap { id in records.first { row in row.id == id }.flatMap { row in row.ownerPID == actualProcess || row.ownerPID == process ? id : nil } }
        return direct ?? drawingWindow(using: records) ?? fallback
    }

    func textViaMarkers() throws(AutomationError) -> String? {
        try (parameterized(.textMarkerRangeForUIElement, self) as CFTypeRef?).flatMap { (whole: CFTypeRef) throws(AutomationError) -> CFTypeRef? in try parameterized(.stringForTextMarkerRange, whole)
        } as? String
    }

    func changed(by action: NSAccessibility.Action, expectation: ActionStep.PressExpectation) -> Bool {
        let attributes: [NSAccessibility.Attribute] = (action == .press && expectation.checkMark ? [.menuItemMarkChar] : []) + (action == .press && expectation.beforeValue != nil ? [.value] : [])
        return (attributes.isEmpty ? nil : attributeBatch(attributes)).map { batch in
            let marked: Bool =
                attributes.contains(.menuItemMarkChar)
                && batch.slots.first { slot in slot.attribute == .menuItemMarkChar }.map { slot in
                    switch slot.observation {
                    case .value(let value): value.text.flatMap { text in text.isEmpty ? nil : text } != expectation.beforeMark
                    case .refused(.noValue): expectation.beforeMark != nil
                    case .refused, .unanswered, .malformed: false
                    }
                } == true
            let valued: Bool = attributes.contains(.value) && batch.values[.value].map { value in value.scalar != expectation.beforeValue } == true
            return marked || valued
        } ?? false
    }

    func acceptsKeyboardFocus() throws(AutomationError) -> Bool {
        let processHolders: [AXUIElement] = try process.map { pid throws(AutomationError) in try AXUIElementCreateApplication(pid).elements(.focusedUIElement) } ?? []
        let remoteHolders: [AXUIElement] =
            try processHolders.isEmpty
            ? ([actualProcess, process.flatMap { pid in Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: pid) })[case: \.success] }].compactMap(\.self).first { pid in
                pid != process
            }.map { pid throws(AutomationError) in try AXUIElementCreateApplication(pid).elements(.focusedUIElement) } ?? []) : []
        let holders = processHolders.isEmpty ? remoteHolders : processHolders
        switch holders.contains(self) ? nil : attributeBatch([.focused, .window, .editableAncestor]) {
        case nil: return true
        case let ownRead?:
            let ownValues: [NSAccessibility.Attribute: AttributeValue] =
                switch ownRead.answer {
                case .success: ownRead.values
                case let refused where refused.isAbsent: [:]
                case let refused: throw failure(refused)
                }
            let ownEditable: AXUIElement? = ownValues[.editableAncestor]?.element.map { id in ownRead.handles[id.rawValue] }
            let holderReads: [(holder: AXUIElement, role: NSAccessibility.Role?, window: AXUIElement?, editable: AXUIElement?)] = holders.map { holder in
                let read = holder.attributeBatch([.role, .window, .editableAncestor])
                let role = read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
                let window = role == .window ? holder : read.values[.window]?.element.map { id in read.handles[id.rawValue] }
                let editable = read.values[.editableAncestor]?.element.map { id in read.handles[id.rawValue] }
                return (holder, role, window, editable)
            }
            let holderTargets: Bool =
                ownEditable.map(holders.contains) == true
                || holderReads.contains { entry in entry.editable == self || (ownEditable != nil && entry.editable == ownEditable) || entry.holder.ancestors.contains(self) }
            let ownWindow: CGWindowID? = holderTargets ? nil : (drawingWindowID ?? ownValues[.window]?.element.map { id in ownRead.handles[id.rawValue] }?.drawingWindowID)
            return holderTargets
                || (ownValues[.focused]?.bool == true
                    && holderReads.allSatisfy { entry in
                        ancestors.contains(entry.holder)
                            || entry.window.map { window in window.drawingWindowID != ownWindow && window.value(.subrole).value?.text.map(NSAccessibility.Subrole.init(rawValue:)) != .standardWindow }
                                == true
                    })
        }
    }

    fileprivate func menus(maxDepth depth: Int, using axWorkers: ProcessAXWorkerPool) async throws(AutomationError) -> [AXUIElement] {
        let children: [AXUIElement] = try depth > 0 ? elements(.children) : []
        let reads = children.isEmpty ? [] : await axWorkers.readAttributes(of: children, attributes: [.role])
        let classified: [(element: AXUIElement, role: NSAccessibility.Role?)] = try zip(children, reads).map { child, outcome throws(AutomationError) in
            switch outcome {
            case .success(let read): (child, read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)))
            case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: (child, nil)
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let direct = classified.compactMap { entry in entry.role == .menu || entry.role == .list ? entry.element : nil }
        let scrollAreas = classified.compactMap { entry in entry.role == .scrollArea ? entry.element : nil }
        let nested: [[AXElementHandle]] = try await Array(
            scrollAreas.map(AXElementHandle.init).async.map { area in
                await Result { () async throws(AutomationError) in try await area.element.menus(maxDepth: depth - 1, using: axWorkers).map(AXElementHandle.init) }
            }
        ).map { outcome throws(AutomationError) in try outcome.get() }
        return Array((direct + nested.joined().map(\.element)).uniqued())
    }

    fileprivate func index(of marker: AXTextMarker) throws(AutomationError) -> Int? {
        let raw: CFTypeRef? = try parameterized(.indexForTextMarker, marker)
        return (raw as? NSNumber).map(\.intValue).flatMap { index in index == NSNotFound ? nil : index }
    }
}

extension [AXUIElement] {
    fileprivate func items(using axWorkers: ProcessAXWorkerPool) async throws(AutomationError) -> [(element: AXUIElement, label: String?)] {
        let containerReads = isEmpty ? [] : await axWorkers.readAttributes(of: self, attributes: [.children])
        let entries: [AXUIElement] = Array(
            try containerReads.map { outcome throws(AutomationError) -> [AXUIElement] in
                switch outcome {
                case .success(let read): (read.values[.children]?.elements ?? []).map { id in read.handles[id.rawValue] }
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: []
                case .failure(let failure): throw AutomationError(failure)
                }
            }.joined())
        let entryReads = entries.isEmpty ? [] : await axWorkers.readAttributes(of: entries, attributes: [.title, .description, .value, .titleUIElement])
        let decoded: [(element: AXUIElement, titled: String?, titleElement: AXUIElement?, value: String?)] = try zip(entries, entryReads).map { entry, outcome throws(AutomationError) in
            switch outcome {
            case .success(let read):
                let titled = [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first { text in !text.isEmpty }
                let titleElement = titled == nil ? read.values[.titleUIElement]?.elements.first.map { id in read.handles[id.rawValue] } : nil
                return (entry, titled, titleElement, read.values[.value]?.text)
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let titleElements = decoded.compactMap(\.titleElement)
        let titleReads = titleElements.isEmpty ? [] : await axWorkers.readAttributes(of: titleElements, attributes: [.value])
        let titleTexts: [AXUIElement: String] = Dictionary(
            try zip(titleElements, titleReads).map { titleElement, outcome throws(AutomationError) -> (AXUIElement, String)? in
                switch outcome {
                case .success(let read): read.values[.value]?.text.map { text in (titleElement, text) }
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            }.compactMap(\.self)
        ) { first, _ in first }
        return decoded.map { entry in (entry.element, entry.titled ?? entry.titleElement.flatMap { element in titleTexts[element] } ?? entry.value) }
    }
}
