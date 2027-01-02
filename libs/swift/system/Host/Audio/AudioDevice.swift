public import CasePaths
public import CoreAudio
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioDevice: Equatable, Identifiable, Sendable {
    public enum Route: CaseIterable, Codable, Hashable, Sendable {
        case input
        case output
        case soundEffects

        var direction: AudioHardwareDirection { self == .input ? .input : .output }

        var address: AudioHardware.Address {
            switch self {
            case .input: AudioHardware.Address(kAudioHardwarePropertyDefaultInputDevice)
            case .output: AudioHardware.Address(kAudioHardwarePropertyDefaultOutputDevice)
            case .soundEffects: AudioHardware.Address(kAudioHardwarePropertyDefaultSystemOutputDevice)
            }
        }
    }

    @CasePathable public enum Change: Hashable, Sendable {
        case volume(Float)
        case muted(Bool)
        case listeningMode(ListeningMode)
        case defaultDevice(UInt32)

        var word: UInt32 {
            switch self {
            case .volume(let level): level.bitPattern
            case .muted(let isMuted): isMuted ? 1 : 0
            case .listeningMode(let mode): mode.rawValue
            case .defaultDevice(let objectID): objectID
            }
        }

        func reading(_ word: UInt32) -> Self? {
            switch self {
            case .volume: (0...1).contains(Float(bitPattern: word)) ? .volume(Float(bitPattern: word)) : nil
            case .muted: word <= 1 ? .muted(word != 0) : nil
            case .listeningMode: ListeningMode(rawValue: word).map(Self.listeningMode)
            case .defaultDevice: .defaultDevice(word)
            }
        }
    }

    public struct Control: Equatable, Sendable {
        public let direction: AudioHardwareDirection
        public let element: UInt32
        public let volume: Result<Float, HostError>?
        public let volumeDecibelRange: Result<ClosedRange<Double>, HostError>?
        public let isMuted: Result<Bool, HostError>?
        public let canSetVolume: Result<Bool, HostError>?
        public let canSetMute: Result<Bool, HostError>?
    }

    public let objectID: UInt32
    public internal(set) var classID: UInt32 = kAudioDeviceClassID
    public let uid: String
    public let name: String
    public let modelUID: String
    public let transportType: UInt32
    public let isAlive: Bool
    public let isHidden: Bool
    public internal(set) var controls: Result<[Control], HostError> = .success([])

    let channelCounts: [AudioHardwareDirection: Result<Int, HostError>]
    let eligibility: [Route: Result<Bool, HostError>]
    var generation: UInt64 = 0

    public var id: String { uid }
}

extension AudioDevice {
    static func channels(_ buffers: [AudioBuffer]) -> Int { unsafe buffers.reduce(0) { count, buffer in unsafe count + Int(buffer.mNumberChannels) } }

    init(_ objectID: AudioObjectID) throws(any Error) {
        func attempt<Value>(_ read: () throws(any Error) -> Value) -> Result<Value, HostError> { Result { () throws(HostError) in try HostQuery.audioDevices.readAudio(read) } }
        let device = AudioHardwareDevice(id: objectID)
        try self.init(
            objectID: objectID, classID: device.classID, uid: device.uid, name: device.name, modelUID: device.modelUID, transportType: device.transportType, isAlive: device.isAlive,
            isHidden: device.isHidden,
            channelCounts: [.input: attempt { try unsafe Self.channels(device.inputStreamConfiguration) }, .output: attempt { try unsafe Self.channels(device.outputStreamConfiguration) }],
            eligibility: [
                .input: attempt { try device.canBeDefaultInputDevice }, .output: attempt { try device.canBeDefaultOutputDevice }, .soundEffects: attempt { try device.canBeDefaultSoundEffectsDevice }
            ])
    }

    var target: AudioSystem.Target { AudioSystem.Target(uid: uid, objectID: objectID, generation: generation) }

    public init(uid: String) throws(HostError) { self = try AudioSystem.shared.device(uid: uid) }

    // --- [READINGS]

    public static var all: [Self] { get throws(HostError) { try AudioSystem.shared.allDevices() } }

