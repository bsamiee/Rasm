internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreAudio
internal import Dispatch
public import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AudioStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: Int32

    public var name: String { AudioHardwareError(code).errorDescription ?? String(code) }
}

@MemberwiseInit(.fileprivate) private struct ChangeObserver: PropertyListenerDelegate, Sendable {
    fileprivate let changed: @Sendable () -> Void

    func propertiesChanged(properties _: [AudioObjectPropertyAddress]) { changed() }
}

private final class AudioObserver: Sendable {
    private struct Observed: Sendable {
        let object: AudioHardwareObject
        let properties: [AudioObjectPropertyAddress]
    }

    private let queue = DispatchQueue(label: String(reflecting: AudioObserver.self))
    private let query: HostQuery
    private let members: @Sendable () throws(HostError) -> [AudioObjectID: [AudioObjectPropertyAddress]]
    private let changes: AsyncStream<Result<Void, HostError>>.Continuation
    private let observed = Mutex<[AudioObjectID: Observed]?>([:])

    init(
        _ root: AudioObjectPropertyAddress, query: HostQuery, members: @escaping @Sendable () throws(HostError) -> [AudioObjectID: [AudioObjectPropertyAddress]],
        changes: AsyncStream<Result<Void, HostError>>.Continuation
    ) {
        (self.query, self.members, self.changes) = (query, members, changes)
        queue.async { [weak self] in
            do throws(HostError) {
                try self?.observe([AudioObjectID(kAudioObjectSystemObject): [root]]) { self?.follow() }
                self?.follow()
            } catch {
                changes.yield(.failure(error))
                changes.finish()
            }
        }
    }

    private func follow() { changes.yield(Result { () throws(HostError) in try observe(members()) { [changes] in changes.yield(.success(())) } }) }

    private func observe(_ wanted: [AudioObjectID: [AudioObjectPropertyAddress]], then changed: @escaping @Sendable () -> Void) throws(HostError) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let current = observed.withLock(\.self)
        let dropped = wanted.keys.contains(system) ? [:] : current?.filter { id, _ in id != system && wanted[id] == nil } ?? [:]
        let additions = wanted.filter { id, _ in current != nil && current?[id] == nil }.compactMapKeyedValues { id, properties -> Result<Observed, HostError>? in
            let object = AudioHardwareObject(id: id)
            let entry = Observed(object: object, properties: properties.filter(object.hasProperty(address:)))
            return switch entry.properties.first {
            case nil: id == system ? .failure(.unsupported(query)) : nil
            case .some:
                Result { () throws(HostError) -> Observed in
                    object.delegates = [ChangeObserver(changed: changed)]
                    do throws(HostError) { try query.readAudio { try object.addListener(forProperties: entry.properties, dispatchQueue: queue) } } catch {
                        _ = stop(entry)
                        throw error
                    }
                    return entry
                }
            }
        }
        let added = additions.compactMapValues { addition in addition[case: \.success] }
        observed.withLock { observed in observed = current?.filter { id, _ in dropped[id] == nil }.merging(added) { _, entry in entry } }
        let removals = dropped.values.compactMap(stop)
        switch additions.values.lazy.compactMap({ addition in addition[case: \.failure] }).first ?? removals.first {
        case let error?: throw error
        case nil: ()
        }
    }

    private func stop(_ entry: Observed) -> HostError? {
        entry.object.delegates = []
        do throws(HostError) {
            try query.readAudio { try entry.object.removeListener(forProperties: entry.properties, dispatchQueue: queue) }
            return nil
        } catch { return error }
    }

    func end() { queue.async { [self] in observed.withLock { held in held.take() }?.values.forEach { entry in _ = stop(entry) } } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioHardwareSystem {
    static func changes<Value: Equatable & Sendable>(
        of root: AudioObjectPropertyAddress, query: HostQuery, following members: @escaping @Sendable () throws(HostError) -> [AudioObjectID: [AudioObjectPropertyAddress]],
        read: @escaping @Sendable () throws(HostError) -> Value
    ) -> some AsyncSequence<Result<Value, HostError>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<Void, HostError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = AudioObserver(root, query: query, members: members, changes: continuation)
        continuation.onTermination = { _ in observer.end() }
        return changes.map { change in change.flatMap { _ in Result(catching: read) } }.removeDuplicates()
    }
}

extension HostQuery {
    func readAudio<Value>(_ body: () throws(any Error) -> Value) throws(HostError) -> Value {
        do { return try body() } catch { throw .audio(self, AudioStatus((error as? AudioHardwareError)?.error ?? kAudioHardwareUnspecifiedError)) }
    }
}
