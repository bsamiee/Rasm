internal import Accessibility
internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Applications
internal import Concurrency
internal import CoreGraphics
internal import Foundation
internal import Interface
internal import Observation
internal import Privacy
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class Inspection {
    struct ExitTarget: Equatable {
        let processes: Set<ProcessInstance>
        let source: UUID
    }

    enum Notice {
        case failure(String)
        case copied(String)

        var text: String {
            switch self {
            case .failure(let text), .copied(let text): text
            }
        }
    }

    private static let timeout: Duration = .seconds(2)
    private static let observationTimeout: Duration = .milliseconds(500)

    private(set) var applications: [RunningApplication] = []
    private(set) var access = UUID()
    private(set) var permission = Permission.accessibility
    private(set) var host: ProcessInstance?
    private(set) var source = UUID()
    private(set) var notice: Notice?
    private(set) var details = ElementInspection()
    private(set) var focusIssue: String?
    private(set) var destroyed: Set<Element> = []
    private(set) var selection = UUID()
    private(set) var directedSelection: UUID?
    private(set) var selected: Row.ID?
    private(set) var outline = Outline<Row>([])
    @ObservationIgnored private var hovered: Row.ID?
    let highlight = ElementHighlight()
    private(set) var expanded: Set<Row.ID> = []
    private(set) var tracking: UUID?
    var highlights = false {
        didSet {
            hovered = nil
            displayChanged()
        }
    }
    var followsFocus: Bool {
        get { tracking != nil }
        set {
            (pendingFocus, focusIssue) = (nil, nil)
            switch newValue {
            case true: (tracking, notice) = (UUID(), nil)
            case false: tracking = nil
            }
            endHover()
        }
    }

    private var work: (id: UUID, task: Task<Void, Never>, pick: ClosedRange<Date>?)?
    private var grants: Set<Permission> = []
    @ObservationIgnored private var pendingFocus: Element?
    private var registrations: [Element: String] = [:]
    private var change: NSAccessibility.Notification?
    @ObservationIgnored private var client: AccessibilityClient?
    @ObservationIgnored private var applicationChanges: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var minimizedWindow = false
    private var containingWindow: WindowOwner = .unresolved

    var busy: Bool { work != nil }
    var pickInterval: ClosedRange<Date>? { work?.pick }
    var unrestricted: Bool { grants.contains(.accessibility) }
    var allowed: Bool { unrestricted || grants.contains(permission) }
    var pointerScope: ProcessInstance? {
        switch host {
        case let process? where !unrestricted: process
        default: nil
        }
    }
    var observation: String? {
        let messages = [change.map { "Latest change · " + $0.rawValue }, containingWindow.issue].compactMap(\.self) + registrations.values.sorted()
        return switch row {
        case let item? where destroyed.contains(item.element): "Element removed. Live reads are unavailable."
        case .some where removed: "Containing window closed. Live reads are unavailable."
        default: messages.first.map { _ in messages.joined(separator: "\n") }
        }
    }
    var application: RunningApplication? { applications.first { $0.process == host } }
    var root: Row? { outline.rows.first?.item }
    var row: Row? { selected.flatMap { outline[$0]?.item } }
    var sample: Hierarchy<Element>? { row?.capture?.graph }
    var exitTarget: ExitTarget { ExitTarget(processes: Set([host, root?.element.process, row?.element.process, containingWindow.element?.process].compactMap(\.self)), source: source) }
    var limitReached: Bool { outline.rows.count >= HierarchyCapture.rowLimit }
    var removed: Bool { row.map { destroyed.contains($0.element) } == true || containingWindow.element.map(destroyed.contains) == true }
    var canRead: Bool { allowed && !removed && sample != nil }
    var canReload: Bool { allowed && row != nil && !busy && !removed }

    private func present(_ notice: Notice) {
        self.notice = notice
        AccessibilityNotification.Announcement(notice.text).post()
    }

    // --- [APPLICATIONS]

    func reloadApplications() { applicationChanges?.yield() }

    @concurrent private nonisolated static func runningApplications() async throws(ApplicationError) -> [RunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let running = try await RunningApplication.all { candidate in
            candidate.processIdentifier != ownPID && (candidate.activationPolicy == .regular || candidate.activationPolicy == .accessory)
        }
        return running.sorted { left, right in left.displayName.localizedStandardCompare(right.displayName) == .orderedAscending }
    }

    private func followApplications(ownedBy owner: AccessibilityClient) async {
        let (changes, update) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        applicationChanges = update
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { _, _ in update.yield() }
        defer { observation.invalidate() }
        await changes.forEach { _ in
            do {
                let running = try await Self.runningApplications()
                guard self.client === owner, !Task.isCancelled else { return }
                applications = running
            } catch where !Task.isCancelled && self.client === owner { notice = .failure(String(describing: error)) } catch { return }
        }
    }

    func foreground() {
        access = UUID()
        reloadApplications()
    }

    @concurrent nonisolated func followAccess(_ token: UUID) async {
        let permissions: Set<Permission> = [.accessibility, await permission]
        do throws(PrivacyError) {
            try await Permission.changes(of: permissions).forEach { statuses in await self.applyAccess(statuses, for: token) }
        } catch { await applyAccess(Dictionary(uniqueKeysWithValues: permissions.map { ($0, $0.status()) }), for: token) }
    }

    private func applyAccess(_ statuses: [Permission: Permission.Status], for token: UUID) {
        guard token == access, client != nil, !Task.isCancelled else { return }
        let prior = (allowed: allowed, unrestricted: unrestricted)
        grants = Set(statuses.filter { $0.value == .granted }.keys)
        switch (allowed, host, root) {
        case (false, _, _) where prior.allowed || root != nil || busy: reset(to: nil, host: host)
        case (true, let process?, nil) where !busy: open(process)
        case (true, let process?, _) where prior.unrestricted && !unrestricted: open(process)
        default: break
        }
    }

    func open(_ process: ProcessInstance?) {
        switch (process, client) {
        case (let process?, let client?) where unrestricted || process == host && allowed:
            do throws(AccessibilityError) { reset(to: try client.application(process), host: process) } catch {
                reset(to: nil, host: process)
                present(.failure(String(describing: error.cause)))
            }
        default: reset(to: nil, host: process)
        }
    }

    // --- [SELECTION]

    func focus() {
        guard allowed, let host, let client else { return }
        find(host: host) { () async throws(AccessibilityError) in try await client.application(host).focusedUIElement(priority: .high, timeout: Self.timeout) }
    }

    func pick() {
        guard allowed, let client else { return }
        let scope = pointerScope
        let delay: Duration = .seconds(3)
        let start = Date.now
        AccessibilityNotification.Announcement("Move the pointer over the element to inspect. Sampling in \(Int(delay / .seconds(1))) seconds.").post()
        find(host: scope, pick: start...start.addingTimeInterval(delay / .seconds(1))) { () async throws(AccessibilityError) -> Element? in
            do { try await Task.sleep(for: delay) } catch { throw .cancelled }
            switch CGEvent(source: nil)?.location {
            case let point?:
                let origin = try scope.map { process throws(AccessibilityError) in try client.application(process) } ?? client.systemWide
                let hit = try await origin.withMessagingTimeout(Self.timeout).element(at: point, priority: .high)
                return switch hit?.process?.pid {
                case ProcessInfo.processInfo.processIdentifier: nil
                default: hit
                }
            case nil: return nil
            }
        }
    }

    func parent(for token: UUID) {
        let entry = selected.flatMap { outline[$0] }
        switch (entry, entry?.parent) {
        case _ where token != selection || busy: return
        case (_, let parent?): direct(parent)
        case (let entry?, nil) where !removed: find(host: host) { () async throws(AccessibilityError) in try await entry.item.element.parent(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func select(_ id: Row.ID?) {
        switch id {
        case let id? where outline[id] == nil: return
        default:
            followsFocus = false
            notice = nil
            choose(id)
        }
    }

    func direct(_ id: Row.ID) {
        guard outline[id] != nil else { return }
        select(id)
        directedSelection = selection
    }

    func takeDirection(_ token: UUID?) -> Row.ID? {
        guard token == selection, token == directedSelection, !Task.isCancelled else { return nil }
        directedSelection = nil
        return selected
    }

    private func choose(_ id: Row.ID?) {
        activate(id)
        guard let row, row.capture == nil, !row.withheld, !removed else { return }
        let children: Range<Int>? = switch root?.id { case row.id?: firstPage(for: row); default: nil }
        capture(row, children: children, explicit: false)
    }

    private func activate(_ id: Row.ID?, owner: WindowOwner = .unresolved) {
        (minimizedWindow, containingWindow) = (false, owner)
        (selection, selected, directedSelection, registrations, change, hovered) = (UUID(), id, nil, [:], nil, nil)
        details = ElementInspection()
        highlight.hide()
        work.take()?.task.cancel()
        expanded.formUnion(id.map { Array(outline.ancestors(of: $0)) } ?? [])
    }

    private func reset(to element: Element?, host: ProcessInstance?) {
        followsFocus = false
        notice = nil
        switch host {
        case self.host: break
        default:
            grants = grants.intersection([.accessibility])
            let identifier = applications.first { $0.process == host }?.bundleIdentifier
            permission = AccessibilityClient.permission(for: identifier.map { [$0] } ?? [])
            access = UUID()
        }
        (source, self.host, expanded, destroyed) = (UUID(), host, [], [])
        outline = Outline(element.map { [Row(.init(element: $0, relationship: nil, slot: 0))] } ?? []) { _ in [] }
        choose(root?.id)
    }

    private func find(host: ProcessInstance?, pick: ClosedRange<Date>? = nil, _ resolve: @escaping @MainActor () async throws(AccessibilityError) -> Element?) {
        followsFocus = false
        highlight.hide()
        request(pick: pick, resolve) { target in
            switch target {
            case let target?: self.reveal(target, host: host)
            case nil: self.present(.failure("No accessibility element found."))
            }
        }
    }

    private func reveal(_ target: Element, host: ProcessInstance?) {
        switch row {
        case _ where destroyed.contains(target): present(.failure("Element removed."))
        case let current? where current.element == target: direct(current.ancestor ?? current.id)
        default:
            switch outline.rows.first(where: { entry in entry.item.element == target && !entry.item.isLink }) {
            case let existing?: direct(existing.id)
            case nil:
                reset(to: target, host: host)
                directedSelection = selection
            }
        }
    }

    func cancelRequest() {
        guard let request = work.take() else { return }
        request.task.cancel()
        AccessibilityNotification.Announcement("Request canceled.").post()
        visibilityChanged()
        applyPendingFocus()
    }

    private func request<Value: Sendable>(
        pick: ClosedRange<Date>? = nil, explicit: Bool = true, _ read: @escaping @MainActor () async throws(AccessibilityError) -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) {
        work?.task.cancel()
        endHover()
        switch (explicit, notice) {
        case (false, .copied?): break
        default: notice = nil
        }
        let id = UUID()
        let task = Task {
            let outcome = await Result { () async throws(AccessibilityError) in
                try AccessibilityError.checkCancellation()
                return try await read()
            }
            guard self.work?.id == id, !Task.isCancelled else { return }
            self.work = nil
            switch outcome {
            case .success(let value): apply(value)
            case .failure(let failure) where explicit: self.present(.failure(String(describing: failure.cause)))
            case .failure(let failure): self.notice = .failure(String(describing: failure.cause))
            }
            self.visibilityChanged()
            self.applyPendingFocus()
        }
        work = (id, task, pick)
    }

    // --- [HIERARCHY]

    func toggle(_ id: Row.ID) {
        guard !busy, let entry = outline[id], entry.isBranch else { return }
        switch expanded.remove(id) {
        case .some where selected?.starts(with: id) == true && selected != id: select(id)
        case .some: return
        case nil where destroyed.contains(entry.item.element): return
        case nil where entry.item.capture?.page == nil && limitReached: present(.failure("Hierarchy full. Open a branch as the root to continue."))
        case nil where entry.item.capture?.page == nil: capture(entry.item, children: firstPage(for: entry.item))
        case nil: expanded.insert(id)
        }
    }

    func more(_ id: Row.ID, from offset: Int) {
        guard !busy, expanded.contains(id), let item = outline[id]?.item, !destroyed.contains(item.element) else { return }
        let capacity = min(HierarchyCapture.pageSize, HierarchyCapture.rowLimit - outline.rows.count)
        guard let range = item.capture?.page?.nextRange(limit: capacity), offset == range.lowerBound else { return }
        capture(item, children: range)
    }

    func reload() {
        guard canReload, let row else { return }
        capture(row, children: firstPage(for: row), reloading: true)
    }

    func openBranch(for token: UUID) {
        guard selection == token, canReload, let row else { return }
        reset(to: row.element, host: host)
        directedSelection = selection
    }

    private func firstPage(for row: Row) -> Range<Int>? {
        let page = row.capture?.page
        let capacity = HierarchyCapture.rowLimit - outline.rows.count + (page?.rows.count ?? 0)
        guard !row.isLink, capacity > 0 else { return nil }
        return 0..<min(capacity, max(HierarchyCapture.pageSize, page?.next ?? 0))
    }

    private func capture(_ row: Row, children: Range<Int>?, reloading: Bool = false, explicit: Bool = true) {
        guard let client else { return }
        let cached: HierarchyCapture? =
            switch reloading {
            case true: nil
            case false: row.capture
            }
        request(explicit: explicit) { [destroyed] () async throws(AccessibilityError) in
            try await HierarchyCapture.read(row.element, client: client, reusing: cached, children: children, excluding: destroyed, timeout: Self.timeout)
        } apply: { reading in
            self.reconcile(reading.previews, replacing: (row.id, reading.capture), reloading: reloading)
            switch explicit {
            case true: AccessibilityNotification.Announcement(self.notice?.text ?? "Hierarchy updated.").post()
            case false: break
            }
        }
    }

    private func reconcile(_ previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], replacing replacement: (id: Row.ID, capture: HierarchyCapture)? = nil, reloading: Bool = false)
    {
        let next = outline.updating(previews, replacing: replacement)
        let retained = selected.flatMap { id in next[id]?.id ?? outline.ancestors(of: id).first { next[$0] != nil } }
        let invalidated = row.map { previews[$0.element] != nil && next[$0.id]?.item.withheld == true } == true
        let opened = replacement.flatMap { reading in reading.capture.page.map { _ in reading.id } }
        expanded = expanded.union(opened.map { [$0] } ?? []).filter { next[$0]?.isBranch == true }
        outline = next
        guard retained != selected || reloading || invalidated else { return }
        activate(retained)
        switch row?.preview {
        case .failure(let error)?: notice = .failure(String(describing: error.cause))
        case .success(let snapshot)? where !snapshot.canDisclose: notice = .failure("Content is protected or protection could not be determined.")
        default: return
        }
    }

    // --- [DETAILS]

    func read(_ operation: ElementInspection.Request, for token: UUID) {
        switch (operation, row) {
        case _ where token != selection || busy: return
        case (.refresh, let row?) where row.capture == nil: reload()
        case (_, let row?) where canRead:
            followsFocus = false
            request { [details] () async throws(AccessibilityError) in
                try await details.reading(operation, from: row.element, timeout: Self.timeout)
            } apply: { details, evidence in
                switch evidence {
                case .success(let snapshot) where snapshot.canDisclose:
                    self.details = details
                    AccessibilityNotification.Announcement("Element detail updated.").post()
                default:
                    self.reconcile([row.element: evidence])
                    AccessibilityNotification.Announcement(self.notice?.text ?? "Content withheld.").post()
                }
            }
        default: return
        }
    }

    func reveal(_ element: Element, for token: UUID) {
        guard token == selection, canRead, !busy else { return }
        reveal(element, host: host)
    }

    // --- [EXPORT]

    func copy(_ kind: HierarchyCapture.Export, for token: UUID) {
        guard selection == token, !busy, allowed, canRead || kind == .metadata, let graph = sample else { return }
        let revision = NSPasteboard.general.changeCount
        request { [destroyed] () async throws(AccessibilityError) in
            try await graph.export(kind, excluding: destroyed, timeout: Self.timeout)
        } apply: { withheld, payload, summary in
            switch withheld.isEmpty {
            case false where self.outline.rows.contains(where: { withheld[$0.item.element] != nil }): self.reconcile(withheld)
            default: break
            }
            switch payload {
            case _ where self.selection != token:
                AccessibilityNotification.Announcement(self.notice?.text ?? "Content withheld.").post()
            case .failure(let error)?: self.present(.failure(String(describing: error.cause)))
            case nil: self.present(.failure(summary))
            case .success? where NSPasteboard.general.changeCount != revision: self.present(.failure("The clipboard changed during export. Copy again to replace it."))
            case .success(let text)?:
                let pasteboard = NSPasteboard.general
                pasteboard.prepareForNewContents(with: .currentHostOnly)
                switch pasteboard.setString(text, forType: .string) {
                case true: self.present(.copied(summary))
                case false: self.present(.failure("Could not write to the clipboard."))
                }
            }
        }
    }

    // --- [OBSERVATION]

    func followFocus(_ token: UUID?) async {
        guard let id = token, id == tracking, allowed, !Task.isCancelled, let process = host, let client else { return }
        do throws(AccessibilityError) {
            let application = try client.application(process).withMessagingTimeout(Self.observationTimeout)
            func locate() async throws(AccessibilityError) {
                let focused = await Result { () async throws(AccessibilityError) in try await application.focusedUIElement(priority: .high, timeout: Self.observationTimeout) }
                try AccessibilityError.checkCancellation()
                switch focused {
                case _ where id != tracking: throw .cancelled
                case .success(let target) where target == row?.element && !removed: (pendingFocus, focusIssue) = (nil, nil)
                case .success(let target):
                    (pendingFocus, focusIssue) = (target, nil)
                    applyPendingFocus()
                case .failure(let failure) where failure.isAbsent: (pendingFocus, focusIssue) = (nil, "Waiting for a focused element")
                case .failure(let failure): (pendingFocus, focusIssue) = (nil, "Unable to read focus · \(failure.cause)")
                }
            }
            try await application.withNotifications([.focusedUIElementChanged], bufferingPolicy: .bufferingNewest(1)) { updates async throws(AccessibilityError) in
                switch updates.registrations[.focusedUIElementChanged] ?? .failure {
                case let status where status.isRegistrationAccepted:
                    try await locate()
                    try await updates.forEach { _ async throws(AccessibilityError) in try await locate() }
                case let status: throw .init(status, process: process.pid)
                }
            }
        } catch where !Task.isCancelled && id == tracking {
            followsFocus = false
            notice = .failure("Focus tracking unavailable · \(error.cause)")
        } catch { return }
    }

    private func applyPendingFocus() {
        guard followsFocus, !busy, let target = pendingFocus.take() else { return }
        switch outline.rows.first(where: { !$0.item.isLink && $0.item.element == target }) {
        case _ where destroyed.contains(target): focusIssue = "Waiting for a live focused element"
        case let entry?: choose(entry.id)
        case nil where !limitReached || outline.children(of: nil).count > 1:
            outline = outline.updating([:], focus: target)
            expanded = expanded.filter { outline[$0] != nil }
            choose(outline.children(of: nil).last)
        case nil: focusIssue = "Hierarchy full. Use Pick Focus to open the focused element."
        }
    }

    func followExit(_ target: ExitTarget) async {
        let exited = await withTaskGroup(of: ProcessInstance?.self) { group in
            target.processes.forEach { process in
                group.addTask {
                    do {
                        _ = try await process.waitForExit()
                        return process
                    } catch { return nil }
                }
            }
            defer { group.cancelAll() }
            var exits = group.compactMap { $0 }.makeAsyncIterator()
            return await exits.next(isolation: #isolation)
        }
        guard let exited, !Task.isCancelled, source == target.source, exitTarget.processes.contains(exited) else { return }
        reset(to: nil, host: nil)
        notice = .failure("The inspected process exited.")
    }

    func followSelection(_ token: UUID) async {
        guard token == selection, let row, !row.withheld, !removed, !Task.isCancelled else { return }
        let selected = row.element
        let owner = await WindowOwner.read(for: selected, timeout: Self.observationTimeout)
        guard token == selection, !removed, !Task.isCancelled else { return }
        containingWindow = owner
        visibilityChanged()
        let window = owner.element
        let subjects = Set([selected, window].compactMap(\.self))
        await withTaskGroup(of: Void.self) { group in
            subjects.forEach { subject in group.addTask { await self.observe(subject, selected: selected, window: subject == window, token: token) } }
        }
    }

    private func observe(_ subject: Element, selected: Element, window: Bool, token: UUID) async {
        let geometry: [NSAccessibility.Notification] =
            switch window {
            case true: [.windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized]
            case false: [.moved, .resized]
            }
        let names = geometry + [.uiElementDestroyed] + [NSAccessibility.Notification.titleChanged, .valueChanged].filter { _ in subject == selected }
        do throws(AccessibilityError) {
            try requireSelection(token)
            try await subject.withMessagingTimeout(Self.observationTimeout).withNotifications(names) { updates async throws(AccessibilityError) in
                try requireSelection(token)
                let refused = updates.registrations.filter { !$0.value.isRegistrationAccepted }.map { name, code in "\(name.rawValue) · \(AccessibilityStatus(code).name)" }.sorted()
                registrations[subject] =
                    switch (subject == selected, refused) {
                    case (true, []): "Watching for changes"
                    case (false, []): nil
                    default: "Unavailable notifications · " + refused.joined(separator: ", ")
                    }
                switch window {
                case true:
                    let minimized = try? await subject.minimized(timeout: Self.observationTimeout)
                    try requireSelection(token)
                    minimizedWindow = minimized == true
                    visibilityChanged()
                case false: break
                }
                guard refused.count < updates.registrations.count else { return }
                let changes = updates.filter { (try? $0.element) == $0.target }.coalesced(by: \.name, limit: 0)
                try await changes.forEach { event async throws(AccessibilityError) in
                    try requireSelection(token)
                    switch event.name {
                    case .uiElementDestroyed:
                        destroyed.insert(event.target)
                        activate(row?.id, owner: containingWindow)
                        applyPendingFocus()
                        throw .cancelled
                    case .windowMiniaturized:
                        minimizedWindow = true
                        displayChanged()
                    case .windowDeminiaturized:
                        minimizedWindow = false
                        visibilityChanged()
                    default:
                        change = event.name
                        visibilityChanged()
                    }
                }
            }
        } catch where token == selection && !removed && !Task.isCancelled && error.cause != .cancelled {
            let label = switch window { case true: "window"; case false: "element" }
            registrations[subject] = "Unable to observe \(label) · \(error.cause)"
        } catch { return }
    }

    private func requireSelection(_ token: UUID) throws(AccessibilityError) {
        guard token == selection, !removed else { throw .cancelled }
        try AccessibilityError.checkCancellation()
    }

    // --- [HIGHLIGHT]

    private var highlighted: Row? {
        switch hovered.flatMap({ outline[$0]?.item }) {
        case let preview? where preview.snapshot?.canDisclose == true && !destroyed.contains(preview.element): preview
        case _ where canRead && !minimizedWindow: row
        default: nil
        }
    }

    func hover(_ id: Row.ID, inside: Bool) {
        switch (inside, hovered) {
        case (false, id?): endHover()
        case (true, _) where highlights && !followsFocus && !busy && selected != id && hovered != id && outline[id]?.item.snapshot?.canDisclose == true:
            hovered = id
            displayChanged()
        default: return
        }
    }

    func endHover() {
        guard hovered.take() != nil else { return }
        displayChanged()
    }

    func displayChanged() {
        highlight.hide()
        visibilityChanged()
    }

    func applicationVisibilityChanged(_ notification: Notification) {
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        switch application?.processIdentifier {
        case let pid? where pid == host?.pid || pid == highlighted?.element.process?.pid || pid == containingWindow.element?.process?.pid: displayChanged()
        default: return
        }
    }

    private func visibilityChanged() {
        switch highlighted {
        case .some where highlights && allowed && pickInterval == nil: highlight.refresh()
        default: highlight.hide()
        }
    }

    func updateHighlight(_ token: UUID?) async {
        guard let id = token, id == highlight.id, let item = highlighted else { return }
        defer { highlight.finish(id) }
        let owner: WindowOwner? =
            switch hovered {
            case item.id?: nil
            default: containingWindow
            }
        let evidence = await highlight.draw(id, for: item.element, owner: owner, host: host, applications: applications, timeout: Self.observationTimeout)
        switch evidence {
        case _ where id != highlight.id || Task.isCancelled: return
        case let snapshot? where !snapshot.canDisclose:
            highlight.hide()
            reconcile([snapshot.id: .success(snapshot)])
            endHover()
        case .some where item.id == hovered:
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard id == highlight.id else { return }
            endHover()
        case nil where item.id == hovered: endHover()
        default: break
        }
    }

    // --- [WINDOW]

    func run() async {
        await AccessibilityClient.withClient { client in
            guard self.client == nil, !Task.isCancelled else { return }
            self.client = client
            access = UUID()
            await followApplications(ownedBy: client)
            guard self.client === client else { return }
            close()
        }
    }

    func close() {
        client.take()?.close()
        applicationChanges.take()?.finish()
        grants = []
        notice = nil
        reset(to: nil, host: nil)
    }
}