    fileprivate var hasFailures: Bool {
        channelCounts.values.contains { $0.failure != nil } || eligibility.values.contains { $0.failure != nil } || controls.failure != nil
            || controls.success?.contains { control in
                control.volume?.failure != nil || control.volumeDecibelRange?.failure != nil || control.isMuted?.failure != nil || control.canSetVolume?.failure != nil
                    || control.canSetMute?.failure != nil
            } == true
    }

    public static func changes() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable {
        AudioSystem.shared.observations(of: .devices, failed: { $0.contains(where: \.hasFailures) }, { system throws(HostError) in try system.allDevices() })
    }

    public func channelCount(in direction: AudioHardwareDirection) -> Result<Int, HostError> { channelCounts[direction] ?? .failure(.unsupported(.audioDevices)) }

    public var symbol: String {
        switch Accessory.Transport(audio: transportType) {
        case .builtIn: "speaker.wave.2.fill"
        case .bluetooth, .bluetoothLE, .bluetoothAACP: DeviceModel.Category.headphones.symbol
        case .airPlay: "airplay.audio"
        case .hdmi, .displayPort: "tv"
        case .continuityCaptureWired, .continuityCaptureWireless: DeviceModel.Category.phone.symbol
        default: DeviceModel.Category.speaker.symbol
        }
    }

    public var isInputMuted: Result<Bool, HostError>? {
        switch controls {
        case .success(let controls): controls.lazy.filter { $0.direction == .input }.compactMap(\.isMuted).first
        case .failure(let error): .failure(error)
        }
    }

    public func isUsable(in direction: AudioHardwareDirection) -> Result<Bool, HostError> { isAlive ? channelCount(in: direction).map { $0 > 0 } : .success(false) }

    public func canBeDefault(for route: Route) -> Result<Bool, HostError> {
        isHidden ? .success(false) : isUsable(in: route.direction).flatMap { usable in usable ? eligibility[route] ?? .failure(.unsupported(.audioRoute(route))) : .success(false) }
    }

    // --- [REQUESTS]

    public func setVolume(_ level: Float, direction: AudioHardwareDirection, element: UInt32) async throws(HostError) -> Float {
        try HostError.require(level.isFinite, .outOfRange(.audioDevices, Double(level)))
        return Float(bitPattern: try await AudioSystem.shared.set(.volume(min(max(level, 0), 1)), direction, element, on: .device(target)).word)
    }

    public func setMuted(_ muted: Bool, direction: AudioHardwareDirection, element: UInt32) async throws(HostError) -> Bool {
        try await AudioSystem.shared.set(.muted(muted), direction, element, on: .device(target)).word != 0
    }

    public static func setInputMuted(_ muted: Bool) async throws(HostError) -> Bool { try await AudioSystem.shared.set(.muted(muted), .input, on: .route(.input)).word != 0 }

    public static func toggleInputMute() async throws(HostError) -> Bool { try await AudioSystem.shared.toggleInputMute() }
}

extension AudioDevice.Route {
    public var current: AudioDevice? { get throws(HostError) { try AudioSystem.shared.current(self) } }

    public func changes() -> some AsyncSequence<Result<AudioDevice?, HostError>, Never> & Sendable {
        AudioSystem.shared.observations(of: address, failed: { $0?.hasFailures == true }, { system throws(HostError) in try system.current(self) })
    }

    public func select(uid: String, until deadline: ContinuousClock.Instant) async throws(HostError) -> AudioDevice {
        try await AudioSystem.shared.share(.init(route: self, uid: uid), until: deadline, clock: ContinuousClock())
    }

    public func keep(_ preferences: [AudioDevice.ID], within limit: Duration, onChange: @Sendable (Result<AudioDevice, HostError>) async -> Void = { _ in }) async {
        await AudioSystem.shared.keep(preferences, on: self, within: limit, clock: ContinuousClock(), onChange: onChange)
    }

    @concurrent public func select(_ device: AudioDevice, respecting preferences: [AudioDevice.ID], until deadline: ContinuousClock.Instant) async throws(HostError) -> AudioDevice {
        let kept = AudioSystem.shared.destination(for: self, preferring: preferences)
        return try await kept == nil || kept == device.uid ? select(uid: device.uid, until: deadline) : device
    }
}
