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

struct AudioHardware: Sendable {
    struct Address: Hashable, Sendable {
        static let devices = Self(kAudioHardwarePropertyDevices)
        static let processes = Self(kAudioHardwarePropertyProcessObjectList)
        static let restarts = Self(kAudioHardwarePropertyServiceRestarted)

        let objectID: AudioObjectID
        let property: AudioObjectPropertyAddress

        init(
            _ selector: AudioObjectPropertySelector, of objectID: AudioObjectID = AudioObjectID(kAudioObjectSystemObject), _ direction: AudioHardwareDirection? = nil,
            element: UInt32 = kAudioObjectPropertyElementMain
        ) {
            let scope = direction.map { direction in direction == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput } ?? kAudioObjectPropertyScopeGlobal
            (self.objectID, property) = (objectID, PropertyAddress(selector, scope: scope, element: element))
        }

        init(everythingOn objectID: AudioObjectID) {
            self.objectID = objectID
            property = PropertyAddress(kAudioObjectPropertySelectorWildcard, scope: kAudioObjectPropertyScopeWildcard, element: kAudioObjectPropertyElementWildcard)
        }

        fileprivate var object: AudioHardwareObject { AudioHardwareObject(id: objectID) }
    }

    var contains: @Sendable (Address) -> Bool = { address in address.object.hasProperty(address: address.property) }
    var isSettable: @Sendable (Address) throws(any Error) -> Bool = { address in try address.object.isPropertySettable(address: address.property) }
    var read: @Sendable (Address) throws(any Error) -> Data = { address in try address.object.propertyData(address: address.property) }

    var write: @Sendable (Address, Data) async throws(any Error) -> Data = { address, data in
        var data = data
        try await address.object.setPropertyData(address: address.property, data: &data)
        return data
    }

    var listen: @Sendable (Address, DispatchQueue, @escaping @Sendable () -> Void) throws(any Error) -> Registration = { address, queue, changed in
        let object = address.object
        object.delegates = [ChangeObserver(changed: changed)]
        try object.addListener(forProperties: [address.property], dispatchQueue: queue)
        return Registration {
            object.delegates = []
            try? object.removeListener(forProperties: [address.property], dispatchQueue: queue)
        }
    }

    var resolve: @Sendable (String) throws(HostError) -> AudioObjectID? = { uid throws(HostError) in try HostQuery.audioDevices.readAudio { try AudioHardwareSystem.shared.device(forUID: uid)?.id } }

    var identify: @Sendable (AudioObjectID) throws(HostError) -> (uid: String, name: String) = { objectID throws(HostError) in
        let device = AudioHardwareDevice(id: objectID)
        return try HostQuery.audioDevices.readAudio { try (device.uid, device.name) }
    }

    var channels: @Sendable (AudioObjectID, AudioHardwareDirection) throws(HostError) -> [UInt32] = { objectID, direction throws(HostError) in
        try HostQuery.audioDevices.readAudio {
            try AudioHardwareDevice(id: objectID).streams.filter { stream in try stream.direction == direction }.flatMap { stream -> Range<UInt32> in
                let first = try UInt32(stream.startingChannel)
                return try first..<first + stream.virtualFormat.mChannelsPerFrame
            }.sorted()
        }
    }

    var describe: @Sendable (AudioObjectID, Result<[AudioDevice.Control], HostError>) throws(HostError) -> AudioDevice = { objectID, controls throws(HostError) in
        try HostQuery.audioDevices.readAudio { try AudioDevice(objectID, controls: controls) }
    }

    var process: @Sendable (AudioObjectID) throws(HostError) -> AudioProcess = { objectID throws(HostError) in try HostQuery.audioProcesses.readAudio { try AudioProcess(objectID) } }
}

final class AudioListeners: Sendable {
    private static let queue = DispatchQueue(label: String(reflecting: AudioListeners.self))

    let wakes: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private let hardware: AudioHardware
    private let held = Mutex<[AudioHardware.Address: Registration]>([:])
    private let isRestarted = Atomic(false)

    init(_ hardware: AudioHardware) {
        self.hardware = hardware
        (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    @discardableResult func follow(_ root: AudioHardware.Address, _ objects: [AudioObjectID]? = []) throws(HostError) -> Bool {
        let current = isRestarted.exchange(false, ordering: .relaxed) ? [:] : held.withLock(\.self)
        let members = objects?.filter { objectID in hardware.contains(AudioHardware.Address(kAudioObjectPropertyClass, of: objectID)) }.map(AudioHardware.Address.init(everythingOn:))
        let followed = Set(members ?? Array(current.keys)).union([root, .restarts])
        do throws(HostError) {
            let next = try followed.map { address throws(HostError) -> (AudioHardware.Address, Registration) in
                let registration = if let held = current[address] { held } else { try listen(to: address) }
                return (address, registration)
            }
            held.withLock { held in held = Dictionary(uniqueKeysWithValues: next) }
            return !followed.isSubset(of: current.keys)
        } catch {
            (current.isEmpty ? wake : nil)?.finish()
            throw error
        }
    }

    private func listen(to address: AudioHardware.Address) throws(HostError) -> Registration {
        try HostQuery.audioDevices.readAudio { try hardware.listen(address, Self.queue) { [weak self] in self?.signal(address) } }
    }

    private func signal(_ address: AudioHardware.Address) {
        isRestarted.logicalOr(address == .restarts, ordering: .relaxed)
        wake.yield()
    }
}

@MemberwiseInit(.fileprivate) private struct ChangeObserver: PropertyListenerDelegate, Sendable {
    fileprivate let changed: @Sendable () -> Void

    func propertiesChanged(properties _: [AudioObjectPropertyAddress]) { changed() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostQuery {
    func readAudio<Value>(_ body: () throws(any Error) -> Value) throws(HostError) -> Value { do { return try body() } catch { throw refusal(error) } }
    func writeAudio<Value>(_ body: () async throws(any Error) -> Value) async throws(HostError) -> Value { do { return try await body() } catch { throw refusal(error) } }

    func word<Value: ConvertibleFromBytes>(_ data: Data, as _: Value.Type = Value.self) throws(HostError) -> Value {
        try check(size: data.count, expected: MemoryLayout<Value>.size)
        return data.bytes.load(fromByteOffset: 0, as: Value.self)
    }

    private func refusal(_ error: any Error) -> HostError { .audio(self, AudioStatus((error as? AudioHardwareError)?.error ?? kAudioHardwareUnspecifiedError)) }
}
