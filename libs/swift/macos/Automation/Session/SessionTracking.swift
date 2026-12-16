internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension RunningApplication {
    static var front: Self? {
        get throws(AutomationError) {
            try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess).flatMap { pid throws(AutomationError) in
                try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try all { application in application.processIdentifier == pid }.first }
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [PROCESSING]

    func processed() -> (reports: AsyncStream<Processed>, idling: Bool)? {
        let reports: AsyncStream<Processed>? =
            observer?[case: \.success] != nil && answered.contains(.eventProcessed)
            ? processing.stream {
                processingFollowed.withLock { followed in followed = true }
                return { [weak self] in
                    self?.processingFollowed.withLock { followed in followed = false }
                    self?.updates.continuation.yield()
                }
            } : nil
        register()
        return reports.map { reports in (reports, answered.contains(.mainThreadIdle)) }
    }

    nonisolated func delivered(_ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, in reports: AsyncStream<Processed>?, clock: some Clock<Duration>) async throws(AutomationError) -> Bool {
        try await heard(
            proving.map { proving -> @Sendable (Processed) -> Bool in
                { report in
                    switch report {
                    case .event(proving.userData, proving.stateID): true
                    case .event, .idle: false
                    }
                }
            }, in: reports, clock: clock, within: policy.messagingTimeout, expiring: .unansweredMayHaveRun)
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(AutomationError) -> Bool {
        try await heard({ report in report == .idle }, in: reports, clock: clock, within: limit, expiring: nil)
    }

    private nonisolated func heard(
        _ wanted: (@Sendable (Processed) -> Bool)?, in reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration, expiring expired: AutomationError.Reason?
    ) async throws(AutomationError) -> Bool {
        switch (wanted, reports) {
        case (let wanted?, let reports?):
            switch (await Task.withTimeout(limit, clock: clock, { () async -> Processed? in await reports.first(where: wanted) }), expired) {
            case (.some(.some), _): true
            case (.some(nil), _): throw AutomationError(Task.isCancelled ? .cancelled : .system(.noSuchProcess))
            case (nil, let expired?): throw AutomationError(expired)
            case (nil, nil): false
            }
        case (nil, _), (_, nil): false
        }
    }

    // --- [EVENTS]

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (InstanceEvent.Change) async -> Matched?, in stream: some AsyncSequence<Message, Never> & Sendable, clock: some Clock<Duration>, within timeout: Duration? = nil
    ) async throws(AutomationError) -> Matched? {
        let exited = AutomationError(.system(.noSuchProcess))
        return try await Task.withTimeout(timeout ?? policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> Matched? in
            let fresh = stream.reductions((newest: Int.min, message: Message?.none)) { (held: (newest: Int, message: Message?), message: Message) -> (newest: Int, message: Message?) in
                switch message.event?.sequence {
                case let replayed? where replayed <= held.newest: (held.newest, nil)
                case let sequence?: (sequence, message)
                case nil: (held.newest, message)
                }
            }
            let verdicts = fresh.compactMap { (held: (newest: Int, message: Message?)) async -> Result<Matched, AutomationError>? in
                switch held.message {
                case .event(let event): await match(event.change).map { matched in .success(matched) }
                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                case .state(.exited): .failure(exited)
                case .state(.running), .observation, nil: nil
                }
            }
            return try await verdicts.first { _ in true }?.get()
        }.flatMap(\.self)
    }

    func evidence(of change: InstanceEvent.Change, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            target.window.map { expected in number == expected || self.reconciliation.rows.first { row in row.number == number }?.parent == expected } ?? true
        }
        let inside = { (container: Int) -> Bool in windowed(self.open[container]?.window ?? target.placed[container]) }
        let owned = { (control: Int) -> Bool in self.handleStore.controls[control].map { held in inside(held.container) } == true }
        let aimed = { (control: Int) -> Bool in target.control.map { expected in expected == control } ?? owned(control) }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in
            switch (kind, target.control) {
            case (.menu, let opener?): self.openedBy[container]?.control.ref == opener
            case (_, _): inside(container)
            }
        }
        return switch change {
        case .value(let control, _, _) where aimed(control): .init(ref: control, change: .value)
        case .selection(let control, _, _) where aimed(control): .init(ref: control, change: .selection)
        case .title(let control) where aimed(control): .init(ref: control, change: .title)
        case .expanded(let control) where aimed(control): .init(ref: control, change: .expanded)
        case .focused(let control, _) where aimed(control): .init(ref: control, change: .focused)
        case .opened(let container, let kind, _, _, _) where shown(container, kind), .prompting(let container, let kind, _, _, _, _, _, _, _, _) where shown(container, kind):
            .init(ref: container, change: .opened)
        case .closed(let container, let kind, _, _) where shown(container, kind): .init(ref: container, change: .closed)
        case .moved(let container, let kind, _) where target.control == nil && shown(container, kind): .init(ref: container, change: .window)
        case .window(.shown, let window) where target.control == nil && windowed(window.number), .window(.created, let window) where target.control == nil && windowed(window.number),
            .window(.destroyed, let window) where target.control == nil && windowed(window.number):
            .init(ref: nil, change: .window)
        case .started, .opened, .closed, .prompting, .consenting, .focused, .value, .selection, .title, .expanded, .moved, .window, .frontmost, .hidden, .status, .announced, .reported, .sampled,
            .exited:
            nil
        }
    }

    func requireReachable(control: Int?, window: CGWindowID?) throws(AutomationError) {
        let containers = open
        let holder: Container? = control.flatMap { ref in handleStore.controls[ref]?.container }.flatMap { ref in containers[ref] }
        let lineage: Set<Int> = holder.map { start in Set(Swift.sequence(first: start.ref) { ref in containers[ref]?.parent.flatMap { parent in parent == ref ? nil : parent } }) } ?? []
        let aimed: CGWindowID? = window ?? holder?.window
        let blocking: Container? = containers.values.first { held in
            holder?.kind != .menu && held.modal && !held.closed && !lineage.contains(held.ref) && held.window != aimed
                && (held.parent.flatMap { parent in containers[parent]?.window }.map { owner in owner == aimed } ?? true)
        }
        switch blocking {
        case let modal?: throw .init(.covered(by: modal.title ?? modal.kind.rawValue))
        case nil: ()
        }
    }

    func placements() -> [Int: CGWindowID] { Dictionary(uniqueKeysWithValues: open.compactMapValues(\.window).map { ref, window in (ref, window) }) }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { ref in handleStore.controls[ref] }
        let drawn: Int? = held.flatMap { held in (open[held.container] ?? open[held.control.ref]).flatMap { reached in reached.kind == .menu || reached.opaque ? held.container : nil } }
        return drawn ?? window.flatMap { window in open.values.first { container in container.opaque && container.window == window } }?.ref ?? held?.control.ref
    }

    // --- [TABLES]

    func intern(_ element: AXUIElement) -> AccessibilityElement.ID { handleStore.intern(element) }

    func intern(_ locator: Locator) -> Int {
        let (ref, refused) = handleStore.intern(locator)
        switch refused {
        case let failure?: send(.failure(failure))
        case nil: ()
        }
        return ref
    }

    func intern(_ locators: [Locator]) -> [Int] { locators.map { locator in intern(locator.stored) } }

    var pasteboardReference: Int? { handleStore.locators.firstIndex(of: Pasteboard.locator(of: .general).stored) }

    func reference(of element: AXUIElement) -> Int? { handleStore.table[element].flatMap { id in handleStore.owners[id] } }

    func root(of locator: Locator) -> AccessibilityElement.ID? { handleStore.locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in handleStore.located[ref] } }

    func locate(_ tree: InterfaceTree) {
        handleStore.located.merge(tree.located) { _, read in read }
        handleStore.drawn.merge(tree.drawn) { _, read in read }
        handleStore.owners.merge(tree.located.map { ref, element in (element, ref) }) { _, read in read }
        handleStore.controls.merge(tree.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        let listed: [(Int, Int)] = tree.containers.flatMap { (container: Container) -> [(Int, Int)] in
            let unparented: [Control] = container.controls.filter { (control: Control) -> Bool in control.parent == nil || control.parent == control.ref }
            return unparented.chunked { (_: Control, next: Control) -> Bool in next.kind == .row }.flatMap { (run: ArraySlice<Control>) -> [(Int, Int)] in
                run.first.map { (collection: Control) -> [(Int, Int)] in collection.kind == .collection ? run.dropFirst().map { (row: Control) -> (Int, Int) in (row.ref, collection.ref) } : [] } ?? []
            }
        }
        handleStore.lists.merge(listed) { _, read in read }
        pruneHandles()
    }

    func pruneHandles() {
        let live: Set<AccessibilityElement.ID>? =
            handleStore.table.count > policy.handleLimit
            ? Set(handleStore.located.values).union(handleStore.liveHandleIDs).union(
                ([applicationElement] + reconciliation.notifiedWindows.values).compactMap { element in handleStore.table[element] }) : nil
        switch live {
        case let live?:
            handleStore.table.compactMap { element, id in live.contains(id) ? nil : element }.forEach { element in handleStore.forget(element) }
            reconciliation.walked = reconciliation.walked.filter { id, _ in live.contains(id) }
        case nil: ()
        }
    }

    // --- [RECONCILIATION]

    func reconcile(_ marked: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)]) throws(AutomationError) -> [AXUIElement: (
        names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant
    )] {
        let noticed = { (names: Set<NSAccessibility.Notification>) -> [AXUIElement] in marked.filter { _, held in !held.names.isDisjoint(with: names) }.map(\.key) }
        let referenced = { (names: Set<NSAccessibility.Notification>) in noticed(names).compactMap { element in self.reference(of: element).map { ref in (element: element, ref: ref) } } }
        let enclosing = { (ref: Int) -> [Int] in
            Array(Swift.sequence(first: ref) { held in self.open[held]?.parent.flatMap { parent in parent == held ? nil : parent } }.prefix(self.open.count + 1))
        }
        let holder = { (ref: Int) -> Int? in self.open[ref] != nil || self.bars[ref] != nil ? ref : self.handleStore.controls[ref]?.container }
        register()
        reconciliation.notifiedWindows.removeAll { _, element in marked[element]?.names.contains(.uiElementDestroyed) == true }
        let unnamed: [AXUIElement] = noticed(windowNamingNotifications).filter { element in !reconciliation.notifiedWindows.values.contains(element) && element.role == .window }
        let records: [WindowRecord] = unnamed.isEmpty ? [] : connection.windows()
        reconciliation.notifiedWindows.merge(unnamed.compactMap { element in element.drawingWindow(using: records).map { number in (number, element) } }) { _, element in element }
        referenced(movingNotifications).compactMap { element, ref in
            open[ref].flatMap { container in element.frame.map { frame in InstanceEvent.Change.moved(container: ref, kind: container.kind, frame: frame) } }
        }.forEach(emit)
        shut(referenced([.menuClosed]).compactMap { _, ref in open[ref] }.filter { menu in menu.kind == .menu })
        _ = try noticed([.menuOpened]).map { element throws(AutomationError) in try track(element) }
        referenced([.selectedTextChanged]).compactMap { _, ref in handleStore.controls[ref].map { held in InstanceEvent.Change.selection(control: ref, kind: held.control.kind, evidence: .attribute) }
        }.forEach(emit)
        let destroyed: Set<AXUIElement> = Set(noticed([.uiElementDestroyed]))
        let gone: Set<Int> = Set(destroyed.compactMap { element in reference(of: element).flatMap { ref in open[ref].flatMap { held in held.kind == .menu ? nil : ref } } })
        shut(open.values.filter { container in !gone.isDisjoint(with: enclosing(container.ref)) })
        let changed: [AXUIElement] = marked.filter { (element: AXUIElement, held: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)) -> Bool in
            held.names.contains(.valueChanged) && held.names.isDisjoint(with: invalidatingNotifications)
        }.map(\.key)
        let read: [(element: AXUIElement, shown: AccessibilityElement)?] = try changed.map { (element: AXUIElement) throws(AutomationError) -> (element: AXUIElement, shown: AccessibilityElement)? in
            try readAvailable(element).map { (shown: AccessibilityElement) -> (element: AXUIElement, shown: AccessibilityElement) in (element: element, shown: shown) }
        }
        let (values, scrollers) = read.compactMap(\.self).partitioned { (entry: (element: AXUIElement, shown: AccessibilityElement)) -> Bool in entry.shown.role == .scrollBar }
        reconciliation.scrolled.formUnion(scrollers.compactMap { bar in bar.shown.values[.topLevelUIElement]?.element })
        let restated = values.compactMap { element, shown -> (element: AXUIElement, held: (control: Control, container: Int), index: Int, value: AttributeValue?, characters: Int?)? in
            let held: (control: Control, container: Int)? = reference(of: element).flatMap { ref in handleStore.controls[ref] }.flatMap { held in
                held.control.kind.traits.holdsValueAttribute && held.control.subrole != .secureTextField ? held : nil
            }
            return held.flatMap { held in
                open[held.container]?.controls.firstIndex { control in control.ref == held.control.ref }.map { index in
                    (
                        element, held, index, shown.values[.value].flatMap { value in value.elements.isEmpty ? value : nil },
                        held.control.numberOfCharacters.flatMap { _ in shown.values[.numberOfCharacters]?.integer }
                    )
                }
            }
        }
        let updates = restated.filter { entry in entry.value != entry.held.control.value }
        updates.forEach { entry in
            handleStore.controls[entry.held.control.ref]?.control.value = entry.value
            handleStore.controls[entry.held.control.ref]?.control.numberOfCharacters = entry.characters
            open[entry.held.container]?.controls[entry.index].value = entry.value
            open[entry.held.container]?.controls[entry.index].numberOfCharacters = entry.characters
        }
        updates.compactMap { entry in entry.value.map { value in InstanceEvent.Change.value(control: entry.held.control.ref, kind: entry.held.control.kind, value: value) } }.forEach(emit)
        _ = try updates.map(\.held.container).uniqued().compactMap { container in open[container] }.map { container throws(AutomationError) in try observe(container) }
        let settled: Set<AXUIElement> = Set(scrollers.map(\.element) + restated.map(\.element))
        let rewalked: [AXUIElement] = marked.filter { element, held in
            let read: Bool = handleStore.table[element].flatMap { id in reconciliation.walked[id] }.map { walked in walked > held.since } == true
            return !read && (!held.names.isDisjoint(with: invalidatingNotifications) || (held.names.contains(.valueChanged) && !settled.contains(element)))
        }.map(\.key)
        let selecting: Bool = marked.values.contains { held in !held.names.isDisjoint(with: windowSelectionNotifications) }
        let rereading: Bool = reconciliation.windowsChanged || marked.isEmpty || selecting || !rewalked.isEmpty || marked.values.contains { held in held.names.contains(.focusedUIElementChanged) }
        let left: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] =
            try (rereading ? application() : nil).map { app throws(AutomationError) -> [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] in
                let focus: AccessibilityElement.ID? = app.values[.focusedUIElement]?.element.flatMap { element in element == focused ? nil : element }
                reconciliation.windowsChanged = false
                focused = focus ?? focused
                switch focus.flatMap({ element in handleStore.owners[element] }).flatMap({ control in
                    handleStore.controls[control].map { held in InstanceEvent.Change.focused(control: control, kind: held.control.kind) }
                }) {
                case let change?: emit(change)
                case nil: ()
                }
                let windows: Set<AccessibilityElement.ID> = Set(app.values[.windows]?.elements ?? [])
                let known: Set<AccessibilityElement.ID> = Set(
                    open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in handleStore.located[container.ref] })
                let (touched, surfacing) = rewalked.partitioned { element in marked[element].map { held in !held.names.isDisjoint(with: passiveSessionNotifications) } == true }
                let placed: [(element: AXUIElement, scope: AccessibilityElement.ID, above: [Int], created: Bool)] = touched.compactMap { element in
                    reference(of: element).flatMap(holder).flatMap { ref in handleStore.located[ref].map { scope in (element, scope, Array(enclosing(ref).dropFirst()), false) } }
                }
                let covered: Bool = windows.isSubset(of: placed.map(\.scope))
                let unplaced: [AXUIElement] = surfacing.filter { element in !destroyed.contains(element) } + (covered ? [] : touched.filter { element in
                    reference(of: element).flatMap(holder) == nil && !destroyed.contains(element)
                })
                let found: [(element: AXUIElement, scope: AccessibilityElement.ID, above: [Int], created: Bool)] = try unplaced.map {
                    element throws(AutomationError) -> (element: AXUIElement, scope: AccessibilityElement.ID, above: [Int], created: Bool)? in
                    let shown: AccessibilityElement? = try readAvailable(element)
                    let parent: Int? = shown?.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }.flatMap(holder)
                    let surfaced: Bool = [NSAccessibility.Role.sheet, .drawer, .popover].contains { role in shown?.role == role } && parent.map { parent in open[parent]?.parent == nil } == true
                    let top: AccessibilityElement.ID? = [NSAccessibility.Attribute.topLevelUIElement, .window].firstNonNil { attribute in shown?.values[attribute]?.element }
                    return switch (surfaced, shown, top) {
                    case (true, let shown?, _): (element, shown.id, parent.map(enclosing) ?? [], true)
                    case (false, _, let top?): (element, top, handleStore.owners[top].flatMap(holder).map { ref in Array(enclosing(ref).dropFirst()) } ?? [], false)
                    case (true, nil, _), (false, _, nil): nil
                    }
                }.compactMap(\.self)
                let units = placed + found
                let scopes: Set<AccessibilityElement.ID> = Set(units.map(\.scope))
                let kept = units.filter { unit in unit.created || !unit.above.contains { ref in handleStore.located[ref].map(scopes.contains) == true } }
                let (rest, created) = kept.partitioned(by: \.created)
                let opening: Set<AccessibilityElement.ID> = Set(created.map(\.scope)).union(windows.subtracting(known))
                let remaining: Set<AccessibilityElement.ID> = Set(rest.map(\.scope)).subtracting(opening)
                _ = try opening.isEmpty ? nil : merged(snapshot(of: app, full: opening))
                let deferring: Bool = !opening.isEmpty && !remaining.isEmpty
                _ = try !deferring && (!remaining.isEmpty || (opening.isEmpty && windows != known)) ? merged(snapshot(of: app, full: remaining)) : nil
                let waiting: Set<AXUIElement> = deferring ? Set(rest.map(\.element)) : []
                return marked.filter { element, _ in waiting.contains(element) }
            } ?? [:]
        let forgotten: [AXUIElement] = Array(destroyed)
        forgotten.forEach { element in handleStore.forget(element) }
        Dictionary(grouping: forgotten) { element in element.process ?? instance.process.pid }.forEach { pid, elements in
            Result { () throws(WindowServerError) in try axWorkers.worker(for: pid) }[case: \.success]?.forget(elements)
        }
        return left
    }

    func invalidate(window number: CGWindowID?) {
        switch number.flatMap({ number in open.values.first { container in container.window == number } }).flatMap({ container in handleStore.located[container.ref] }) {
        case let element?: reconciliation.scrolled.insert(element)
        case nil: ()
        }
    }

    // --- [ACTIVATION]

    public func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) -> ActivationState {
        try requireOpen()
        let activations: AsyncStream<Message>? = instance.isActive ? nil : messages()
        let behind: RunningApplication? = try RunningApplication.front.flatMap { application in application == instance ? nil : application }
        return switch (activations, activations.flatMap { activations in instance.application.activate() ? activations : nil }) {
        case (nil, _): .foreground
        case (_?, nil): throw AutomationError(.refused)
        case (_?, let raised?):
            switch try await next({ change in change[case: \.frontmost] == true ? ActivationState.foreground : nil }, in: raised, clock: clock) {
            case .some: .restored(back: behind?.application.activate() ?? false)
            case nil: throw AutomationError(.unanswered)
            }
        }
    }

    func reveal() -> Bool? {
        let hidden: Bool = instance.isHidden
        revealing = revealing || hidden
        return hidden ? instance.application.unhide() : nil
    }

    // --- [EXECUTION]

    func press(_ element: AXUIElement, action: NSAccessibility.Action) async throws(AutomationError) -> AXError {
        let worker = try worker(for: element)
        let result = await worker.access(element) { target in target.performAction(action) }
        return try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try result.get() }
    }

    func step<Value: Sendable>(_ body: @concurrent @Sendable () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        try requireOpen()
        steps += 1
        reconciliation.stepWindows = []
        register()
        updates.continuation.yield()
        defer {
            steps -= 1
            switch closed ? nil : mode {
            case let active?: watch(active)
            case nil: ()
            }
            stepped.yield(())
        }
        let result = await Self.$stepping.withValue(true) { await Result(catching: body) }
        return try result.get()
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let element: AXUIElement? =
            switch ref {
            case let ref?: try await resolve(ref)
            case nil: nil
            }
        return try body(element)
    }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { openCommandDocuments.append(contentsOf: documents) }

    var documentFiles: [URL] { openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }

    nonisolated func execute(arguments: [String: AppleEventValue]) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let pid = instance.process.pid
        let url: URL =
            switch instance.bundleURL {
            case let url?: url
            case nil: throw AutomationError(.absent)
            }
        let dictionary = try await dictionaries.dictionary(of: AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try Installation(at: url) })
        let lift = { (failures: AggregateError<ApplicationError>) in
            AutomationError(failures.remaining.isEmpty ? .event(failures.first) : .attempts(failures.errors.map { error in AutomationError(.event(error)) }))
        }
        let command = try dictionary.command(.script, taking: Set(arguments.keys)).mapError(lift).get()
        await [false, true].async.map { asking in (asking: asking, status: await NSAppleEventDescriptor(processIdentifier: pid).consent(to: command.eventClass, command.eventID, asking: asking)) }
            .prefix { answer in answer.asking || answer.status == OSStatus(errAEEventWouldRequireUserConsent) }.forEach { answer in
                await emit(.consenting(granted: answer.asking ? answer.status == OSStatus(noErr) : nil))
            }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async throws(AggregateError<ApplicationError>) in
                try await dictionary.send(command, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid))
            }
        }
        let reply = hold.value.mapError(lift)
        return (try reply.get(), written.mapError { error in AutomationError(.file(error)) }, hold.released)
    }
}
