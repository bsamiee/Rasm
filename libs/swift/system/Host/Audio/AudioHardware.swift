internal import AudioToolbox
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

        fileprivate var route: AudioDevice.Route? { AudioDevice.Route.allCases.first { $0.address == self } }
        var query: HostQuery {
            switch property.mSelector {
            case kAudioHardwarePropertyProcessObjectList, kAudioProcessPropertyDevices, kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput:
                .audioProcesses
            default: route.map(HostQuery.audioRoute) ?? .audioDevices
            }
        }

        fileprivate var accessorySize: Int? {
            switch self {
            case AudioDevice.ListeningMode.address(on: objectID), AudioDevice.ListeningMode.capabilities(on: objectID), AudioDevice.EarPlacement.detection(on: objectID),
                AudioDevice.EarPlacement.side(on: objectID):
                MemoryLayout<UInt32>.size
            case AudioDevice.EarPlacement.status(on: objectID): MemoryLayout<SIMD2<UInt32>>.size
            default: nil
            }
        }

        var changesConfiguration: Bool {
            switch property.mSelector {
            case kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute, kAudioLevelControlPropertyScalarValue,
                kAudioBooleanControlPropertyValue, kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput:
                false
            default: accessorySize == nil
            }
        }

        fileprivate var mainVolume: Self { property.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume ? Self(kAudioDevicePropertyVolumeScalar, of: objectID, .output) : self }

        fileprivate var object: AudioHardwareObject { AudioHardwareObject(id: objectID) }

        fileprivate var control: (kind: AudioClassID, selector: AudioObjectPropertySelector)? {
            switch property.mSelector {
            case kAudioDevicePropertyVolumeScalar: (kAudioVolumeControlClassID, kAudioLevelControlPropertyScalarValue)
            case kAudioDevicePropertyVolumeRangeDecibels: (kAudioVolumeControlClassID, kAudioLevelControlPropertyDecibelRange)
            case kAudioDevicePropertyMute: (kAudioMuteControlClassID, kAudioBooleanControlPropertyValue)
            default: nil
            }
        }

        fileprivate func resolving(_ controls: (AudioObjectID) throws(HostError) -> [Control: [AudioObjectID]]) throws(HostError) -> Self {
            switch control {
            case (let kind, let selector)? where !object.hasProperty(address: property):
                let key = Control(kind: kind, scope: property.mScope, element: property.mElement)
                let matches = try controls(objectID)[key] ?? []
                try HostError.require(matches.count <= 1, .unsupported(.audioDevices))
                return matches.first.map { Self(selector, of: $0) } ?? self
            default: return self
            }
        }
    }

    fileprivate struct Control: Hashable, Sendable {
        let kind: AudioClassID
        let scope: AudioObjectPropertyScope
        let element: AudioObjectPropertyElement

        static func index(_ id: AudioObjectID) throws(HostError) -> [Self: [AudioObjectID]] {
            try HostQuery.audioDevices.readAudio {
                let entries = try AudioHardwareDevice(id: id).controls.flatMap { control in
                    let kinds = try Set([control.classID, control.baseClassID]).intersection([kAudioVolumeControlClassID, kAudioMuteControlClassID])
                    return try kinds.map { kind in (try Self(kind: kind, scope: control.scope, element: control.element), control.id) }
                }
                return Dictionary(grouping: entries, by: { $0.0 }).mapValues { $0.map { $0.1 } }
            }
        }
    }

    struct Property: Hashable, Sendable {
        let requested: Address
        let resolved: Address

        var address: Address { isVirtual ? requested : requested.mainVolume }
        var isVirtual: Bool { resolved.property.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume }
    }

    func property(_ address: Address) throws(HostError) -> Property? {
        let fallback = address.property.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume && !contains(address)
        let selected = fallback ? address.mainVolume : address
        let resolved =
            switch resolveProperty {
            case let lookup?: try lookup(selected)
            case nil: try selected.resolving(Control.index)
            }
        return contains(resolved) ? Property(requested: address, resolved: resolved) : nil
    }

    func mainOutput(_ id: AudioObjectID, includingGain: Bool = true) throws(HostError) -> [Property] {
        let selectors = includingGain ? [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] : [kAudioDevicePropertyMute]
        return try selectors.map { selector throws(HostError) in try property(Address(selector, of: id, .output)) }.compactMap(\.self)
    }

    var contains: @Sendable (Address) -> Bool = { address in address.object.hasProperty(address: address.property) }
    var isSettable: @Sendable (Address) throws(any Error) -> Bool = { address in try address.object.isPropertySettable(address: address.property) }
    var read: @Sendable (Address) throws(any Error) -> Data = { address in
        let object = address.object
        let size = try address.accessorySize.map { expected in (expected, try object.propertyDataSize(address: address.property)) }
        try size.flatMap { expected, count in count == expected ? nil : HostError.size(.audioDevices, expected: expected, read: count) }?.raise()
        return try object.propertyData(address: address.property)
    }

    var write: @Sendable (Address, Data) async throws(any Error) -> Data = { address, data in
        switch (address.route, address) {
        case (.some, _), (_, AudioDevice.ListeningMode.address(on: address.objectID)):
            try address.object.setPropertyData(address: address.property, data: data)
            return data
        default:
            var data = data
            try await address.object.setPropertyData(address: address.property, data: &data)
            return data
        }
    }

    var resolveProperty: (@Sendable (Address) throws(HostError) -> Address)?

    func snapshot() -> Self {
        func shared<Key: Hashable & Sendable, Value: Sendable, Failure: Error>(_ read: @escaping @Sendable (Key) throws(Failure) -> Value) -> @Sendable (Key) throws(Failure) -> Value {
            let values = Mutex<[Key: Result<Value, Failure>]>([:])
            return { key throws(Failure) in
                switch values.withLock({ $0[key] }) {
                case let cached?: return try cached.get()
                case nil:
                    let result = Result { () throws(Failure) in try read(key) }
                    values.withLock { $0[key] = result }
                    return try result.get()
                }
            }
        }
        var source = self
        let controls = shared(Control.index)
        let lookup: @Sendable (Address) throws(HostError) -> Address = resolveProperty ?? { address throws(HostError) in try address.resolving(controls) }
        source.resolveProperty = shared(lookup)
        source.contains = shared(contains)
        source.read = shared(read)
        source.resolve = shared(resolve)
        source.process = shared(process)
        source.isSettable = shared(isSettable)
        return source
    }

    var dependencies: @Sendable (AudioObjectID, [AudioHardwareDirection]) throws(HostError) -> [Address] = { id, directions throws(HostError) in
        try HostQuery.audioDevices.readAudio {
            let device = AudioHardwareDevice(id: id)
            let streams = try device.streams.filter { stream in try directions.contains(stream.direction) }
            let formats = streams.flatMap { stream in [kAudioStreamPropertyStartingChannel, kAudioStreamPropertyVirtualFormat].map { Address($0, of: stream.id) } }
            let controls = try device.controls.flatMap { control in [kAudioControlPropertyScope, kAudioControlPropertyElement].map { Address($0, of: control.id) } }
            return (formats + controls).filter { $0.object.hasProperty(address: $0.property) }
        }
    }

    var listen: @Sendable (Address, DispatchQueue, @escaping @Sendable () -> Void) throws(any Error) -> @Sendable () throws(any Error) -> Void = { address, queue, changed in
        let object = address.object
        object.delegates = [ChangeObserver(callbacks: [address.property: changed])]
        try object.addListener(forProperties: [address.property], dispatchQueue: queue)
        return {
            try object.removeListener(forProperties: [address.property], dispatchQueue: queue)
            object.delegates = []
        }
    }

    var resolve: @Sendable (String) throws(HostError) -> AudioObjectID? = { uid throws(HostError) in try HostQuery.audioDevices.readAudio { try AudioHardwareSystem.shared.device(forUID: uid)?.id } }

    var identify: (@Sendable (AudioObjectID) throws(HostError) -> (uid: String, name: String))?

    func uid(_ id: AudioObjectID) throws(HostError) -> String { try HostQuery.audioDevices.readAudio { try identify?(id).uid ?? AudioHardwareDevice(id: id).uid } }

    func name(_ id: AudioObjectID) throws(HostError) -> String { try HostQuery.audioDevices.readAudio { try identify?(id).name ?? AudioHardwareDevice(id: id).name } }

    var channels: @Sendable (AudioObjectID, AudioHardwareDirection) throws(HostError) -> [UInt32] = { objectID, direction throws(HostError) in
        try HostQuery.audioDevices.readAudio {
            let device = AudioHardwareDevice(id: objectID)
            let streams = try device.streams.filter { stream in try stream.direction == direction }.flatMap { stream -> Range<UInt32> in
                let first = try HostError.require(UInt32(exactly: stream.startingChannel), or: .unsupported(.audioDevices))
                let end = try first.addingReportingOverflow(stream.virtualFormat.mChannelsPerFrame)
                try HostError.require(!end.overflow && first > 0, .unsupported(.audioDevices))
                return first..<end.partialValue
            }
            let scope = direction == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
            let controls = try device.controls.compactMap { control in try control.scope == scope ? control.element : nil }
            return Set(streams + controls).subtracting([kAudioObjectPropertyElementMain, kAudioObjectPropertyElementWildcard]).sorted()
        }
    }

    func elements(of objectID: AudioObjectID, _ direction: AudioHardwareDirection) throws(HostError) -> [UInt32] { try [kAudioObjectPropertyElementMain] + channels(objectID, direction) }

    func contributors(to id: AudioObjectID) throws(HostError) -> ([Property], [Address: Data]) {
        func scalar(_ element: UInt32) throws(HostError) -> Property? { try property(Address(kAudioDevicePropertyVolumeScalar, of: id, .output, element: element)) }
        switch try scalar(kAudioObjectPropertyElementMain) {
        case let main?: return ([main], [:])
        case nil:
            let layout = Address(kAudioDevicePropertyPreferredChannelLayout, of: id, .output)
            let stereo = Address(kAudioDevicePropertyPreferredChannelsForStereo, of: id, .output)
            let query = HostQuery.audioOutput
            let data = try contains(layout) ? query.readAudio { try read(layout) } : nil
            let count = try data.map { data throws(HostError) in
                let size = try HostError.require(UInt32(exactly: data.count), or: .unsupported(query))
                var bytes = UInt32(MemoryLayout<UInt32>.size)
                var channels = UInt32.zero
                let status = unsafe data.withUnsafeBytes { buffer in unsafe AudioFormatGetProperty(kAudioFormatProperty_NumberOfChannelsForLayout, size, buffer.baseAddress, &bytes, &channels) }
                try HostError.require(status == noErr, .audio(query, AudioStatus(status)))
                try HostError.require(channels > 0, .unsupported(query))
                return Int(channels)
            }
            let pair = try count.map { $0 == SIMD2<UInt32>.scalarCount } != false && contains(stereo) ? query.readAudio { try read(stereo) } : nil
            let elements: [UInt32]
            switch (pair, count) {
            case (let pair?, _):
                let sides: SIMD2<UInt32> = try query.word(pair)
                try HostError.require(sides.x != sides.y, .unsupported(query))
                elements = [sides.x, sides.y]
            case (nil, let count?):
                elements = try channels(id, .output)
                try HostError.require(elements.count == count, .unsupported(query))
            case (nil, nil): throw .unsupported(query)
            }
            let properties = try elements.map { element throws(HostError) in
                try HostError.require(element != kAudioObjectPropertyElementMain && element != kAudioObjectPropertyElementWildcard, .unsupported(query))
                return try HostError.require(scalar(element), or: .unsupported(query))
            }
            return (properties, [layout: data, stereo: pair].compactMapValues { $0 })
        }
    }

    var describe: (@Sendable (AudioObjectID, Result<[AudioDevice.Control], HostError>) throws(HostError) -> AudioDevice)?

    func device(_ id: AudioObjectID) throws(HostError) -> AudioDevice { try HostQuery.audioDevices.readAudio { try describe?(id, .success([])) ?? AudioDevice(id) } }

    func supports(_ target: AudioSystem.Target, in directions: [AudioHardwareDirection], bluetooth: Bool) throws(HostError) -> Bool {
        let summary = try describe?(target.objectID, .success([]))
        return try HostQuery.audioDevices.readAudio {
            lazy var device = AudioHardwareDevice(id: target.objectID)
            try HostError.require((summary?.uid ?? device.uid) == target.uid, .superseded(.audioDevices))
            try HostError.require(summary?.isAlive ?? device.isAlive, .absent(.audioDevices))
            let supported =
                try !bluetooth || ((summary?.transportType ?? device.transportType) == kAudioDeviceTransportTypeBluetooth && (summary?.classID ?? device.classID) != kAudioAggregateDeviceClassID)
            func channelCount(_ direction: AudioHardwareDirection) throws(any Error) -> Int {
                try unsafe AudioDevice.channels(direction == .input ? device.inputStreamConfiguration : device.outputStreamConfiguration)
            }
            return try supported && directions.contains { direction in try (summary?.channelCount(in: direction).get() ?? channelCount(direction)) > 0 }
        }
    }

    var process: @Sendable (AudioObjectID) throws(HostError) -> AudioProcess = { objectID throws(HostError) in try HostQuery.audioProcesses.readAudio { try AudioProcess(objectID) } }
}

