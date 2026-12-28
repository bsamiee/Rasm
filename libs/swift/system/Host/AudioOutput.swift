internal import AudioToolbox
internal import Concurrency
internal import CoreAudio
internal import Dispatch
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioOutput: Equatable, Identifiable, Sendable {
    public enum Request: Equatable, Sendable {
        case step(Float)
        case level(Float)
        case toggleMute

        static func merging(_ queued: ArraySlice<Self>, _ next: Self) -> ArraySlice<Self> {
            switch (queued.last, next) {
            case (.step(let earlier)?, .step(let later)): queued.dropLast() + [.step(earlier + later)]
            case (.level(let level)?, .step(let step)): queued.dropLast() + [.level(min(max(level + step, 0), 1))]
            case (.step?, .level), (.level?, .level): queued.dropLast() + [next]
            case (nil, _), (.toggleMute?, _), (_, .toggleMute): queued + [next]
            }
        }

        func changes(volume: Float?, isMuted: Bool?) -> [Change] {
            func adjusted(to level: Float) -> [Change] {
                let level = min(max(level, 0), 1)
                return [.volume(level)] + (isMuted == nil ? [] : [.muted(level == 0)])
            }
            return switch (self, volume, isMuted) {
            case (.toggleMute, _, let muted?): [.muted(!muted)]
            case (.step(let step), let volume?, _) where step.isFinite: adjusted(to: volume + step)
            case (.level(let level), .some, _) where level.isFinite: adjusted(to: level)
            case (.toggleMute, _, nil), (.step, _, _), (.level, _, _): []
            }
        }
    }

    enum Change: Equatable, Sendable {
        case volume(Float)
        case muted(Bool)
    }

    public let id: UInt32
    public let name: String
    public let volume: Float?
    public let isMuted: Bool?
}

extension AudioOutput {
    private static let volume = PropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    private static let mute = PropertyAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
    private static let queue = DispatchSerialQueue(label: String(reflecting: AudioOutput.self))

    private static func device() throws(HostError) -> AudioHardwareDevice? { try HostQuery.audioOutput.readAudio { try AudioHardwareSystem.shared.defaultOutputDevice } }

    private static func read<Value: ConvertibleFromBytes>(_ property: AudioObjectPropertyAddress, on device: AudioHardwareDevice, as _: Value.Type) throws(HostError) -> Value? {
        switch device.hasProperty(address: property) {
        case false: return nil
        case true:
            let data = try HostQuery.audioOutput.readAudio { try device.propertyData(address: property) }
            try HostQuery.audioOutput.check(size: data.count, expected: MemoryLayout<Value>.size)
            return data.bytes.load(fromByteOffset: 0, as: Value.self)
        }
    }

    private static func levels(on device: AudioHardwareDevice, for request: Request? = nil) throws(HostError) -> (volume: Float?, isMuted: Bool?) {
        let level = request == .toggleMute ? nil : try read(volume, on: device, as: Float.self)
        return (level, try read(mute, on: device, as: UInt32.self).map { muted in muted != 0 })
    }

    public static var current: Self? {
        get throws(HostError) {
            try device().map { device throws(HostError) in
                let state = try levels(on: device)
                return try Self(id: device.id, name: HostQuery.audioOutput.readAudio { try device.name }, volume: state.volume, isMuted: state.isMuted)
            }
        }
    }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable {
        AudioHardwareSystem.changes(of: PropertyAddress(kAudioHardwarePropertyDefaultOutputDevice), query: .audioOutput) { () throws(HostError) in
            try device().map { device in
                [device.id: [volume, mute, PropertyAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementWildcard)]]
            } ?? [:]
        } read: { () throws(HostError) in
            try current
        }
    }

    // --- [REQUESTS]

    private static func apply(_ request: Request) throws(HostError) {
        let device = try HostQuery.audioOutput.require(try device())
        func write<Value: ConvertibleToBytes>(_ value: Value, to property: AudioObjectPropertyAddress) throws(any Error) {
            let data = RawSpan(bytesOf: value).withUnsafeBytes { bytes in unsafe Data(bytes) }
            try device.setPropertyData(address: property, data: data)
        }
        let state = try levels(on: device, for: request)
        let changes = request.changes(volume: state.volume, isMuted: state.isMuted)
        switch changes.first {
        case nil: throw .unsupported(.audioOutput)
        case .some:
            try HostQuery.audioOutput.readAudio {
                try changes.forEach { change in
                    switch change {
                    case .volume(let level): try write(level, to: volume)
                    case .muted(let isMuted): try write(UInt32(isMuted ? 1 : 0), to: mute)
                    }
                }
            }
        }
    }

    public static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, onFailure: @escaping @Sendable (HostError) -> Void = { _ in }) async {
        await drain(requests) { request in do throws(HostError) { try apply(request) } catch { onFailure(error) } }
    }

    static func drain(_ requests: some AsyncSequence<Request, Never> & Sendable, _ perform: @escaping @Sendable (Request) -> Void) async {
        let queued = Mutex<ArraySlice<Request>>([])
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let performed: Void = withTaskExecutorPreference(queue) { await wakes.forEach { _ in AnyIterator { queued.withLock { $0.popFirst() } }.forEach(perform) } }
        await requests.forEach { request in
            queued.withLock { queued in queued = Request.merging(queued, request) }
            wake.yield()
        }
        wake.finish()
        await performed
    }
}
