internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
public import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension RunningApplication {
    static var front: Self? {
        get throws(DomainError<AutomationReason>) {
            try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess().flatMap { pid in try all { application in application.processIdentifier == pid }.first } }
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

    nonisolated func delivered(
        _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, in reports: AsyncStream<Processed>?, clock: some Clock<Duration>
    ) async throws(DomainError<AutomationReason>) -> Bool {
        try await heard(
            proving.map { proving -> @Sendable (Processed) -> Bool in
                { report in
                    switch report {
                    case .event(proving.userData, proving.stateID): true
                    case .event, .idle: false
                    }
                }
            }, in: reports, clock: clock, within: policy.messagingTimeout, subject: "events delivered to \(instance.displayName)", expiring: .unansweredMayHaveRun)
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(DomainError<AutomationReason>) -> Bool {
        try await heard({ report in report == .idle }, in: reports, clock: clock, within: limit, subject: "main thread of \(instance.displayName)", expiring: nil)
    }

    private nonisolated func heard(
        _ wanted: (@Sendable (Processed) -> Bool)?, in reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration, subject: String, expiring expired: AutomationReason?
    ) async throws(DomainError<AutomationReason>) -> Bool {
        switch (wanted, reports) {
        case let (wanted?, reports?):
            switch (await Task.withTimeout(limit, clock: clock, { () async -> Processed? in await reports.first(where: wanted) }), expired) {
            case (.some(.some), _): true
            case (.some(nil), _): throw DomainError<AutomationReason>(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
            case (nil, let expired?): throw DomainError<AutomationReason>(subject: subject, reason: expired)
            case (nil, nil): false
            }
        case (nil, _), (_, nil): false
        }
    }

    // --- [EVENTS]

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (InstanceEvent.Change) async -> Matched?, in stream: some AsyncSequence<Message, Never> & Sendable, clock: some Clock<Duration>, within timeout: Duration? = nil
    ) async throws(DomainError<AutomationReason>) -> Matched? {
        let exited = DomainError<AutomationReason>(subject: "waiting on \(instance.displayName)", reason: .system(.noSuchProcess))
        return try await Task.withTimeout(timeout ?? policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> Matched? in
            let fresh = stream.reductions((newest: Int.min, message: Message?.none)) { (held: (newest: Int, message: Message?), message: Message) -> (newest: Int, message: Message?) in
                switch message.event?.sequence {
                case let replayed? where replayed <= held.newest: (held.newest, nil)
                case let sequence?: (sequence, message)
                case nil: (held.newest, message)
                }
            }
            let verdicts = fresh.compactMap { (held: (newest: Int, message: Message?)) async -> Result<Matched, DomainError<AutomationReason>>? in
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
            case (.menu, nil): inside(container) && target.window != nil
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
        _ = refused.map { failure in send(.failure(failure)) }
        return ref
    }

    package func intern(_ locators: [Locator]) -> [Int] { locators.map { locator in intern(locator.stored) } }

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
            ? Set(handleStore.located.values).union(handleStore.liveReferences.keys).union(
                ([applicationElement] + reconciliation.notifiedWindows.values).compactMap { element in handleStore.table[element] }) : nil
        live.map { live in handleStore.table.compactMap { element, id in live.contains(id) ? nil : element } }?.forEach { element in handleStore.forget(element) }
    }

    // --- [RECONCILIATION]

    func reconcile(_ marked: [AXUIElement: Set<NSAccessibility.Notification>]) throws(DomainError<AutomationReason>) {
        let noticed = { (names: Set<NSAccessibility.Notification>) -> [AXUIElement] in marked.filter { _, held in !held.isDisjoint(with: names) }.map(\.key) }
        let referenced = { (names: Set<NSAccessibility.Notification>) in noticed(names).compactMap { element in self.reference(of: element).map { ref in (element: element, ref: ref) } } }
        register()
        reconciliation.notifiedWindows.removeAll { _, element in marked[element]?.contains(.uiElementDestroyed) == true }
        let unnamed: [AXUIElement] = noticed(windowNamingNotifications).filter { element in !reconciliation.notifiedWindows.values.contains(element) && element.role == .window }
        let records: [WindowRecord] = unnamed.isEmpty ? [] : connection.windows()
        reconciliation.notifiedWindows.merge(unnamed.compactMap { element in element.drawingWindow(using: records).map { number in (number, element) } }) { _, element in element }
        referenced(movingNotifications).compactMap { element, ref in
            open[ref].flatMap { container in element.frame.map { frame in InstanceEvent.Change.moved(container: ref, kind: container.kind, frame: frame) } }
        }.forEach(emit)
        shut(referenced([.menuClosed]).compactMap { _, ref in open[ref] }.filter { menu in menu.kind == .menu })
        _ = try noticed([.menuOpened]).map { element throws(DomainError<AutomationReason>) in try track(element) }
        referenced([.selectedTextChanged]).compactMap { _, ref in handleStore.controls[ref].map { held in InstanceEvent.Change.selection(control: ref, kind: held.control.kind, evidence: .attribute) }
        }.forEach(emit)
        let changed: [AXUIElement] = marked.filter { (_: AXUIElement, names: Set<NSAccessibility.Notification>) -> Bool in
            names.contains(.valueChanged) && names.isDisjoint(with: invalidatingNotifications)
        }.map(\.key)
        let read: [(element: AXUIElement, shown: AccessibilityElement)?] = try changed.map {
            (element: AXUIElement) throws(DomainError<AutomationReason>) -> (element: AXUIElement, shown: AccessibilityElement)? in
            try readAvailable(element).map { (shown: AccessibilityElement) -> (element: AXUIElement, shown: AccessibilityElement) in (element: element, shown: shown) }
        }
        let (values, bars) = read.compactMap(\.self).partitioned { (entry: (element: AXUIElement, shown: AccessibilityElement)) -> Bool in entry.shown.role == .scrollBar }
        reconciliation.scrolled.formUnion(bars.compactMap { bar in bar.shown.values[.topLevelUIElement]?.element })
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
        _ = try updates.map(\.held.container).uniqued().compactMap { container in open[container] }.map { container throws(DomainError<AutomationReason>) in try observe(container, opener: nil) }
        let settled: Set<AXUIElement> = Set(bars.map(\.element) + restated.map(\.element))
        let rewalked: [AXUIElement] = marked.filter { element, names in !names.isDisjoint(with: invalidatingNotifications) || (names.contains(.valueChanged) && !settled.contains(element)) }.map(\.key)
        let touched: Set<AccessibilityElement.ID> = Set(
            try rewalked.map { element throws(DomainError<AutomationReason>) -> AccessibilityElement.ID? in
                switch reference(of: element).flatMap({ ref in handleStore.locator(ref) }).flatMap({ locator in root(of: locator) }) {
                case let rooted?: rooted
                case nil: try readAvailable(element).flatMap { read in read.values[.window]?.element ?? read.values[.topLevelUIElement]?.element }
                }
            }.compactMap(\.self))
        let selecting: Bool = marked.values.contains { names in !names.isDisjoint(with: windowSelectionNotifications) }
        let rereading: Bool = reconciliation.windowsChanged || marked.isEmpty || selecting || !rewalked.isEmpty || marked.values.contains { names in names.contains(.focusedUIElementChanged) }
        _ = try (rereading ? application() : nil).map { app throws(DomainError<AutomationReason>) in
            let focus: AccessibilityElement.ID? = app.values[.focusedUIElement]?.element.flatMap { element in element == focused ? nil : element }
            reconciliation.windowsChanged = false
            focused = focus ?? focused
            _ = focus.flatMap { element in handleStore.owners[element] }.flatMap { control in
                handleStore.controls[control].map { held in InstanceEvent.Change.focused(control: control, kind: held.control.kind) }
            }.map(emit)
            let windows: Set<AccessibilityElement.ID> = Set(app.values[.windows]?.elements ?? [])
            let known: Set<AccessibilityElement.ID> = Set(
                open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in handleStore.located[container.ref] })
            let selected: [AccessibilityElement.ID] =
                selecting ? [NSAccessibility.Attribute.mainWindow, .focusedWindow].compactMap { attribute in app.values[attribute]?.element }.filter(windows.contains) : []
            let full: Set<AccessibilityElement.ID> = touched.union(windows.subtracting(known)).union(selected)
            _ = try (windows != known || !full.isEmpty ? snapshot(of: app, full: full.union(app.menuBars)) : nil).map(merged)
        }
        noticed([.uiElementDestroyed]).forEach { element in handleStore.forget(element) }
    }

    func invalidate(window number: CGWindowID?) {
        _ = number.flatMap { number in open.values.first { container in container.window == number } }.flatMap { container in handleStore.located[container.ref] }.map { element in
            reconciliation.scrolled.insert(element)
        }
    }

    func forgetArrangement(of number: CGWindowID) {
        arrangement.windowLedger = arrangement.windowLedger.removing(number)
        arrangement.cycleStore = arrangement.cycleStore.removing(number)
        arrangement.stashLedger = arrangement.stashLedger.unstashing(number).ledger
        arrangement.arrangementWindows[number] = nil
    }

    // --- [ACTIVATION]

    public func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(DomainError<AutomationReason>) -> ActivationState {
        try requireOpen()
        let subject = "activating \(instance.displayName)"
        let activations: AsyncStream<Message>? = instance.isActive ? nil : messages()
        let behind: RunningApplication? = try RunningApplication.front.flatMap { application in application == instance ? nil : application }
        return switch (activations, activations.flatMap { activations in instance.application.activate() ? activations : nil }) {
        case (nil, _): .foreground
        case (_?, nil): throw DomainError<AutomationReason>(subject: subject, reason: .refused)
        case (_?, let raised?):
            switch try await next({ change in change[case: \.frontmost] == true ? ActivationState.foreground : nil }, in: raised, clock: clock) {
            case .some: .restored(back: behind?.application.activate() ?? false)
            case nil: throw DomainError<AutomationReason>(subject: subject, reason: .unanswered)
            }
        }
    }

    func reveal() -> Bool? {
        let hidden: Bool = instance.isHidden
        revealing = revealing || hidden
        return hidden ? instance.application.unhide() : nil
    }

    // --- [EXECUTION]

    func press(_ element: AXUIElement, action: NSAccessibility.Action) async throws(DomainError<AutomationReason>) -> AXError {
        let worker = try worker(for: element)
        let result = await worker.access(element) { target in target.performAction(action) }
        return try DomainError<AutomationReason>.catching { try result.value(for: instance.process.pid) }
    }

    func step<Value: Sendable>(_ body: @concurrent @Sendable () async throws(DomainError<AutomationReason>) -> Value) async throws(DomainError<AutomationReason>) -> Value {
        try requireOpen()
        steps += 1
        reconciliation.stepWindows = []
        register()
        updates.continuation.yield()
        defer {
            steps -= 1
            switch closed {
            case false: watch(mode)
            case true: break
            }
            stepped.yield(())
        }
        let result = await Self.$stepping.withValue(true) { await Result(catching: body) }
        return try result.get()
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(DomainError<AutomationReason>) -> Value) async throws(DomainError<AutomationReason>) -> Value {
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

    nonisolated func execute(
        arguments: [String: AppleEventValue]
    ) async throws(DomainError<AutomationReason>) -> (reply: AppleEventValue, written: Result<[URL], DomainError<AutomationReason>>, released: DomainError<AutomationReason>?) {
        let (subject, pid) = (instance.displayName, instance.process.pid)
        let url: URL =
            switch instance.bundleURL {
            case let url?: url
            case nil: throw DomainError<AutomationReason>(subject: subject, reason: .absent)
            }
        let dictionary = try await dictionaries.dictionary(of: DomainError<AutomationReason>.catching { try Installation(at: url) })
        let lift = { (failures: AggregateError<DomainError<AppleEventReason>>) in
            DomainError<AutomationReason>(
                subject: subject,
                reason: failures.remaining.isEmpty ? .event(failures.first) : .attempts(failures.errors.map { error in DomainError<AutomationReason>(subject: subject, reason: .event(error)) }))
        }
        let command = try dictionary.command(.script, taking: Set(arguments.keys)).mapError(lift).get()
        await [false, true].async.map { asking in (asking: asking, status: await NSAppleEventDescriptor(processIdentifier: pid).consent(to: command.eventClass, command.eventID, asking: asking)) }
            .prefix { answer in answer.asking || answer.status == OSStatus(errAEEventWouldRequireUserConsent) }.forEach { answer in
                await emit(.consenting(granted: answer.asking ? answer.status == OSStatus(noErr) : nil))
            }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(DomainError<AutomationReason>) in
            try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async throws(AggregateError<DomainError<AppleEventReason>>) in
                try await dictionary.send(command, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid))
            }
        }
        let reply = hold.value.mapError(lift)
        return (try reply.get(), written.mapError { error in DomainError<AutomationReason>(subject: subject, error) }, hold.released)
    }
}
