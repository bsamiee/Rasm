internal import AppKit
package import AppleEvents
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Diagnostics
internal import Encoding
package import Errors
internal import Files
package import Foundation
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [REPORTS]

    func report(_ found: Result<CrashReport, DomainError<DiagnosticReason>>) {
        emit(found.map(InstanceEvent.Change.reported(report:)))
    }

    func mark(quitSent sent: Bool) {
        quitSent = sent
    }

    func processed() -> (reports: AsyncStream<Processed>, idling: Bool)? {
        guard !closed, case .success = observer, answered.contains(.eventProcessed) else { return nil }
        let source = processing.stream()
        let (reports, continuation) = AsyncStream<Processed>.makeStream()
        processingCount.withLock { count in count += 1 }
        let forwarder = Task {
            for await report in source {
                if case .terminated = continuation.yield(report) { break }
            }
            continuation.finish()
        }
        continuation.onTermination = { [weak self, updates] _ in
            forwarder.cancel()
            self?.processingCount.withLock { count in count -= 1 }
            updates.continuation.yield()
        }
        register()
        return (reports, answered.contains(.mainThreadIdle))
    }

    nonisolated func delivered(
        _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?,
        in reports: AsyncStream<Processed>?,
        clock: some Clock<Duration>,
    ) async throws(DomainError<AutomationReason>) -> Bool {
        guard let proving, let reports else { return false }
        let subject = "events delivered to \(instance.displayName)"
        return try await waitForProcessed(
            in: reports,
            clock: clock,
            within: policy.messagingTimeout,
            subject: subject,
            expired: DomainError<AutomationReason>(subject: subject, reason: .unansweredMayHaveRun),
        ) { report in
            if case .event(proving.userData, proving.stateID) = report { true } else { false }
        }
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(DomainError<AutomationReason>) -> Bool {
        guard let reports else { return false }
        return try await waitForProcessed(
            in: reports,
            clock: clock,
            within: limit,
            subject: "main thread of \(instance.displayName)",
            expired: nil,
        ) { report in
            if case .idle = report { true } else { false }
        }
    }

    private nonisolated func waitForProcessed(
        in reports: AsyncStream<Processed>,
        clock: some Clock<Duration>,
        within limit: Duration,
        subject: String,
        expired: DomainError<AutomationReason>?,
        matching predicate: @escaping @Sendable (Processed) -> Bool,
    ) async throws(DomainError<AutomationReason>) -> Bool {
        let wait: @Sendable () async throws(DomainError<AutomationReason>) -> Bool = { () async throws(DomainError<AutomationReason>) -> Bool in
            for await report in reports where predicate(report) { return true }
            throw DomainError<AutomationReason>(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
        return if let expired {
            try await Task.withTimeout(limit, expired: expired, clock: clock, wait)
        } else {
            try await Task.withTimeout(limit, clock: clock, wait) ?? false
        }
    }

    // --- [TABLES]

    func intern(_ element: AXUIElement) -> Int {
        handleStore.intern(element)
    }

    func reference(of element: AXUIElement) -> Int? {
        handleStore.table[element].flatMap { id in handleStore.owners[id] }
    }

    func intern(_ locator: Locator) -> Int {
        let (inserted, ref) = handleStore.locators.append(locator)
        guard inserted else { return ref }
        switch handleStore.tableFile.handle {
            case .success(let handle):
                do { _ = try handle.raw.writeAll(JSONLines.encode(locator.steps)) } catch {
                    send(.failure(DomainError<AutomationReason>(subject: handleStore.tableFile.url.path(percentEncoded: false), cause: error)))
                }
            case .failure(let failure): send(.failure(failure))
        }
        return ref
    }

    package func intern(_ locators: [Locator]) -> [Int] {
        locators.map { locator in intern(locator.stored) }
    }

    func root(of locator: Locator) -> Int? {
        handleStore.locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in handleStore.located[ref] }
    }

    func locate(_ tree: InterfaceTree) {
        handleStore.located.merge(tree.located) { _, read in read }
        handleStore.drawn.merge(tree.drawn) { _, read in read }
        handleStore.owners.merge(tree.located.map { ref, element in (element, ref) }) { _, read in read }
        handleStore.controls.merge(tree.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        let memberships: [(Int, Int)] = tree.containers.flatMap { (container: Container) -> [(Int, Int)] in
            let top: [Control] = container.controls.filter { control in control.parent == nil || control.parent == control.ref }
            let collectionIndices: [Int] = top.indices.filter { index in top[index].kind == .collection }
            return collectionIndices.flatMap { (index: Int) -> [(Int, Int)] in
                let ownerRef: Int = top[index].ref
                let rows = top[(index + 1)...].prefix { control in control.kind == .row }
                return rows.map { row in (row.ref, ownerRef) }
            }
        }
        handleStore.lists.merge(memberships) { _, latest in latest }
        pruneHandlesIfNeeded()
    }

    func pruneHandlesIfNeeded() {
        guard handleStore.table.count > policy.handleLimit else { return }
        let live: Set<Int> = Set(handleStore.located.values)
            .union(reconciliation.notifiedWindows.values.compactMap { element in handleStore.table[element] })
            .union([handleStore.table[applicationElement]].compactMap(\.self))
        let stale = handleStore.table.filter { _, id in !live.contains(id) }.keys
        for element in stale { handleStore.forget(element) }
    }

    // --- [ENHANCED_UI]

    func shifted() -> Bool {
        let read = applicationElement.attributes([.enhancedUserInterface, .manualAccessibility])
        guard read.answer == .success else { return false }
        let now: Bool = read.values[.enhancedUserInterface]?.bool == true || read.values[.manualAccessibility]?.bool == true
        let changed: Bool = now != (assistance == .manual)
        if now { assistance = .manual }
        return changed
    }

    // --- [RECONCILIATION]

    func reconcile(_ marked: [AXUIElement: Set<NSAccessibility.Notification>]) throws(DomainError<AutomationReason>) {
        register()
        reconciliation.notifiedWindows = reconciliation.notifiedWindows.filter { _, element in marked[element]?.contains(.uiElementDestroyed) != true }
        let windowRecords = WindowCatalog(connection: connection).allWindows(options: [.spaces])
        for (element, names) in marked where !names.isDisjoint(with: windowNamingNotifications) && !reconciliation.notifiedWindows.values.contains(element) {
            if element.role == .window, let number = element.drawingWindow(using: windowRecords) { reconciliation.notifiedWindows[number] = element }
        }
        for (element, names) in marked where !names.isDisjoint(with: movingNotifications) {
            guard let ref = reference(of: element), let container = open[ref], let frame = element.frame else { continue }
            emit(.moved(container: ref, kind: container.kind, frame: frame))
        }
        for (element, names) in marked where names.contains(.menuClosed) {
            guard let ref = reference(of: element), let menu = open[ref], menu.kind == .menu else { continue }
            shut(menu)
        }
        for (element, names) in marked where names.contains(.menuOpened) { try track(element) }
        for (element, names) in marked where names.contains(.selectedTextChanged) {
            guard let ref = reference(of: element), let held = handleStore.controls[ref] else { continue }
            emit(.selection(control: ref, kind: held.control.kind, evidence: .attribute))
        }
        let changed: [AXUIElement: AccessibilityElement] = Dictionary(
            uniqueKeysWithValues: try marked.map { entry throws(DomainError<AutomationReason>) -> (AXUIElement, AccessibilityElement)? in
                guard entry.value.contains(.valueChanged), entry.value.isDisjoint(with: invalidatingNotifications) else { return nil }
                return try readAvailable(entry.key).map { element in (entry.key, element) }
            }.compactMap(\.self)
        )
        let scrollBars: [AXUIElement: AccessibilityElement] = changed.filter { entry in entry.value.role == .scrollBar }
        reconciliation.scrolled.formUnion(scrollBars.values.compactMap { bar in bar.values[.topLevelUIElement]?.element })
        let restatable = changed.compactMap { element, shown -> (element: AXUIElement, shown: AccessibilityElement, ref: Int, held: (control: Control, container: Int), index: Int)? in
            guard scrollBars[element] == nil,
                let ref = reference(of: element), let held = handleStore.controls[ref], held.control.kind.holdsValueAttribute,
                held.control.subrole != .secureTextField,
                let index = open[held.container]?.controls.firstIndex(where: { control in control.ref == ref })
            else { return nil }
            return (element, shown, ref, held, index)
        }
        let restated = Set(scrollBars.keys).union(restatable.map(\.element))
        for (_, shown, ref, held, index) in restatable {
            let value: AttributeValue? = shown.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            guard value != held.control.value else { continue }
            let characters: Int? = held.control.numberOfCharacters.flatMap { _ in shown.values[.numberOfCharacters]?.integer }
            handleStore.controls[ref]?.control.value = value
            handleStore.controls[ref]?.control.numberOfCharacters = characters
            open[held.container]?.controls[index].value = value
            open[held.container]?.controls[index].numberOfCharacters = characters
            if let value { emit(.value(control: ref, kind: held.control.kind, value: value)) }
            if let container = open[held.container] { try observe(container, opener: nil) }
        }
        let rewalked: [AXUIElement: Set<NSAccessibility.Notification>] = marked.filter { element, names in
            !names.isDisjoint(with: invalidatingNotifications) || (names.contains(.valueChanged) && !restated.contains(element))
        }
        let touched: Set<Int> = Set(
            try rewalked.keys.map { element throws(DomainError<AutomationReason>) -> Int? in
                guard let rooted = reference(of: element).flatMap({ ref in root(of: handleStore.locators[ref]) }) else {
                    return try readAvailable(element).flatMap { read in read.values[.window]?.element ?? read.values[.topLevelUIElement]?.element }
                }
                return rooted
            }.compactMap(\.self)
        )
        let selectedWindow: Bool = marked.values.contains { names in !names.isDisjoint(with: windowSelectionNotifications) }
        let refocused: Bool = marked.values.contains { names in names.contains(.focusedUIElementChanged) }
        if reconciliation.windowsChanged || marked.isEmpty || selectedWindow || refocused || !rewalked.isEmpty {
            let app = try application()
            reconciliation.windowsChanged = false
            if let element = app.values[.focusedUIElement]?.element, element != focused {
                focused = element
                if let control = handleStore.owners[element], let held = handleStore.controls[control] { emit(.focused(control: control, kind: held.control.kind)) }
            }
            let windows: Set<Int> = Set(app.values[.windows]?.elements ?? [])
            let known: Set<Int> = Set(open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in handleStore.located[container.ref] })
            let selected: [Int] = selectedWindow ? [NSAccessibility.Attribute.mainWindow, .focusedWindow].compactMap { attribute in app.values[attribute]?.element }.filter(windows.contains) : []
            let full: Set<Int> = touched.union(windows.subtracting(known)).union(selected)
            if windows != known || !full.isEmpty { _ = try merged(try snapshot(of: app, full: full)) }
        }
        for (element, names) in marked where names.contains(.uiElementDestroyed) {
            handleStore.forget(element)
        }
    }

    // --- [EXECUTION_AND_OBSERVATION]

    package func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(DomainError<AutomationReason>) -> ActivationState {
        let subject = "activating \(instance.displayName)"
        let ahead: Bool = instance.isActive
        let activations = messages()
        let frontPID: pid_t = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess()) ?? instance.process.pid
        let front: RunningApplication? =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try RunningApplication.all { app in app.processIdentifier == frontPID }.first }) {
                case .success(let app): app
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        if !ahead {
            guard instance.activate() else { throw DomainError<AutomationReason>(subject: subject, reason: .refused) }
        }
        let seen: Void? = if ahead { () } else { try await next({ change in change[case: \.frontmost] == true ? () : nil }, in: activations, clock: clock) }
        if seen == nil { throw DomainError<AutomationReason>(subject: subject, reason: .unanswered) }
        if !ahead, let front, front != instance { _ = front.activate() }
        return ahead ? .foreground : .restored(back: front != nil && front != instance)
    }

    func reveal() -> Bool? {
        guard instance.isHidden else { return nil }
        revealing = true
        return instance.unhide()
    }

    private func consent() async {
        let process: pid_t = instance.process.pid
        let read: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: false)
        guard read == OSStatus(errAEEventWouldRequireUserConsent) else { return }
        emit(.consenting(granted: nil))
        let answer: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: true)
        emit(.consenting(granted: answer == OSStatus(noErr)))
    }

    func forgetArrangement(of number: CGWindowID) {
        arrangement.windowLedger = arrangement.windowLedger.removing(number)
        arrangement.stashLedger = arrangement.stashLedger.clearingPersistedCommand(for: number)
        arrangement.arrangementWindows.removeValue(forKey: number)
    }

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (InstanceEvent.Change) async -> Matched?,
        in stream: some AsyncSequence<Message, Never> & Sendable,
        clock: some Clock<Duration>,
        within timeout: Duration? = nil,
    ) async throws(DomainError<AutomationReason>) -> Matched? {
        let subject = "waiting on \(instance.displayName)"
        let found: Matched?? = try await Task.withTimeout(timeout ?? policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> Matched? in
            var replayed: Int = .min
            for await message in stream {
                switch message {
                    case .event(let event):
                        if event.sequence > replayed, let matched = await match(event.change) { return matched }
                        replayed = max(replayed, event.sequence)
                    case .failure(let failure): throw failure
                    case .state(.failed(let failure)): throw failure
                    case .state(.exited): throw DomainError<AutomationReason>(subject: subject, reason: .system(.noSuchProcess))
                    case .state, .observation: continue
                }
            }
            return nil
        }
        return found.flatMap(\.self)
    }

    func placements() -> [Int: CGWindowID] {
        Dictionary(open.values.compactMap { container in container.window.map { window in (container.ref, window) } }) { first, _ in first }
    }

    func evidence(of change: InstanceEvent.Change, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            target.window.map { expected in number == expected || self.reconciliation.rows.first { row in row.number == number }?.parent == expected } ?? true
        }
        let inside = { (container: Int) -> Bool in windowed(self.open[container]?.window ?? target.placed[container]) }
        let owned = { (control: Int) -> Bool in self.handleStore.controls[control].map { held in inside(held.container) } == true }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in inside(container) || kind == .menu }
        return switch change {
            case .value(let control, _, _) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .value)
            case .selection(let control, _, _) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .selection)
            case .title(let control) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .title)
            case .expanded(let control) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .expanded)
            case .focused(let control, _) where owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .focused)
            case .opened(let container, let kind, _, _, _) where shown(container, kind),
                .prompting(let container, let kind, _, _, _, _, _, _, _, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .opened)
            case .closed(let container, let kind, _, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .closed)
            case .window(.shown, let window), .window(.created, let window), .window(.destroyed, let window):
                windowed(window.number) ? ActionStep.StepOutcome.Evidence(ref: nil, change: .window) : nil
            case .moved(let container, let kind, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .window)
            default: nil
        }
    }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { ref in handleStore.controls[ref] }
        let reached: Container? = held.flatMap { held in open[held.container] } ?? control.flatMap { ref in open[ref] }
        let hollow: Container? = open.values.first { container in container.opaque && container.window != nil && container.window == window }
        return switch (held, reached) {
            case (.some(let held), .some(let container)) where container.kind == .menu: held.container
            case (.some(let held), .some(let container)) where container.opaque: held.container
            case (_, _): hollow?.ref ?? held?.control.ref
        }
    }

    @concurrent
    nonisolated static func press(_ element: AXUIElement, action: NSAccessibility.Action, within timeout: Duration) async throws(DomainError<AutomationReason>) -> AXError {
        let subject = "messaging timeout on \(element.diagnosticName)"
        let timed = element.setMessagingTimeout(Float(timeout / 2 / .seconds(1)))
        guard timed == .success else { throw DomainError<AutomationReason>(timed, subject: subject, process: element.process) }
        let answer = element.performAction(action)
        let restored = element.setMessagingTimeout(0)
        guard restored == .success else {
            let failure = DomainError<AutomationReason>(restored, subject: subject, process: element.process)
            throw answer == .success
                ? failure
                : DomainError<AutomationReason>(
                    subject: subject,
                    reason: .attempts([
                        DomainError<AutomationReason>(answer, subject: "\(action.rawValue) on \(element.diagnosticName)", process: element.process, call: .action), failure,
                    ]),
                )
        }
        return answer
    }

    nonisolated func step<Value: Sendable, Failure: Error>(_ body: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        await hold(1)
        let outcome: Result<Value, Failure> = await Self.$stepping.withValue(true) { await Result(catching: body) }
        await hold(-1)
        return try outcome.get()
    }

    private func hold(_ change: Int) {
        steps.running += change
        if change > 0 { reconciliation.stepWindows.removeAll() }
        if steps.running == 0 {
            register()
            for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        }
    }

    func invalidate(window number: CGWindowID) {
        let elementID = open.values.first { container in container.window == number }.flatMap { container in handleStore.located[container.ref] }
        if let elementID { reconciliation.scrolled.insert(elementID) }
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(DomainError<AutomationReason>) -> Value) async throws(DomainError<AutomationReason>) -> Value {
        let element: AXUIElement? = if let ref { try await resolve(ref) } else { nil }
        return try body(element)
    }

    func faults(since began: Date) async -> Result<[LogEntry], DomainError<DiagnosticReason>> {
        await Result { () async throws(DomainError<DiagnosticReason>) in
            try await LogEntry.history(of: .process(instance.process), since: began, limit: .max, levels: [.fault])
        }
    }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) {
        openCommandDocuments.append(contentsOf: documents)
    }

    var documentFiles: [URL] {
        openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL)
    }

    package nonisolated func execute(
        arguments: [String: AppleEventValue],
        dictionaries: ScriptingDictionaries,
    ) async throws(DomainError<AutomationReason>) -> (reply: AppleEventValue, written: Result<[URL], DomainError<AutomationReason>>, released: DomainError<AutomationReason>?) {
        guard let url = instance.bundleURL else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .absent) }
        await consent()
        let installation: Installation =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try Installation(at: url) }) {
                case .success(let installation): installation
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let dictionary = try await dictionaries.dictionary(of: installation)
        let pid = instance.process.pid
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(DomainError<AutomationReason>) in
            try await foregroundGrant.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async throws(AggregateError<DomainError<AppleEventReason>>) in try await dictionary.send(nil, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid)) },
            )
        }
        let subject = instance.displayName
        let reply: Result<AppleEventValue, DomainError<AutomationReason>> = hold.value.mapError { failures in
            let wrapped: [DomainError<AutomationReason>] = failures.errors.map { error in DomainError<AutomationReason>(subject: subject, reason: .event(error)) }
            return wrapped.count > 1 ? DomainError<AutomationReason>(subject: subject, reason: .attempts(wrapped)) : wrapped[0]
        }
        return (try reply.get(), written.mapError { error in DomainError<AutomationReason>(subject: instance.displayName, cause: error) }, hold.released)
    }
}
