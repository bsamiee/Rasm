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
    private let record = Mutex<(calls: [Call], registrations: [(context: UInt, element: AXUIElement)])>(([], []))
    let detached = Deferred<Void, Never>()

    init(answering answer: @escaping @Sendable (NSAccessibility.Notification, RecordedObserver) -> AXError = { _, _ in .success }) { self.answer = answer }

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
        record.withLock { $0.calls.append(.remove(.init(rawValue: name as String))) }
        return .success
    }

    func detach() {
        record.withLock { $0.calls.append(.detach) }
        detached.resolve()
    }

    func deliver(_ name: NSAccessibility.Notification, through registration: Int) {
        let (context, element) = record.withLock { $0.registrations[registration] }
        unsafe SharedObserver.callbacks[UnsafeRawPointer(bitPattern: context)]?(element, name.rawValue as CFString, [:] as CFDictionary)
    }
}

extension HostCalls {
    static func synthetic(_ living: ProcessInstance..., exit: Deferred<Void, Errno> = .init()) -> Self {
        let pid = living.first?.pid
        return Self(
            localPID: -1,
            instance: { pid throws(Errno) in
                switch living.first(where: { $0.pid == pid }) {
                case let process?: process
                case nil: throw .noSuchProcess
                }
            }, presence: { process in living.contains(process) && !exit.isResolved ? .living : .gone }, exit: { _ async throws(Errno) in try await (exit.outcome() ?? .failure(.canceled)).get() },
            processes: { _ in (pid, pid) }, setTimeout: { _, _ in .success }, copyAttributes: { _, _, _ in .noValue }, observers: RecordedObserver().pool)
    }

    static func answering(_ reply: @escaping @Sendable ([NSAccessibility.Attribute]) -> [AnyObject]) -> @Sendable (AXUIElement, CFArray, inout CFArray?) -> AXError {
        { _, names, output in
            output = reply((names as? [String] ?? []).map(NSAccessibility.Attribute.init(rawValue:))) as CFArray
            return .success
        }
    }
}
