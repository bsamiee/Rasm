internal import Concurrency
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
    }

    public final class Edit: Sendable {
        public let original: AudioOutput
        let values: [AudioHardware.Address: AudioDevice.Change]
        let confirmed: Mutex<(revision: Int, values: [AudioHardware.Address: AudioDevice.Change])?>
        let target: AudioSystem.Target
        private let system: AudioSystem

        init(original: AudioOutput, values: [AudioHardware.Address: AudioDevice.Change], revision: Int, target: AudioSystem.Target, system: AudioSystem) {
            (self.original, self.values, self.target, self.system) = (original, values, target, system)
            confirmed = Mutex((revision, values))
        }

        public func apply(_ request: Request) async throws(HostError) -> AudioOutput { try await system.apply(request, during: self) }

        public func commit() async throws(HostError) { try await system.commit(self) }

        public func restore() async throws(HostError) { try await system.restore(self) }

        func close() { confirmed.withLock { confirmed in confirmed = nil } }
    }

    public let id: UInt32
    public let uid: String
    public let name: String
    public let volume: Float?
    public let isMuted: Bool?
}

extension AudioOutput {
    public init(uid: String) throws(HostError) { self = try AudioSystem.shared.output(uid: uid) }

    public static var current: Self? { get throws(HostError) { try AudioSystem.shared.defaultOutput() } }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable { AudioSystem.shared.outputChanges() }

    // --- [REQUESTS]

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

    public func apply(_ request: Request) async throws(HostError) -> Self {
        try await AudioSystem.shared.adjust(.device(AudioSystem.Target(uid: uid, objectID: id))) { output throws(HostError) in try output.adjusted(by: request) }
    }

    public func beginEdit() async throws(HostError) -> Edit { try await AudioSystem.shared.beginEdit(on: self) }

    public static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, onFailure: @escaping @Sendable (HostError) -> Void = { _ in }) async {
        await apply(requests, through: .shared, onFailure: onFailure)
    }

    static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, through system: AudioSystem, onFailure: @escaping @Sendable (HostError) -> Void) async {
        let queued = Mutex<[Request]>([])
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let applied: Void = wakes.map { _ in queued.withLock { queued in exchange(&queued, with: []) } }.filter { requests in !requests.isEmpty }.forEach { requests in
            do throws(HostError) {
                _ = try await system.adjust(.route(.output)) { output in
                    requests.reduce(output) { output, request in
                        do throws(HostError) { return try output.adjusted(by: request) } catch {
                            onFailure(error)
                            return output
                        }
                    }
                }
            } catch { onFailure(error) }
        }
        await requests.forEach { request in
            queued.withLock { queued in queued.append(request) }
            wake.yield()
        }
        wake.finish()
        await applied
    }
}
