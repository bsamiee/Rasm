internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioOutput: Equatable, Identifiable, Sendable {
    public enum Request: Equatable, Sendable {
        case step(Float)
        case level(Float)
        case setMuted(Bool)
        case toggleMute

        var gain: Float? {
            switch self {
            case .step(let value), .level(let value): value
            case .setMuted, .toggleMute: nil
            }
        }

        func requireFiniteGain() throws(HostError) { try gain.flatMap { $0.isFinite ? nil : HostError.outOfRange(.audioOutput, Double($0)) }?.raise() }

        func applying(to volume: Float?, muted: Bool?) throws(HostError) -> (volume: Float?, isMuted: Bool?) {
            func at(_ level: Float) -> (Float?, Bool?) { (min(max(level, 0), 1), muted.map { _ in level <= 0 }) }
            return switch (self, volume, muted) {
            case (.step(let step), let level?, _): at(level + step)
            case (.level(let level), .some, _): at(level)
            case (.setMuted(let desired), _, .some): (volume, desired)
            case (.toggleMute, _, let current?): (volume, !current)
            case (.step, nil, _), (.level, nil, _), (.setMuted, _, nil), (.toggleMute, _, nil): throw .unsupported(.audioOutput)
            }
        }
    }

    public final class Edit: Sendable {
        struct State: Equatable, Sendable {
            var values: [AudioHardware.Property: AudioDevice.Change]
            let configuration: [AudioHardware.Address: Data]
        }

        public let original: AudioOutput
        let initial: State
        var target: AudioSystem.Target { original.target }
        private let system: AudioSystem

        init(original: AudioOutput, initial: State, system: AudioSystem) { (self.original, self.initial, self.system) = (original, initial, system) }

        func ownedState() throws(HostError) -> State {
            let active = try HostError.require(system.listeners.edits.withLock { $0[target.uid] }, or: .superseded(.audioOutput))
            try HostError.require(active.owner == ObjectIdentifier(self), .superseded(.audioOutput))
            try HostError.require(system.capture(target) == active.state, .superseded(.audioOutput))
            return active.state
        }

        func record(_ change: AudioDevice.Change, at property: AudioHardware.Property) throws(HostError) {
            let shared = change.is(\.volume) && initial.values.keys.contains(where: \.isVirtual)
            let observed = try shared ? system.capture(target) : nil
            let gains = observed?.values.filter { key, value in key.isVirtual || property.isVirtual && value.is(\.volume) } ?? [:]
            try system.listeners.edits.withLock { entries throws(HostError) in
                try HostError.require(entries[target.uid]?.owner == ObjectIdentifier(self), .superseded(.audioOutput))
                try HostError.require(observed.map { $0.configuration == initial.configuration && $0.values.keys == initial.values.keys } ?? true, .superseded(.audioOutput))
                entries[target.uid]?.state.values.merge(gains) { _, value in value }
                entries[target.uid]?.state.values[property] = change
            }
        }

        deinit { system.close(self) }

        public func apply(_ request: Request) async throws(HostError) -> AudioOutput { try await system.apply(request, to: .device(target), during: self) }
        public func commit() async throws(HostError) { try await system.commit(self) }
        public func restore() async throws(HostError) { try await system.restore(self) }
    }

    public let id: UInt32
    public let uid: String
    public let name: String
    public let volume: Float?
    public let isMuted: Bool?
    var generation: UInt64 = 0
}

extension AudioOutput {
    var target: AudioSystem.Target { AudioSystem.Target(uid: uid, objectID: id, generation: generation) }

    public init(uid: String) throws(HostError) { self = try AudioSystem.shared.output(uid: uid) }

    // --- [READINGS]

    public static var current: Self? { get throws(HostError) { try AudioSystem.shared.defaultOutput() } }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable { AudioSystem.shared.outputChanges() }

    // --- [REQUESTS]

    public func apply(_ request: Request) async throws(HostError) -> Self { try await AudioSystem.shared.apply(request, to: .device(target)) }

    public func beginEdit() async throws(HostError) -> Edit { try await AudioSystem.shared.beginEdit(on: self) }

    public static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, onFailure: @escaping @Sendable (HostError) -> Void = { _ in }) async {
        await apply(requests, through: .shared, onFailure: onFailure)
    }

    static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, through system: AudioSystem, onFailure: @escaping @Sendable (HostError) -> Void) async {
        let claim = AudioListeners.Claim(system.listeners)
        var source = requests.makeAsyncIterator()
        while !Task.isCancelled, let request = await source.next(isolation: nil), !Task.isCancelled {
            do throws(HostError) { try await system.apply(request, through: claim) } catch { onFailure(error) }
        }
        do throws(HostError) { try await claim.close() } catch { onFailure(error) }
    }
}
