internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import MacOSSPI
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
        func member(_ change: (SpaceRecord.ID) -> Change) -> Self? {
            payload.loadUnaligned(fromByteOffset: membershipNotificationWindowOffset, as: CGWindowID.self).flatMap { window in
                payload.loadUnaligned(fromByteOffset: membershipNotificationSpaceOffset, as: UInt64.self).map { .window(window, change(.init(rawValue: $0))) }
            }
        }
        func process(_ event: (pid_t) -> Self) -> Self? { payload.loadUnaligned(fromByteOffset: processNotificationPIDOffset, as: pid_t.self).map(event) }
        return switch notification {
        case .windowAddedToSpace: member(Change.addedToSpace)
        case .windowRemovedFromSpace: member(Change.removedFromSpace)
        case .missionControlStateChanged: nil
        case .activeSpaceChanged: .activeSpaceChanged
        case .frontmostApplicationChanged: process(Self.frontmostApplicationChanged(pid:))
        case .applicationUnresponsive, .applicationResponsive: process { pid in .application(pid, isResponsive: notification == .applicationResponsive) }
        case .secureInputEnabled, .secureInputDisabled: .secureInputChanged(enabled: notification == .secureInputEnabled)
        default:
            WindowServerNotification.changes[notification].flatMap { change in
                payload.loadUnaligned(fromByteOffset: windowNotificationWindowOffset, as: CGWindowID.self).map { window in .window(window, change) }
            }
        }
    }
}

extension WindowServerNotification: @retroactive CaseIterable {
    fileprivate static let changes: [Self: WindowServerEvent.Change] = [
        .windowDestroyed: .destroyed, .windowMoved: .moved, .windowResized: .resized, .windowReordered: .reordered, .windowCreated: .created, .windowShown: .shown, .windowHidden: .hidden,
        .windowTitleChanged: .titleChanged
    ]

    public static let windows: Set<Self> = Set(changes.keys).union([.windowAddedToSpace, .windowRemovedFromSpace])

    public static let allCases: [Self] =
        windows + [.applicationUnresponsive, .applicationResponsive, .secureInputEnabled, .secureInputDisabled, .missionControlStateChanged, .activeSpaceChanged, .frontmostApplicationChanged]

    private static let handlers = CallbackRegistry<@Sendable (Self, WindowServerEvent?) -> Void>()

    private static let notify: sls_connection_notify_proc = { kind, data, length, context, _ in
        _ = unsafe handlers.withHandler(for: context) { handler in
            handler(kind, unsafe WindowServerEvent.decoded(kind, UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : max(0, length)).bytes))
        }
    }

    static func subscribe(_ kinds: Set<Self>, on connection: Int32, deliver: @escaping @Sendable (Self, WindowServerEvent?) -> Void) throws(WindowServerError) -> @Sendable () -> WindowServerError? {
        let registration = handlers.register(deliver)
        return try install(
            kinds, register: { kind in unsafe SLSConnectionID(connection).registerNotifyProc(notify, kind, context: registration.context) },
            remove: { kind in unsafe SLSConnectionID(connection).removeNotifyProc(notify, kind, context: registration.context) }, cancel: registration.cancel)
    }

    static func install(
        _ kinds: Set<Self>, register: (Self) -> CGError, remove: @escaping @Sendable (Self) -> CGError, cancel: @escaping @Sendable () -> Void
    ) throws(WindowServerError) -> @Sendable () -> WindowServerError? {
        @Sendable func failure(_ status: CGError) -> WindowServerError? { status == .success ? nil : WindowServerError(status) }
        let ordered = kinds.sorted { lhs, rhs in lhs.rawValue < rhs.rawValue }
        let refusal = ordered.indexed().firstNonNil { index, kind in failure(register(kind)).map { (index: index, error: $0) } }
        let stop: @Sendable () -> WindowServerError? = { [installed = ordered[..<(refusal?.index ?? ordered.endIndex)]] in
            cancel()
            return WindowServerError(installed.map { failure(remove($0)) })
        }
        try refusal?.error.adding([stop()]).raise()
        return stop
    }
}
