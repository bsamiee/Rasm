internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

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

    static func decoded(_ notification: WindowServerNotification, _ payload: RawSpan) -> Self? {
        func window(_ change: Change) -> Self? { payload.loadUnaligned(fromByteOffset: 0, as: CGWindowID.self).map { .window($0, change) } }
        func member(_ change: (SpaceRecord.ID) -> Change) -> Self? {
            payload.loadUnaligned(fromByteOffset: MemoryLayout<UInt64>.size, as: CGWindowID.self).flatMap { window in
                payload.loadUnaligned(fromByteOffset: 0, as: UInt64.self).map { .window(window, change(.init(rawValue: $0))) }
            }
        }
        func process(_ event: (pid_t) -> Self) -> Self? { payload.loadUnaligned(fromByteOffset: 12, as: pid_t.self).map(event) }
        return switch notification {
        case .windowDestroyed: window(.destroyed)
        case .windowMoved: window(.moved)
        case .windowResized: window(.resized)
        case .windowReordered: window(.reordered)
        case .windowCreated: window(.created)
        case .windowShown: window(.shown)
        case .windowHidden: window(.hidden)
        case .windowTitleChanged: window(.titleChanged)
        case .windowAddedToSpace: member(Change.addedToSpace)
        case .windowRemovedFromSpace: member(Change.removedFromSpace)
        case .missionControlStateChanged: nil
        case .activeSpaceChanged: .activeSpaceChanged
        case .frontmostApplicationChanged: process(Self.frontmostApplicationChanged(pid:))
        case .applicationUnresponsive, .applicationResponsive: process { pid in .application(pid, isResponsive: notification == .applicationResponsive) }
        case .secureInputEnabled, .secureInputDisabled: .secureInputChanged(enabled: notification == .secureInputEnabled)
        }
    }
}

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

extension WindowServerNotification {
    private static let handlers = CallbackRegistry<(missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)>()

    private static let notify: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = { raw, data, length, context, _ in
        let handler = unsafe handlers[context]
        let kind = handler == nil ? nil : WindowServerNotification(rawValue: raw)
        let event = kind.flatMap { kind in unsafe WindowServerEvent.decoded(kind, UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : max(0, length)).bytes) }
        switch (kind, event) {
        case (.missionControlStateChanged?, _): handler?.missionControl()
        case (_, let event?): handler?.event(event)
        case (_, nil): return
        }
    }

    static func subscribe(
        _ kinds: Set<Self>, on connection: Int32, missionControl: @escaping @Sendable () -> Void, event: @escaping @Sendable (WindowServerEvent) -> Void
    ) throws(WindowServerError) -> @Sendable () -> WindowServerError? {
        let register = try unsafe WindowServerError.require(SLSRegisterConnectionNotifyProc, or: .absent)
        let remove = try unsafe WindowServerError.require(SLSRemoveConnectionNotifyProc, or: .absent)
        let registration = handlers.register((missionControl, event))
        return try install(
            kinds, register: { kind in unsafe register(connection, notify, kind.rawValue, registration.context) },
            remove: { kind in unsafe remove(connection, notify, kind.rawValue, registration.context) }, cancel: { registration.cancel() })
    }

    static func install(
        _ kinds: Set<Self>, register: @escaping (Self) -> CGError, remove: @escaping @Sendable (Self) -> CGError, cancel: @escaping @Sendable () -> Void
    ) throws(WindowServerError) -> @Sendable () -> WindowServerError? {
        let ordered = kinds.sorted { lhs, rhs in lhs.rawValue < rhs.rawValue }
        let refusal = ordered.enumerated().lazy.map { index, kind in (index: index, status: register(kind)) }.first { $0.status != .success }
        let stop: @Sendable () -> WindowServerError? = { [installed = ordered.prefix(refusal?.index ?? ordered.count)] in
            cancel()
            return WindowServerError(
                installed.map { kind in
                    let status = remove(kind)
                    return status == .success ? nil : WindowServerError(status)
                })
        }
        try refusal.map { WindowServerError($0.status).adding([stop()]) }?.raise()
        return stop
    }
}
