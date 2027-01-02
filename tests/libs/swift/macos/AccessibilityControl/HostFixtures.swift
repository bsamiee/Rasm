internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Processes
internal import Synchronization
internal import System

@testable internal import AccessibilityControl

// --- [FIXTURES] ------------------------------------------------------------------------

final class RecordedObserver: NativeObserver {
    enum Call: Equatable {
        case attach
        case add(NSAccessibility.Notification)
        case remove(NSAccessibility.Notification)
        case detach
    }

    private let answer: @Sendable (NSAccessibility.Notification, RecordedObserver) -> AXError
    private let removal: @Sendable (NSAccessibility.Notification) -> AXError
    private let record = Mutex<(calls: [Call], registrations: [(context: UInt, element: AXUIElement)])>(([], []))
    let detached = Deferred<Void, Never>()
    let notices = AsyncStream<NSAccessibility.Notification>.makeStream()

    func receive(_ event: ElementNotification<AXElementHandle>) { notices.continuation.yield(event.name) }

    init(
        answering answer: @escaping @Sendable (NSAccessibility.Notification, RecordedObserver) -> AXError = { _, _ in .success },
        removing removal: @escaping @Sendable (NSAccessibility.Notification) -> AXError = { _ in .success }
    ) { (self.removal, self.answer) = (removal, answer) }

    var calls: [Call] { record.withLock(\.calls) }

    var pool: SharedObserver.Pool {
        SharedObserver.Pool { [self] _, _ in
            record.withLock { $0.calls.append(.attach) }
            return self
        }
    }

    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError {
        let notification = NSAccessibility.Notification(rawValue: name as String)
        record.withLock { held in
            held.calls.append(.add(notification))
            held.registrations.append((UInt(bitPattern: context), element))
        }
        return answer(notification, self)
    }

    func remove(_ name: CFString, on _: AXUIElement) -> AXError {
        let notification = NSAccessibility.Notification(rawValue: name as String)
        record.withLock { $0.calls.append(.remove(notification)) }
        return removal(notification)
    }

    func detach() {
        record.withLock { $0.calls.append(.detach) }
        detached.resolve()
    }

    func delivery(_ name: NSAccessibility.Notification, through registration: Int) -> () -> Void {
        let (context, element) = record.withLock { $0.registrations[registration] }
        let callback = unsafe SharedObserver.callbacks[UnsafeRawPointer(bitPattern: context)]
        return { callback?(element, name.rawValue as CFString, [:] as CFDictionary) }
    }

    func deliver(_ name: NSAccessibility.Notification, through registration: Int) { delivery(name, through: registration)() }
}

extension HostCalls {
    static func synthetic(
        _ living: ProcessInstance..., exit: Deferred<Void, Errno> = .init(), observer: RecordedObserver = .init(),
        attributes: @escaping @Sendable (AXUIElement, [NSAccessibility.Attribute]) -> [AnyObject]? = { _, _ in nil }
    ) -> Self {
        let pid = living.first?.pid
        return Self(
            localPID: -1,
            instance: { pid throws(Errno) in
                switch living.first(where: { $0.pid == pid }) {
                case let process?: process
                case nil: throw .noSuchProcess
                }
            }, presence: { process in living.contains(process) && !exit.isResolved ? .running : .absent }, exit: { _ async throws(Errno) in try await (exit.outcome() ?? .failure(.canceled)).get() },
            processes: { _ in (pid, pid) }, setTimeout: { _, _ in .success },
            copyAttributes: { element, names, _, output in
                let requested = (names as? [String] ?? []).map(NSAccessibility.Attribute.init(rawValue:))
                output = attributes(element, requested).map { $0 as CFArray }
                return output == nil ? .noValue : .success
            }, observers: observer.pool)
    }
}
