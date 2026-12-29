internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowServerNotification: UInt32, CaseIterable, Sendable {
    case applicationUnresponsive = 750
    case applicationResponsive = 751
    case secureInputEnabled = 752
    case secureInputDisabled = 753
    case windowDestroyed = 804
    case windowMoved = 806
    case windowResized = 807
    case windowReordered = 808
    case windowCreated = 811
    case windowShown = 815
    case windowHidden = 816
    case windowTitleChanged = 1322
    case windowAddedToSpace = 1325
    case windowRemovedFromSpace = 1326
    case missionControlStateChanged = 1327
    case activeSpaceChanged = 1401
    case frontmostApplicationChanged = 1508

    public static let windows: Set<Self> = [
        .windowDestroyed, .windowMoved, .windowResized, .windowReordered, .windowCreated, .windowShown, .windowHidden, .windowTitleChanged, .windowAddedToSpace, .windowRemovedFromSpace
    ]
}

public enum WindowServerEvent: Hashable, Sendable {
    public enum Change: Hashable, Sendable {
        case created
        case destroyed
        case moved
        case resized
        case reordered
        case shown
        case hidden
        case titleChanged
        case addedToSpace(SpaceRecord.ID)
        case removedFromSpace(SpaceRecord.ID)
    }

    case window(CGWindowID, Change)
    case application(pid_t, isResponsive: Bool)
    case frontmostApplicationChanged(pid: pid_t)
    case activeSpaceChanged
    case missionControlChanged(active: Bool)
    case secureInputChanged(enabled: Bool)

    fileprivate static func decoded(_ notification: WindowServerNotification, _ payload: RawSpan) -> Self? {
        let number = payload.loadUnaligned(fromByteOffset: 0, as: CGWindowID.self)
        let window = { (change: Change) -> Self? in number.map { number in .window(number, change) } }
        return switch notification {
        case .windowDestroyed: window(.destroyed)
        case .windowMoved: window(.moved)
        case .windowResized: window(.resized)
        case .windowReordered: window(.reordered)
        case .windowCreated: window(.created)
        case .windowShown: window(.shown)
        case .windowHidden: window(.hidden)
        case .windowTitleChanged: window(.titleChanged)
        case .windowAddedToSpace, .windowRemovedFromSpace:
            switch (
                payload.loadUnaligned(fromByteOffset: 0, as: UInt64.self).map(SpaceRecord.ID.init(rawValue:)), payload.loadUnaligned(fromByteOffset: MemoryLayout<UInt64>.size, as: CGWindowID.self)
            ) {
            case (let space?, let member?): .window(member, notification == .windowAddedToSpace ? .addedToSpace(space) : .removedFromSpace(space))
            default: nil
            }
        case .missionControlStateChanged: nil
        case .activeSpaceChanged: .activeSpaceChanged
        case .frontmostApplicationChanged, .applicationUnresponsive, .applicationResponsive:
            payload.loadUnaligned(fromByteOffset: 12, as: pid_t.self).map { pid in
                notification == .frontmostApplicationChanged ? .frontmostApplicationChanged(pid: pid) : .application(pid, isResponsive: notification == .applicationResponsive)
            }
        case .secureInputEnabled, .secureInputDisabled: .secureInputChanged(enabled: notification == .secureInputEnabled)
        }
    }
}

// --- [REGISTRATION]

extension WindowServerNotification {
    private static let handlers = CallbackRegistry<(missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)>()

    private static let notify: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = { raw, data, length, context, _ in
        switch (unsafe handlers[context], WindowServerNotification(rawValue: raw)) {
        case (let handler?, .missionControlStateChanged?): handler.missionControl()
        case (let handler?, let notification?):
            let count = unsafe data.map { _ in max(0, length) } ?? 0
            switch unsafe WindowServerEvent.decoded(notification, UnsafeRawBufferPointer(start: data, count: count).bytes) {
            case let event?: handler.event(event)
            case nil: ()
            }
        case (nil, _), (_, nil): ()
        }
    }

    static func subscribe(
        _ kinds: Set<Self>, on connection: Int32, missionControl: @escaping @Sendable () -> Void, event: @escaping @Sendable (WindowServerEvent) -> Void
    ) throws(WindowServerError) -> @Sendable () -> Void {
        let operations: (register: sls_connection_notify_proc_registration, remove: sls_connection_notify_proc_registration) =
            switch unsafe (SLSRegisterConnectionNotifyProc, SLSRemoveConnectionNotifyProc) {
            case (let register?, let remove?): unsafe (register, remove)
            case (nil, _), (_, nil): throw .absent
            }
        let registration = handlers.register((missionControl, event))
        let ordered = kinds.sorted { lhs, rhs in lhs.rawValue < rhs.rawValue }
        let refusal = ordered.enumerated().lazy.map { index, kind in (index: index, status: unsafe operations.register(connection, notify, kind.rawValue, registration.context)) }.first { entry in
            entry.status != .success
        }
        let installed = ordered.prefix(refusal?.index ?? ordered.count)
        let stop: @Sendable () -> Void = {
            registration.cancel()
            installed.forEach { kind in _ = unsafe operations.remove(connection, notify, kind.rawValue, registration.context) }
        }
        switch refusal {
        case let failed?:
            stop()
            throw .init(failed.status)
        case nil: return stop
        }
    }
}
