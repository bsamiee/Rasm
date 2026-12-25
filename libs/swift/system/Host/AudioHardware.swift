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
    private let members: @Sendable () -> [AudioObjectID: [AudioObjectPropertyAddress]]
    private let changed: @Sendable () -> Void
    private let observed = Mutex<[AudioObjectID: Observed]?>([:])

    init(_ root: AudioObjectPropertyAddress, members: @escaping @Sendable () -> [AudioObjectID: [AudioObjectPropertyAddress]], changed: @escaping @Sendable () -> Void) {
        (self.members, self.changed) = (members, changed)
        queue.async { [weak self] in
            self?.observe([AudioObjectID(kAudioObjectSystemObject): [root]]) { self?.follow() }
            self?.follow()
        }
    }

    private func follow() {
        observe(members(), then: changed)
        changed()
    }

    private func observe(_ wanted: [AudioObjectID: [AudioObjectPropertyAddress]], then changed: @escaping @Sendable () -> Void) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let (added, dropped) = observed.withLock { observed -> ([Observed], [Observed]) in
            let added = wanted.filter { id, _ in observed?[id] == nil }.map { id, properties in
                let object = AudioHardwareObject(id: id)
                object.delegates = [ChangeObserver(changed: changed)]
                return Observed(object: object, properties: properties.filter(object.hasProperty(address:)))
            }
            let dropped = wanted.keys.contains(system) ? [:] : observed?.filter { id, _ in id != system && wanted[id] == nil } ?? [:]
            observed = observed?.filter { id, _ in dropped[id] == nil }.merging(added.map { entry in (entry.object.id, entry) }) { _, entry in entry }
            return (observed == nil ? [] : added, Array(dropped.values))
        }
        added.forEach { entry in _ = Result { try entry.object.addListener(forProperties: entry.properties, dispatchQueue: queue) } }
        stop(dropped)
    }

    private func stop(_ entries: [Observed]) { entries.forEach { entry in _ = Result { try entry.object.removeListener(forProperties: entry.properties, dispatchQueue: queue) } } }

    func end() { queue.async { [self] in stop(observed.withLock { observed in observed.take() }.map { observed in Array(observed.values) } ?? []) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioHardwareSystem {
    static func changes(of root: AudioObjectPropertyAddress, following members: @escaping @Sendable () -> [AudioObjectID: [AudioObjectPropertyAddress]]) -> AsyncStream<Void> {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = AudioObserver(root, members: members) { continuation.yield() }
        continuation.onTermination = { _ in observer.end() }
        return changes
    }
}

extension HostQuery {
    func readAudio<Value>(_ body: () throws(any Error) -> Value) throws(HostError) -> Value {
        do { return try body() } catch { throw .audio(self, AudioStatus((error as? AudioHardwareError)?.error ?? kAudioHardwareUnspecifiedError)) }
    }
}
