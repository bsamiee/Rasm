internal import Algorithms
public import AppKit
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import MacOSSPI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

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

    public static var defaultLevel: Int32 { sls_space_notification_center_at_screen_lock_absolute_level() }
    public static var isAvailable: Bool { (try? ServerTransport.connectionID()).map(skylight_owned_space.unmanagedIsAvailable(on:)) == true }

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
        let transform = window.screen?.display()?.quartzToAppKit ?? .quartzToAppKit
        let isOwn = listed.map { record in
            record.isOwned(by: getpid(), connection: connection) && record.bounds.applying(transform).integral == window.frame.integral && Int(record.level) == window.level.rawValue
        }
        try WindowServerError.require(isOwn == true, .absent)
        return try submitBinding(CollectionOfOne(id))
    }
}
