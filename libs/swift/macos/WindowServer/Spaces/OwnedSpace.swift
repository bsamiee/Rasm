internal import Algorithms
public import AppKit
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
internal import MacOSSPI
internal import Processes
internal import Synchronization
internal import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct OwnedSpace: ~Copyable, Sendable {
    public enum Kind: Hashable, Sendable {
        case managed
        case unmanaged(level: Int32 = SpaceRecord.defaultLevel)
        case native(SpaceRecord.Kind)
    }

    public final class Persisted: Sendable, Identifiable {
        private enum Removal { case ready, submitted, complete }

        public let id: SpaceRecord.ID
        private let presence: @Sendable () -> Bool?
        private let remove: @Sendable () -> CGError
        private let removal = Mutex(Removal.ready)

        init(id: SpaceRecord.ID, presence: @escaping @Sendable () -> Bool?, remove: @escaping @Sendable () -> CGError) { (self.id, self.presence, self.remove) = (id, presence, remove) }

        convenience init(id: SpaceRecord.ID, connection: Int32, backend: skylight_space_backend) {
            self.init(
                id: id, presence: { SpaceRecord.presence(of: id, on: connection, backend: backend) },
                remove: { SLSConnectionID(connection).spaceDestroy(id.rawValue, backend: backend, recoveryName: nil) })
        }

        public func destroy(settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
            try submitRemoval()
            try await settleRemoval(within: timeout, clock: clock)
        }

        fileprivate func submitRemoval() throws(WindowServerError) {
            try WindowServerError.checkCancellation()
            try removal.withLock { state throws(WindowServerError) in state = try state == .ready ? beginRemoval() : state }
        }

        private func beginRemoval() throws(WindowServerError) -> Removal {
            try WindowServerError.require(id != 0, .init(CGError.illegalArgument))
            let isPresent = try WindowServerError.require(presence(), or: .unanswered)
            try WindowServerError.checkSubmission(isPresent ? remove() : .success, awaitingObservation: true)
            return isPresent ? .submitted : .complete
        }

        fileprivate func settleRemoval(within timeout: Duration, clock: some Clock<Duration>) async throws(WindowServerError) {
            try await clock.confirm(within: timeout) { [self] in removal.withLock { $0 == .complete } || presence() == false }
            removal.withLock { $0 = .complete }
        }
    }

    struct Creation: Sendable {
        let id: SpaceRecord.ID
        let connection: Int32
        let backend: skylight_space_backend
        let kind: Kind
        let recoveryName: String?

        func isConfirmed() -> Bool {
            let type = SpaceRecord.directType(of: id, on: connection)?.kind
            let matches =
                switch kind {
                case .managed: type == .desktop || ServerTransport.queryManagedDisplays(on: connection).contains { $0.spaceIDs(matching: [.desktop, .fullscreen, .tiled]).contains(id) }
                case .native(let requested): type == requested
                case .unmanaged(let level):
                    SpaceRecord.level(of: id, on: connection, backend: backend) == level && (type == nil || type == .unmanaged)
                        && (recoveryName == nil || SLSConnectionID(connection).spaceCopyName(id.rawValue, backend: backend) as String? == recoveryName)
                }
            return matches && id != 0 && SpaceRecord.presence(of: id, on: connection, backend: backend) == true
        }
    }

    private var native: skylight_owned_space
    private let reference: Persisted
    let creation: Creation

    init(on connection: Int32, kind: Kind, values: [String: Any] = [:], recoveryName: String? = nil, requiresBinding: Bool = false) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let request =
            switch kind {
            case .managed: try skylight_space_request(type: .user, is_native: false, requires_binding: false, level: 0, dock: WindowServerError.require(Dock.process, or: .noSuchProcess).pid)
            case .unmanaged(let level): skylight_space_request(type: .unmanaged, is_native: false, requires_binding: requiresBinding, level: level, dock: 0)
            case .native(let type): try skylight_space_request(type: type.directType, is_native: true, requires_binding: false, level: 0, dock: Dock.process?.pid ?? 0)
            }
        var owned = skylight_owned_space()
        let status = unsafe SLSConnectionID(connection).spaceCreate(request, values: values as CFDictionary, recoveryName: recoveryName as CFString?, &owned)
        try WindowServerError.checkSubmission(status)
        creation = Creation(id: .init(rawValue: owned.space_id), connection: owned.connection.rawValue, backend: owned.backend, kind: kind, recoveryName: recoveryName)
        reference = Persisted(id: creation.id, connection: creation.connection, backend: creation.backend)
        native = owned
    }

    public var id: SpaceRecord.ID { creation.id }
    public var kind: Kind { creation.kind }

    public consuming func persist() -> Persisted {
        var held = consume self
        held.native.space_id = 0
        return held.reference
    }

    public mutating func destroy(settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
        try reference.submitRemoval()
        native.space_id = 0
        try await reference.settleRemoval(within: timeout, clock: clock)
    }

    func confirm(within timeout: Duration, clock: some Clock<Duration>) async throws(WindowServerError) { try await clock.confirm(within: timeout) { [creation] in creation.isConfirmed() } }
}

