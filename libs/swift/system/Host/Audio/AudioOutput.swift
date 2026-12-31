internal import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioOutput: Equatable, Identifiable, Sendable {
    public enum Request: Equatable, Sendable {
        case step(Float)
        case level(Float)
        case setMuted(Bool)
        case toggleMute
    }

    public final class Edit: Sendable {
        public let original: AudioOutput
        let values: [AudioHardware.Address: AudioDevice.Change]
        var target: AudioSystem.Target { original.target }
        private let system: AudioSystem

        init(original: AudioOutput, values: [AudioHardware.Address: AudioDevice.Change], system: AudioSystem) { (self.original, self.values, self.system) = (original, values, system) }

        deinit { system.close(self) }

        public func apply(_ request: Request) async throws(HostError) -> AudioOutput { try await system.apply(request, during: self) }
        public func commit() async throws(HostError) { try await system.commit(self) }
        public func restore() async throws(HostError) { try await system.restore(self) }
    }

    public let id: UInt32
    public let uid: String
    public let name: String
    public let volume: Float?
    public let isMuted: Bool?
}

extension AudioOutput {
    var target: AudioSystem.Target { AudioSystem.Target(uid: uid, objectID: id) }

    public init(uid: String) throws(HostError) { self = try AudioSystem.shared.output(uid: uid) }

    // --- [READINGS]

    public static var current: Self? { get throws(HostError) { try AudioSystem.shared.defaultOutput() } }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable { AudioSystem.shared.outputChanges() }

    // --- [REQUESTS]

    public func apply(_ request: Request) async throws(HostError) -> Self { try await AudioSystem.shared.adjust(.device(target)) { output throws(HostError) in try output.adjusted(by: request) } }

    public func beginEdit() async throws(HostError) -> Edit { try await AudioSystem.shared.beginEdit(on: self) }

    public static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, onFailure: @escaping @Sendable (HostError) -> Void = { _ in }) async {
        await apply(requests, through: .shared, onFailure: onFailure)
    }

    func adjusted(by request: Request) throws(HostError) -> Self {
        func at(_ level: Float) -> Self { Self(id: id, uid: uid, name: name, volume: min(max(level, 0), 1), isMuted: isMuted.map { _ in level <= 0 }) }
        return switch (request, volume, isMuted) {
        case (.step(let value), _, _) where !value.isFinite, (.level(let value), _, _) where !value.isFinite: throw .outOfRange(.audioOutput, Double(value))
        case (.step(let step), let volume?, _): at(volume + step)
        case (.level(let level), .some, _): at(level)
        case (.setMuted(let isMuted), _, .some): Self(id: id, uid: uid, name: name, volume: volume, isMuted: isMuted)
        case (.toggleMute, _, let isMuted?): Self(id: id, uid: uid, name: name, volume: volume, isMuted: !isMuted)
        case (.step, nil, _), (.level, nil, _), (.setMuted, _, nil), (.toggleMute, _, nil): throw .unsupported(.audioOutput)
        }
    }

    static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, through system: AudioSystem, onFailure: @escaping @Sendable (HostError) -> Void) async {
        let claim = AudioListeners.Claim(system.listeners)
        await requests.prefix { _ in !Task.isCancelled }.forEach { request in
            do throws(HostError) {
                try await system.listeners.follow(claim, .restarts)
                _ = try await system.adjust(.route(.output)) { output throws(HostError) in try output.adjusted(by: request) }
            } catch { onFailure(error) }
        }
        do throws(HostError) { try await claim.close() } catch { onFailure(error) }
    }
}
