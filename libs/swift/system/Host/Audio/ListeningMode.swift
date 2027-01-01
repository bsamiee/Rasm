internal import CoreAudio
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension AudioDevice {
    public enum ListeningMode: UInt32, CaseIterable, Hashable, Sendable {
        case off = 1
        case noiseCancellation = 2
        case transparency = 3
        case adaptive = 4

        fileprivate var mask: UInt32 { self == .off ? 0 : 1 << (rawValue - Self.noiseCancellation.rawValue) }
    }

    public struct Listening: Hashable, Sendable {
        public struct Capabilities: Hashable, Sendable {
            public let advertised: Set<ListeningMode>
            public let unknownBits: UInt32

            init(mask: UInt32) {
                advertised = Set(ListeningMode.allCases.filter { mode in mode.mask & mask != 0 })
                unknownBits = mask & ~ListeningMode.allCases.reduce(0) { known, mode in known | mode.mask }
            }
        }

        public let current: Result<ListeningMode, HostError>?
        public let capabilities: Result<Capabilities, HostError>?
        public let isSettable: Result<Bool, HostError>?

        public var requestableModes: Set<ListeningMode> {
            get throws(HostError) {
                let (current, capabilities, isSettable) = try (current?.get(), capabilities?.get(), isSettable?.get())
                return current.flatMap { current in isSettable == true ? capabilities?.advertised.subtracting([current]) : nil } ?? []
            }
        }
    }

    // --- [READINGS]

    public var listening: Listening? { get throws(HostError) { try AudioSystem.shared.listening(on: self) } }

    public func listeningChanges() -> some AsyncSequence<Result<Listening?, HostError>, Never> & Sendable {
        AudioSystem.shared.observations(
            of: .devices, reading: .listening(objectID), failed: { value in value?.current?.failure != nil || value?.capabilities?.failure != nil || value?.isSettable?.failure != nil },
            { system throws(HostError) in try system.listening(on: self) })
    }

    // --- [REQUESTS]

    public func setListeningMode(
        _ mode: ListeningMode, confirmingFor interval: Duration, until deadline: ContinuousClock.Instant
    ) async throws(HostError) -> (previous: ListeningMode, current: ListeningMode) {
        try await AudioSystem.shared.setListeningMode(mode, on: self, confirmingFor: interval, until: deadline, clock: ContinuousClock())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioSystem {
    func listening(on device: AudioDevice) throws(HostError) -> AudioDevice.Listening? {
        try admit(device.target)
        let current = try describe(device.target, controls: device.controls)
        switch (current.transportType, current.isAlive) {
        case (kAudioDeviceTransportTypeBluetooth, true) where try current.channelCount(in: .output).get() > 0: break
        default: return nil
        }
        let (active, supported) = (AudioDevice.ListeningMode.address(on: device.objectID), AudioDevice.ListeningMode.capabilities(on: device.objectID))
        let listening = AudioDevice.Listening(
            current: reading(active, of: device.target) { (word: UInt32, query) throws(HostError) -> AudioDevice.ListeningMode in
                try HostError.require(AudioDevice.ListeningMode(rawValue: word), or: .unrecognized(query, String(word)))
            }, capabilities: reading(supported, of: device.target) { (mask: UInt32, _) in AudioDevice.Listening.Capabilities(mask: mask) }, isSettable: isSettable(active, of: device.target))
        return listening.current != nil || listening.capabilities != nil ? listening : nil
    }
}