public struct LockScreenSpace: ~Copyable, Sendable {
    public struct Binding: Sendable {
        fileprivate let space: OwnedSpace.Creation
        fileprivate let windows: [CGWindowID]

        public func settle(within timeout: Duration = .milliseconds(250), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
            try await clock.confirm(within: timeout) { [self] in windows.allSatisfy { window in SpaceRecord.membership(of: window, on: space.connection, backend: space.backend) == [space.id] } }
        }
    }

    private let space: OwnedSpace

    public init(level: Int32 = Self.defaultLevel, settlingWithin timeout: Duration = .milliseconds(250), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
        let created = try OwnedSpace(on: ServerTransport.connectionID(), kind: .unmanaged(level: level), requiresBinding: true)
        try await created.confirm(within: timeout, clock: clock)
        space = created
    }

    public static var defaultLevel: Int32 { SLSSpaceAbsoluteLevelNotificationCenterAtScreenLock() }
    public static var isAvailable: Bool { (try? ServerTransport.connectionID()).map { SLSConnectionID($0).unmanagedSpaceIsAvailable() } == true }

    public var spaceID: SpaceRecord.ID { space.id }

    public func setVisible(_ isVisible: Bool) throws(WindowServerError) { try ServerTransport.live.submitVisibility(isVisible, for: [spaceID], on: space.creation.connection) }

    public func submitBinding(_ ids: some Sequence<CGWindowID>) throws(WindowServerError) -> Binding {
        try WindowServerError.checkCancellation()
        let binding = Binding(space: space.creation, windows: Array(ids.filter { $0 != kCGNullWindowID }.uniqued()))
        let status: CGError = binding.windows.isEmpty ? .success : ServerTransport.live.changeMembership(binding.space.connection, binding.windows, [spaceID], .replacing, .preferred)
        try WindowServerError.checkSubmission(status, awaitingObservation: true)
        return binding
    }

    @MainActor public func submitBinding(_ window: NSWindow) throws(WindowServerError) -> Binding {
        let (id, connection) = (CGWindowID(exactly: window.windowNumber) ?? kCGNullWindowID, space.creation.connection)
        let listed = id == kCGNullWindowID ? nil : ServerTransport.windows(.ids([id]), excludingDesktopElements: false, reading: [], on: connection)?.first { $0.id == id }
        let transform = window.screen?.display()?.quartzToAppKit ?? .verticalFlip(height: Display.ID.main.bounds.height)
        let isOwn = listed.map { record in
            record.isOwned(by: getpid(), connection: connection) && record.bounds.applying(transform).integral == window.frame.integral && Int(record.level) == window.level.rawValue
        }
        try WindowServerError.require(isOwn == true, .absent)
        return try submitBinding(CollectionOfOne(id))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func createSpace(
        _ kind: OwnedSpace.Kind = .managed, values: [String: Any] = [:], recoveryName: String? = nil, requiresBinding: Bool = false, settlingWithin timeout: Duration = .milliseconds(250),
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> OwnedSpace {
        try requireOpen()
        let created = try OwnedSpace(on: sharedConnectionID, kind: kind, values: values, recoveryName: recoveryName, requiresBinding: requiresBinding)
        try await created.confirm(within: timeout, clock: clock)
        return created
    }

    public func destroySpace(id: SpaceRecord.ID, settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
        try requireOpen()
        try await OwnedSpace.Persisted(id: id, connection: sharedConnectionID, backend: .preferred).destroy(settlingWithin: timeout, clock: clock)
    }
}

extension LoginSession {
    public static func lock() throws(WindowServerError) {
        let status = SACLockScreenImmediate()
        try WindowServerError.require(status == 0, .system(Errno(rawValue: status)))
    }
}
