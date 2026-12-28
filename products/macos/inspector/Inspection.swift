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
    }

    private static let timeout: Duration = .seconds(2)
    private static let observationTimeout: Duration = .milliseconds(500)

    private(set) var applications: [RunningApplication] = []
    private(set) var allowed = false
    private(set) var host: ProcessInstance?
    private(set) var source = UUID()
    private(set) var notice: Notice?
    private(set) var details = ElementInspection()
    private(set) var focusIssue: String?
    private(set) var destroyed: Set<Element> = []
    private(set) var selection = UUID()
    private(set) var selected: Row.ID?
    private(set) var outline = Outline<Row>([])
    private(set) var highlightID: UUID?
    private(set) var expanded: Set<Row.ID> = []
    var highlights = false
    var followsFocus = false

    private var work: (task: Task<Void, Never>, pick: ClosedRange<Date>?)?
    private var registrations: [ElementInspection.Scope: String] = [:]
    private var change: NSAccessibility.Notification?
    @ObservationIgnored private var client: AccessibilityClient?
    @ObservationIgnored private var applicationChanges: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var highlight = ElementHighlight()
    @ObservationIgnored private var windowUnavailable = false
    @ObservationIgnored private var requiresVisibleWindow = false

    var busy: Bool { work != nil }
    var pickInterval: ClosedRange<Date>? { work?.pick }
    var followedProcess: ProcessInstance? {
        switch host {
        case let process? where followsFocus && allowed: process
        default: nil
        }
    }
    var observation: String? {
        switch (removed, registrations.isEmpty, change) {
        case (true, _, _): "Element removed. Live reads are unavailable."
        case (false, true, nil): nil
        default: [change.map { "Latest change · " + $0.rawValue }, registrations[.element], registrations[.window]].compactMap(\.self).joined(separator: "\n")
        }
    }
    var application: RunningApplication? { applications.first { $0.process == host } }
    var root: Row? { outline.rows.first?.item }
    var row: Row? { selected.flatMap { outline[$0]?.item } }
    var sample: Hierarchy<Element>? { row?.capture?.graph }
    var exitTarget: ExitTarget { ExitTarget(processes: Set([host, root?.element.process, row?.element.process].compactMap(\.self)), source: source) }
    var limitReached: Bool { outline.rows.count >= HierarchyCapture.rowLimit }
    var removed: Bool { row.map { destroyed.contains($0.element) } == true }
    var canRead: Bool { !removed && sample != nil }

    // --- [APPLICATIONS]

    func reloadApplications() { applicationChanges?.yield() }

    private func followApplications() async {
        let (changes, update) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        applicationChanges = update
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { _, _ in update.yield() }
        defer { observation.invalidate() }
        await changes.forEach { _ in
            do {
                let running = try await RunningApplication.all { candidate in
                    candidate.processIdentifier != ProcessInfo.processInfo.processIdentifier && (candidate.activationPolicy == .regular || candidate.activationPolicy == .accessory)
                }
                try Task.checkCancellation()
                applications = running.sorted { left, right in left.displayName.localizedStandardCompare(right.displayName) == .orderedAscending }
            } catch where !Task.isCancelled { notice = .failure(String(describing: error)) } catch { return }
        }
    }

    func accessChanged() { applyAccess(AccessibilityClient.permission().status() == .granted) }

    private func followAccess() async {
        let permission = AccessibilityClient.permission()
        do {
            try await Permission.changes(of: [permission]).compactMap { changes in changes[permission] }.forEach { status in
                try Task.checkCancellation()
                self.applyAccess(status == .granted)
            }
        } catch where !Task.isCancelled { accessChanged() } catch {}
    }

    private func applyAccess(_ granted: Bool) {
        let lost = allowed && !granted
        allowed = granted
        switch (lost, granted, host, root) {
        case (true, _, _, _): reset(to: nil, host: host)
        case (_, true, let process?, nil) where !busy: open(process)
        default: break
        }
    }

    func open(_ process: ProcessInstance?) {
        followsFocus = false
        switch (process, client) {
        case (let process?, let client?) where allowed:
            do throws(AccessibilityError) { reset(to: try client.application(process), host: process) } catch {
                reset(to: nil, host: process)
                notice = .failure(String(describing: error.cause))
            }
        default: reset(to: nil, host: process)
        }
    }

    // --- [SELECTION]

    func focus() {
        switch (host, client) {
        case (let host?, let client?): find(host: host) { () async throws(AccessibilityError) in try await client.application(host).focusedUIElement(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func pick() {
        switch client {
        case let client?:
            followsFocus = false
            hideHighlight()
            let delay: Duration = .seconds(3)
            let start = Date.now
            find(host: nil, pick: start...start.addingTimeInterval(delay / .seconds(1))) { () async throws(AccessibilityError) -> Element? in
                do { try await Task.sleep(for: delay) } catch { throw .cancelled }
                switch CGEvent(source: nil)?.location {
                case let point?:
                    let hit = try await client.systemWide.withMessagingTimeout(Self.timeout).element(at: point, priority: .high)
                    return switch hit?.process?.pid {
                    case ProcessInfo.processInfo.processIdentifier: nil
                    default: hit
                    }
                case nil: return nil
                }
            }
        case nil: return
        }
    }

    func parent() {
        let entry = selected.flatMap { outline[$0] }
        switch (entry, entry?.parent) {
        case (_, let parent?): select(parent)
        case (let entry?, nil) where !removed: find(host: host) { () async throws(AccessibilityError) in try await entry.item.element.parent(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func select(_ id: Row.ID?) {
        switch id {
        case let id? where outline[id] == nil: return
        default: activate(id)
        }
        switch row {
        case let row? where row.capture == nil && !row.withheld && !removed:
            let children: Range<Int>? =
                switch row.id == root?.id {
                case true: firstPage(for: row)
                case false: nil
                }
            capture(row, children: children)
        default: return
        }
    }

    private func activate(_ id: Row.ID?) {
        (windowUnavailable, requiresVisibleWindow) = (false, false)
        notice = nil
        (selection, selected, registrations, change) = (UUID(), id, [:], nil)
        details = ElementInspection()
        hideHighlight()
        cancelRequest()
        expanded.formUnion(id.map { Array(outline.ancestors(of: $0)) } ?? [])
    }

    private func reset(to element: Element?, host: ProcessInstance?) {
        followsFocus = followsFocus && element != nil && host == self.host
        (source, self.host, expanded, destroyed) = (UUID(), host, [], [])
        outline = Outline(element.map { [Row(.init(element: $0, relationship: nil, slot: 0))] } ?? []) { _ in [] }
        select(root?.id)
    }

    private func find(host: ProcessInstance?, pick: ClosedRange<Date>? = nil, _ resolve: @escaping @MainActor () async throws(AccessibilityError) -> Element?) {
        request(pick: pick, resolve) { target in
            switch target {
            case let target?: self.reveal(target, host: host)
            case nil: self.notice = .failure("No accessibility element found.")
            }
        }
    }

    private func reveal(_ target: Element, host: ProcessInstance?) {
        switch row {
        case let current? where current.element == target: select(current.ancestor ?? current.id)
        default:
            switch outline.rows.first(where: { entry in entry.item.element == target && !entry.item.isLink }) {
            case let existing?: select(existing.id)
            case nil where destroyed.contains(target): notice = .failure("Element removed.")
            case nil: reset(to: target, host: host)
            }
        }
    }

    func cancelRequest() {
        work?.task.cancel()
        work = nil
        visibilityChanged()
    }

    private func request<Value: Sendable>(pick: ClosedRange<Date>? = nil, _ read: @escaping @MainActor () async throws(AccessibilityError) -> Value, apply: @escaping @MainActor (Value) -> Void) {
        work?.task.cancel()
        notice = nil
        let task = Task {
            do {
                try Task.checkCancellation()
                let outcome = await Result { () async throws(AccessibilityError) in try await read() }
                try Task.checkCancellation()
                self.work = nil
                switch outcome {
                case .success(let value): apply(value)
                case .failure(let failure): self.notice = .failure(String(describing: failure.cause))
                }
                self.visibilityChanged()
            } catch { return }
        }
        work = (task, pick)
    }

    // --- [HIERARCHY]

    func toggle(_ id: Row.ID) {
        switch outline[id] {
        case let entry? where entry.isBranch && !busy:
            switch expanded.remove(id) {
            case .some where selected?.starts(with: id) == true && selected != id: select(id)
            case .some: return
            case nil where destroyed.contains(entry.item.element): return
            case nil where entry.item.capture?.page == nil: capture(entry.item, children: firstPage(for: entry.item))
            case nil: expanded.insert(id)
            }
        default: return
        }
    }

    func more(_ id: Row.ID) {
        let item = outline[id]?.item
        let range = item?.capture?.page?.nextRange(limit: min(HierarchyCapture.pageSize, HierarchyCapture.rowLimit - outline.rows.count))
        switch (item, range) {
        case (let row?, let range?) where !busy && expanded.contains(id) && !destroyed.contains(row.element): capture(row, children: range)
        default: return
        }
    }

    func reload() {
        switch row {
        case let row? where !busy && !removed: capture(row, children: firstPage(for: row), reloading: true)
        default: return
        }
    }

    private func firstPage(for row: Row) -> Range<Int>? {
        let page = row.capture?.page
        let capacity = HierarchyCapture.rowLimit - outline.rows.count + (page?.rows.count ?? 0)
        return switch row.isLink {
        case true: nil
        case false: 0..<min(capacity, max(HierarchyCapture.pageSize, page?.next ?? 0))
        }
    }

    private func capture(_ row: Row, children: Range<Int>?, reloading: Bool = false) {
        switch client {
        case let client?:
            let cached: HierarchyCapture? =
                switch reloading {
                case true: nil
                case false: row.capture
                }
            request { [destroyed] () async throws(AccessibilityError) in
                try await HierarchyCapture.read(row.element, client: client, reusing: cached, children: children, excluding: destroyed, timeout: Self.timeout)
            } apply: { reading in
                self.reconcile(reading.previews, replacing: (row.id, reading.capture), reloading: reloading)
            }
        case nil: return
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
        switch retained {
        case selected where !reloading && !invalidated: return
        default:
            activate(retained)
            switch row?.preview {
            case .failure(let error)?: notice = .failure(String(describing: error.cause))
            case .success(let snapshot)? where !snapshot.canDisclose: notice = .failure("Content is protected or protection could not be determined.")
            default: return
            }
        }
    }

    // --- [DETAILS]

    func read(_ operation: ElementInspection.Request) {
        switch (operation, row) {
        case (.refresh, let row?) where row.capture == nil: reload()
        case (_, let row?) where canRead:
            request { [details] () async throws(AccessibilityError) in
                try await details.reading(operation, from: row.element, timeout: Self.timeout)
            } apply: { details, evidence in
                switch evidence {
                case .success(let snapshot) where snapshot.canDisclose: self.details = details
                default: self.reconcile([row.element: evidence])
                }
            }
        default: return
        }
    }

    func reveal(_ element: Element) { reveal(element, host: host) }

    // --- [EXPORT]

    func copyXML(_ content: Hierarchy<Element>.XMLContent) -> Bool {
        switch sample {
        case let graph? where canRead || content == .metadata:
            do throws(AccessibilityError) { return try copy(graph.xml(content)) } catch {
                notice = .failure(String(describing: error.cause))
                return false
            }
        default: return false
        }
    }

    func copyBranchXML() {
        let request = Hierarchy<Element>.Request(
            attributes: [.role, .position, .size, .enabled, .focused, .selected, .expanded], maxDepth: 2, maxArrayCount: HierarchyCapture.pageSize, timeout: Self.timeout,
            excludingProtectedContent: true)
        switch row {
        case let row? where canRead:
            self.request { [destroyed] () async throws(AccessibilityError) in
                let graph = try await row.element.hierarchy(request, allowing: { !destroyed.contains($0) })
                return try await graph.branchXML()
            } apply: { withheld, xml, summary in
                switch withheld.isEmpty {
                case false where self.outline.rows.contains(where: { withheld[$0.item.element] != nil }): self.reconcile(withheld)
                default: break
                }
                switch xml {
                case _ where self.selected != row.id || !self.canRead: return
                case .success(let text) where self.copy(text): self.notice = .copied(summary)
                case .success: self.notice = .failure("Could not copy the branch to the clipboard.")
                case .failure(let failure): self.notice = .failure(String(describing: failure.cause))
                }
            }
        default: return
        }
    }

    private func copy(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    // --- [OBSERVATION]

    func followFocus(_ process: ProcessInstance?) async {
        switch (process, client) {
        case (let process?, let client?) where process == followedProcess && !Task.isCancelled:
            (notice, focusIssue) = (nil, nil)
            do throws(AccessibilityError) {
                let application = try client.application(process)
                func locate() async throws(AccessibilityError) {
                    let focused = await Result { () async throws(AccessibilityError) in try await application.focusedUIElement(priority: .high, timeout: Self.timeout) }
                    try AccessibilityError.checkCancellation()
                    switch focused {
                    case _ where process != followedProcess: throw .cancelled
                    case .success(let target):
                        focusIssue = nil
                        switch row?.element {
                        case target? where !removed: return
                        default: reveal(target, host: process)
                        }
                    case .failure(let failure) where failure.isAbsent: focusIssue = "Waiting for a focused element"
                    case .failure(let failure): focusIssue = "Unable to read focus · \(failure.cause)"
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
            } catch where !Task.isCancelled && process == followedProcess {
                followsFocus = false
                notice = .failure("Focus tracking unavailable · \(error.cause)")
            } catch { return }
        default: return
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
        switch exited {
        case let process? where !Task.isCancelled && source == target.source && exitTarget.processes.contains(process):
            reset(to: nil, host: nil)
            notice = .failure("The inspected process exited.")
        default: return
        }
    }

    func followSelection(_ token: UUID, scope: ElementInspection.Scope = .element) async {
        switch row {
        case let row? where token == selection && !removed && !Task.isCancelled:
            do throws(AccessibilityError) {
                let (subject, names) = try await scope.subscription(for: row.element, timeout: Self.observationTimeout)
                try requireSelection(token)
                switch subject {
                case let target? where destroyed.contains(target):
                    windowUnavailable = true
                    hideHighlight()
                    return
                default: break
                }
                try await subject?.withNotifications(names) { updates async throws(AccessibilityError) in
                    try self.requireSelection(token)
                    let status = scope.status(of: updates)
                    self.registrations[scope] = status.message
                    switch scope {
                    case .window:
                        let minimized = try? await subject?.minimized(timeout: Self.observationTimeout)
                        try self.requireSelection(token)
                        self.windowUnavailable = minimized == true
                        self.visibilityChanged()
                    case .element: break
                    }
                    switch status.active {
                    case false: return
                    case true: break
                    }
                    try await updates.filter { event in event.binding == .success(event.target) }.forEach { event async throws(AccessibilityError) in
                        try self.requireSelection(token)
                        switch event.name {
                        case .uiElementDestroyed:
                            self.destroyed.insert(event.target)
                            switch event.target {
                            case row.element: self.activate(row.id)
                            default:
                                self.cancelRequest()
                                self.windowUnavailable = true
                                self.registrations[scope] = "Containing window closed."
                                self.hideHighlight()
                            }
                            throw .cancelled
                        case .windowMiniaturized:
                            self.windowUnavailable = true
                            self.hideHighlight()
                        case .windowDeminiaturized:
                            self.windowUnavailable = false
                            self.visibilityChanged()
                        default:
                            self.change = event.name
                            self.visibilityChanged()
                        }
                    }
                }
            } catch where token == selection && !removed && !Task.isCancelled && error.cause != .cancelled { registrations[scope] = "Unable to observe \(scope) · \(error.cause)" } catch { return }
        default: return
        }
    }

    private func requireSelection(_ token: UUID) throws(AccessibilityError) {
        switch token {
        case selection where !removed: try AccessibilityError.checkCancellation()
        default: throw .cancelled
        }
    }

    // --- [HIGHLIGHT]

    private func hideHighlight() {
        highlightID = nil
        highlight.hide()
    }

    func displayChanged(space: Bool = false) {
        requiresVisibleWindow = requiresVisibleWindow || space
        hideHighlight()
        visibilityChanged()
    }

    func visibilityChanged() {
        let receiver = row?.element.process.flatMap { process in try? RunningApplication(process) }
        switch row {
        case .some where highlights && pickInterval == nil && canRead && !windowUnavailable && application?.isHidden != true && receiver?.isHidden != true: highlightID = UUID()
        default: hideHighlight()
        }
    }

    func updateHighlight(_ token: UUID?) async {
        do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
        switch row {
        case let row? where token != nil && token == highlightID:
            let request = ElementSnapshotRequest(attributes: [.position, .size], details: .window, excludingProtectedContent: true)
            let snapshot = try? await row.element.snapshot(request, priority: .high, timeout: Self.observationTimeout)
            switch snapshot {
            case _ where token != highlightID || Task.isCancelled: return
            case let evidence? where !evidence.canDisclose: reconcile([evidence.id: .success(evidence)])
            default: highlight.show(snapshot?.frame, window: snapshot?.window, requiringVisibleWindow: requiresVisibleWindow)
            }
        default: return
        }
    }

    // --- [WINDOW]

    func run() async {
        await AccessibilityClient.withClient { client in
            switch self.client {
            case nil where !Task.isCancelled:
                self.client = client
                accessChanged()
                async let access: Void = followAccess()
                await followApplications()
                await access
                switch self.client {
                case let active? where active === client: close()
                default: return
                }
            default: return
            }
        }
    }

    func close() {
        client.take()?.close()
        applicationChanges.take()?.finish()
        allowed = false
        reset(to: nil, host: nil)
    }
}
