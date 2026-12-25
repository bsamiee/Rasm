internal import AsyncAlgorithms
internal import AudioToolbox
internal import CasePathsCore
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

        static func merging(_ queued: [Self], _ next: Self) -> [Self] {
            switch (queued.last, next) {
            case (.step(let earlier)?, .step(let later)): Array(queued.dropLast()) + [.step(earlier + later)]
            case (.level(let level)?, .step(let step)): Array(queued.dropLast()) + [.level(min(max(level + step, 0), 1))]
            case (.step?, .level), (.level?, .level): Array(queued.dropLast()) + [next]
            case (nil, _), (.toggleMute?, _), (_, .toggleMute): queued + [next]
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

    func changes(for request: Request) -> [Change] {
        switch (request, volume, isMuted) {
        case (.toggleMute, _, let isMuted?): [.muted(!isMuted)]
        case (.step(let step), let volume?, _) where step.isFinite: changes(to: volume + step)
        case (.level(let level), .some, _) where level.isFinite: changes(to: level)
        case (.toggleMute, _, nil), (.step, _, _), (.level, _, _): []
        }
    }

    private func changes(to level: Float) -> [Change] {
        let level = min(max(level, 0), 1)
        return [.volume(level)] + (isMuted == nil ? [] : [.muted(level == 0)])
    }
}

extension AudioOutput {
    private static let volume = PropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    private static let mute = PropertyAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
    private static let queue = DispatchSerialQueue(label: String(reflecting: AudioOutput.self))

    private static func device() throws(HostError) -> AudioHardwareDevice? { try HostQuery.audioOutput.readAudio { try AudioHardwareSystem.shared.defaultOutputDevice } }

    private init(_ device: AudioHardwareDevice) throws(HostError) {
        func read<Value: BitwiseCopyable>(_ property: AudioObjectPropertyAddress, as _: Value.Type) -> Value? {
            let data = device.hasProperty(address: property) ? Result { try device.propertyData(address: property) }[case: \.success] : nil
            return data.flatMap { data in unsafe data.count == MemoryLayout<Value>.size ? data.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Value.self) } : nil }
        }
        try self.init(
            id: device.id, name: HostQuery.audioOutput.readAudio { try device.name }, volume: read(Self.volume, as: Float.self), isMuted: read(Self.mute, as: UInt32.self).map { muted in muted != 0 })
    }

    public static var current: Self? { get throws(HostError) { try device().map { device throws(HostError) in try Self(device) } } }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable {
        let changes = AudioHardwareSystem.changes(of: PropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)) {
            let device = Result { () throws(HostError) in try device() }[case: \.success].flatMap(\.self)
            return device.map { device in
                [device.id: [volume, mute, PropertyAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementWildcard)]]
            } ?? [:]
        }
        return chain([()].async, changes).map { _ in Result { () throws(HostError) in try current } }.removeDuplicates()
    }

    // --- [REQUESTS]

    private static func apply(_ request: Request) throws(HostError) {
        let device = try HostQuery.audioOutput.require(try device())
        func write<Value: BitwiseCopyable>(_ value: Value, to property: AudioObjectPropertyAddress) throws(HostError) {
            let data = withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) }
            try HostQuery.audioOutput.readAudio { try device.setPropertyData(address: property, data: data) }
        }
        let changes = try Self(device).changes(for: request)
        switch changes.first {
        case nil: throw .unsupported(.audioOutput)
        case .some:
            _ = try changes.map { change throws(HostError) in
                switch change {
                case .volume(let level): try write(level, to: volume)
                case .muted(let isMuted): try write(UInt32(isMuted ? 1 : 0), to: mute)
                }
            }
        }
    }

    public static func apply(_ requests: some AsyncSequence<Request, Never> & Sendable, onFailure: @escaping @Sendable (HostError) -> Void = { _ in }) async {
        await drain(requests) { request in do throws(HostError) { try apply(request) } catch { onFailure(error) } }
    }

    static func drain(_ requests: some AsyncSequence<Request, Never> & Sendable, _ perform: @escaping @Sendable (Request) -> Void) async {
        let queued = Mutex<[Request]>([])
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let performed: Void = withTaskExecutorPreference(queue) {
            await wakes.forEach { _ in AnyIterator { queued.withLock { queued in queued.isEmpty ? nil : queued.removeFirst() } }.forEach(perform) }
        }
        await requests.forEach { request in
            queued.withLock { queued in queued = Request.merging(queued, request) }
            wake.yield()
        }
        wake.finish()
        await performed
    }
}
