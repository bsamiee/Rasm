internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import MacOSSPI
internal import Processes
internal import Synchronization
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
        private let connection: Int32
        let backend: skylight_space_backend
        private let removal = Mutex(Removal.ready)

        fileprivate init(id: SpaceRecord.ID, connection: Int32, backend: skylight_space_backend) { (self.id, self.connection, self.backend) = (id, connection, backend) }

        public func destroy(settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
            try await submitRemoval()?.settleRemoval(within: timeout, clock: clock)
        }

        fileprivate func submitRemoval() throws(WindowServerError) -> Self? {
            try WindowServerError.checkCancellation()
            return try removal.withLock { state throws(WindowServerError) in
                switch state {
                case .complete: return nil
                case .submitted: return self
                case .ready where id == 0: throw .init(CGError.illegalArgument)
                case .ready:
                    switch SpaceRecord.presence(of: id, on: connection, backend: backend) {
                    case nil: throw .unanswered
                    case false?:
                        state = .complete
                        return nil
                    case true?:
                        try SpaceChange.checkSubmission(removeSkyLightSpace(connection: connection, space: id.rawValue, backend: backend), awaitingObservation: true)
                        state = .submitted
                        return self
                    }
                }
            }
        }

        fileprivate func settleRemoval(within timeout: Duration, clock: some Clock<Duration>) async throws(WindowServerError) {
            _ = try await SpaceChange.settled(within: timeout, clock: clock) { [self] in
                switch SpaceRecord.presence(of: id, on: connection, backend: backend) {
                case false?: true
                default: nil
                }
            }
            removal.withLock { $0 = .complete }
        }
    }

    private var native: skylight_owned_space
    private let reference: Persisted
    public var id: SpaceRecord.ID { reference.id }
    public let kind: Kind

    init(on server: ServerConnection, kind: Kind, values: [String: Any] = [:], recoveryName: CFString? = nil) throws(WindowServerError) {
        var owned = skylight_owned_space()
        try server.withQueryConnection { _ throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            let connection = server.sharedConnectionID
            let properties = values as CFDictionary
            let status: CGError =
                switch kind {
                case .managed:
                    switch Dock.process {
                    case let dock?: unsafe skylight_owned_space.createManaged(connection: connection, dock: dock.pid, values: properties, space: &owned)
                    case nil: throw .noSuchProcess
                    }
                case .unmanaged(let level):
                    unsafe skylight_owned_space.createUnmanaged(
                        connection: connection, level: level, values: properties, recoveryName: recoveryName, requiresBinding: recoveryName != nil, space: &owned)
                case .native(let type): unsafe skylight_owned_space.createNative(connection: connection, type: type.rawValue, dock: Dock.process?.pid ?? 0, values: properties, space: &owned)
                }
            try SpaceChange.checkSubmission(status)
        }
        try owned.confirm(kind: kind, recoveryName: recoveryName)
        reference = Persisted(id: .init(rawValue: owned.space_id), connection: owned.connection, backend: owned.backend)
        self.kind = kind
        native = owned
    }

    public consuming func persist() -> Persisted {
        var held = consume self
        held.native.space_id = 0
        return held.reference
    }

    public mutating func destroy(settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
        let pending = try reference.submitRemoval()
        native.space_id = 0
        try await pending?.settleRemoval(within: timeout, clock: clock)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension skylight_owned_space {
    func confirm(kind: OwnedSpace.Kind, recoveryName: CFString? = nil) throws(WindowServerError) {
        let (connection, id, backend) = (self.connection, space_id, self.backend)
        try SpaceChange.wait {
            switch kind {
            case _ where id == 0 || SpaceRecord.presence(of: .init(rawValue: id), on: connection, backend: backend) != true: return false
            case .managed:
                return SLSSpaceGetType?(connection, id) == SpaceRecord.Kind.desktop.rawValue
                    || ServerTransport.queryManagedDisplays(on: connection).contains { $0.managedSpaceIDs.contains(.init(rawValue: id)) }
            case .native(let requested): return SLSSpaceGetType?(connection, id) == requested.rawValue
            case .unmanaged(let requested):
                return SpaceRecord.level(of: .init(rawValue: id), on: connection, backend: backend) == requested
                    && (SLSSpaceGetType?(connection, id)).map { $0 == SpaceRecord.Kind.unmanaged.rawValue } != false
                    && recoveryName.map { copySkyLightSpaceName(connection: connection, space: id, backend: backend) as String? == $0 as String } != false
            }
        }
    }

    var backend: skylight_space_backend { .init(bridged: bridged) }
}

extension skylight_space_backend {
    init(bridged: Bool) {
        self =
            switch bridged {
            case true: .fallback
            case false: .native
            }
    }
}

extension ServerConnection {
    public func createSpace(_ kind: OwnedSpace.Kind = .managed, values: [String: Any] = [:]) throws(WindowServerError) -> OwnedSpace { try OwnedSpace(on: self, kind: kind, values: values) }

    public func destroySpace(id: SpaceRecord.ID, settlingWithin timeout: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock()) async throws(WindowServerError) {
        let space = OwnedSpace.Persisted(id: id, connection: sharedConnectionID, backend: .preferred)
        let pending = try withQueryConnection { _ throws(WindowServerError) in try space.submitRemoval() }
        try await pending?.settleRemoval(within: timeout, clock: clock)
    }
}
