internal import Errors
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import Foundation
internal import Processes
internal import Synchronization
internal import WindowServer
internal import Files

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [LIFECYCLE]

    func start(windows notices: AsyncStream<Result<SessionRegistry.Notice, DomainError<AutomationReason>>>, ending: @escaping @Sendable () async -> Void) {
        let process: pid_t = instance.process.pid
        let own: pid_t = getpid()
        observer = Result { () throws(DomainError<AutomationReason>) -> AXObserverSession in
            try DomainError<AutomationReason>.mapping(
                AXObserverSession(pid: process) { [weak self] element, name, fields in
                    guard let self else { return }
                    let processed: Bool = processedSessionNotifications.values.contains(name)
                    if processed, let report = Processed(name, fields: fields, from: own) {
                        processing.yield(report)
                    }
                    guard !processed else { return }
                    let named: [AXUIElement] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements]
                        .flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
                    let announcement: String? = name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil
                    let priority: InstanceEvent.Change.Priority? = (fields[.priority] as? Int).flatMap(AXPriority.init(rawValue:)).flatMap(InstanceEvent.Change.Priority.init)
                    let cleared: Set<NSAccessibility.Notification> = menuVisibilityNotifications.contains(name) ? menuVisibilityNotifications : []
                    pendingNotifications.withLock { pending in
                        for changed in named.isEmpty ? [element] : named {
                            pending[changed, default: []].subtract(cleared)
                            pending[changed, default: []].insert(name)
                        }
                    }
                    announced.withLock { held in held += announcement.map { text in [(text, priority)] } ?? [] }
                    notificationStreams.withLock { streams in streams?[name] }?.yield(())
                    updates.continuation.yield()
                }
            )
        }
        let spoken: String? = applicationElement.rawAttribute(.preferredLanguage).value as? String
        if let spoken, !spoken.isEmpty {
            language = Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken))
        }
        let workspace = NSWorkspace.shared
        let workspaceCenter = workspace.notificationCenter
        let onWorkspaceChange: @MainActor (NSRunningApplication) -> Void = { [updates] application in
            if application.processIdentifier == process { updates.continuation.yield() }
        }
        observations = [
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidHideApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidUnhideApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidLaunchApplicationMessage.self) { message in onWorkspaceChange(message.application) },
        ]
        register()
        refresh()
        updates.continuation.yield()
        living = Task {
            await withDiscardingTaskGroup { group in
                group.addTask {
                    for await _ in self.updates.stream { _ = await self.update() }
                }
                group.addTask {
                    for await delivered in notices { await self.note(delivered) }
                }
                group.addTask {
                    for await _ in self.windowUpdates.stream { await self.refresh() }
                }
                defer { group.cancelAll() }
                for await updatedState in instance.lifetime(clock: SuspendingClock()) {
                    group.cancelAll()
                    publish(updatedState)
                }
            }
            await withTaskCancellationShield {
                await self.close()
                await ending()
            }
        }
    }

    func finish() async {
        guard let living else { return }
        living.cancel()
        await living.value
    }

    private func close() async {
        closed = true
        arrangement = ArrangementState()
        for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        if !instance.process.hasExited { relinquish() }
        observer = nil
        for token in exchange(&observations, with: []) { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        updates.continuation.finish()
        windowUpdates.continuation.finish()
        do {
            if instance.process.hasExited { _ = try handleStore.tableFile.url.ifPresent { () throws in try FileManager.default.removeItem(at: handleStore.tableFile.url) } }
        } catch {
            send(.failure(DomainError<AutomationReason>(subject: handleStore.tableFile.url.path(percentEncoded: false), cause: error)))
        }
        subscribers.finish()
        let waiting = notificationStreams.withLock { held in held.take() }
        waiting?.values.forEach { channel in channel.finish() }
        processing.finish()
        let sample = exchange(&sampling, with: nil)?.task
        sample?.cancel()
        await sample?.value
    }

    // --- [MODE]

    package func setActive() {
        mode = .active
        register()
        updates.continuation.yield()
    }

    package func setPassive() {
        mode = .passive
        relinquish()
        register()
    }

    func register() {
        guard case .success(let observer) = observer else { return }
        if mode == .active, supported == nil {
            let read = applicationElement.attributes(Array(processedSessionNotifications.keys))
            supported = read.answer == .success ? Set(processedSessionNotifications.filter { attribute, _ in read.values[attribute]?.bool == true }.values) : nil
        }
        let spanning: Bool = processingCount.withLock { count in count > 0 }
        let unwanted: Set<NSAccessibility.Notification> = Set(processedSessionNotifications.values).subtracting(supported ?? []).union(spanning ? [] : [.mainThreadIdle])
        let wanted: Set<NSAccessibility.Notification> = mode == .active ? Set(sessionNotifications).subtracting(unwanted) : passiveSessionNotifications
        let added: [(notification: NSAccessibility.Notification, answer: AXError)] =
            sessionNotifications
            .filter { notification in wanted.contains(notification) && !answered.contains(notification) }
            .map { notification in (notification, observer.addNotification(notification, for: applicationElement)) }
        let staleNotifications = answered.subtracting(wanted)
        let removed: [(notification: NSAccessibility.Notification, answer: AXError)] =
            staleNotifications
            .filter { notification in steps.running == 0 || notification == .mainThreadIdle }
            .map { notification in (notification, observer.removeNotification(notification, for: applicationElement)) }
        answered.formUnion(added.compactMap { entry in entry.answer == .cannotComplete ? nil : entry.notification })
        answered.subtract(removed.compactMap { entry in entry.answer == .cannotComplete ? nil : entry.notification })
        for (notification, answer) in added + removed
        where ![AXError.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered].contains(answer) {
            send(.failure(DomainError<AutomationReason>(answer, subject: "\(notification.rawValue) of \(instance.displayName)", process: instance.process.pid)))
        }
    }

    func relinquish() {
        if case .manual = assistance {
            switch manuallyAccessible(false) {
                case let failure?: send(.failure(failure))
                case nil: assistance = .undecided
            }
        }
    }

    func manuallyAccessible(_ enabled: Bool) -> DomainError<AutomationReason>? {
        let answer = applicationElement.writeAttribute(.manualAccessibility, value: enabled as CFBoolean)
        if answer == .success || answer == .attributeUnsupported || answer == .notImplemented { return nil }
        return DomainError<AutomationReason>(answer, subject: "AXManualAccessibility of \(instance.displayName)", process: instance.process.pid)
    }

    // --- [WINDOW_NOTICES]

    private func note(_ notice: Result<SessionRegistry.Notice, DomainError<AutomationReason>>) {
        guard !closed else { return }
        switch notice {
            case .failure(let failure):
                send(.failure(failure))
            case .success(let received):
                switch received.notification {
                    case .appUnresponsive, .appResponsive:
                        _ = update()
                    case .created, .destroyed, .shown, .hidden:
                        if received.notification == .destroyed, let number = received.window { forgetArrangement(of: number) }
                        reconciliation.windowsChanged = true
                        windowUpdates.continuation.yield()
                        updates.continuation.yield()
                    default:
                        reconciliation.reordered = reconciliation.reordered || received.notification == .reordered
                        windowUpdates.continuation.yield()
                }
        }
    }
}