@MemberwiseInit(.fileprivate) private struct ChangeObserver: PropertyListenerDelegate, Sendable {
    fileprivate let callbacks: [AudioObjectPropertyAddress: @Sendable () -> Void]

    func propertiesChanged(properties: [AudioObjectPropertyAddress]) { properties.lazy.compactMap { callbacks[$0] }.first?() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioDevice.ListeningMode {
    static func address(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6C73_746D, of: objectID) }
    static func capabilities(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6C73_6D73, of: objectID) }
}

extension AudioDevice.EarPlacement {
    static let directions: [AudioHardwareDirection] = [.output, .input]

    static func detection(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6965_6465, of: objectID) }
    static func side(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x7072_6973, of: objectID) }
    static func status(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6965_7362, of: objectID) }
}

extension HostQuery {
    func readAudio<Value>(_ body: () throws(any Error) -> Value) throws(HostError) -> Value { do { return try body() } catch { throw refusal(error) } }
    func writeAudio<Value>(_ body: () async throws(any Error) -> Value) async throws(HostError) -> Value { do { return try await body() } catch { throw refusal(error) } }

    func word<Value: ConvertibleFromBytes>(_ data: Data, as _: Value.Type = Value.self) throws(HostError) -> Value {
        try check(size: data.count, expected: MemoryLayout<Value>.size)
        return data.bytes.load(fromByteOffset: 0, as: Value.self)
    }

    private func refusal(_ error: any Error) -> HostError {
        switch error {
        case HostError.size(.audioDevices, let expected, let read): .size(self, expected: expected, read: read)
        case let failure as HostError: failure
        case is CancellationError: .cancelled
        default: .audio(self, AudioStatus((error as? AudioHardwareError)?.error ?? kAudioHardwareUnspecifiedError))
        }
    }
}
