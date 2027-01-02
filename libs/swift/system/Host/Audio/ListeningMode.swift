private import CDarwin.CoreAudio
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension AudioDevice {
    public enum ListeningMode: UInt32, CaseIterable, Codable, Hashable, Sendable {
        case off = 1
        case transparency = 3
        case adaptive = 4
        case noiseCancellation = 2

        public var title: LocalizedStringResource {
            switch self {
            case .off: "Off"
            case .transparency: "Transparency"
            case .adaptive: "Adaptive"
            case .noiseCancellation: "Noise Cancellation"
            }
        }

        fileprivate var mask: UInt32? {
            switch self {
            case .off: nil
            case .noiseCancellation: 1 << 0
            case .transparency: 1 << 1
            case .adaptive: 1 << 2
            }
        }
    }

    public struct Listening: Hashable, Sendable {
        public struct Capabilities: Hashable, Sendable {
            public let advertised: Set<ListeningMode>
            public let unknownBits: UInt32

            private static let known = ListeningMode.allCases.lazy.compactMap(\.mask).reduce(UInt32.zero, |)

            init(mask: UInt32) {
                advertised = mask & Self.known == 0 ? [] : Set(ListeningMode.allCases.filter { mode in mode.mask.map { $0 & mask != 0 } ?? true })
                unknownBits = mask & ~Self.known
            }
        }

        public let current: Result<ListeningMode, HostError>?
        public let capabilities: Result<Capabilities, HostError>?
        public let isSettable: Result<Bool, HostError>?

        public var issues: [HostError] { [current?.failure, capabilities?.failure, isSettable?.failure].compactMap(\.self) }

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
        AudioSystem.shared.observations(of: .devices, reading: .listening(self), failed: { $0?.issues.isEmpty == false }, { system throws(HostError) in try system.listening(on: self) })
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
        try accessory(on: device) {
            let active = AudioHardware.Address(kAudioDevicePropertyListeningMode, of: device.objectID)
            let supported = AudioHardware.Address(kAudioDevicePropertyListeningModeCapabilities, of: device.objectID)
            let current = reading(active, of: device.target) { (word: UInt32, query) throws(HostError) -> AudioDevice.ListeningMode in
                try HostError.require(AudioDevice.ListeningMode(rawValue: word), or: .unrecognized(query, String(word)))
            }
            let capabilities = reading(supported, of: device.target) { (mask: UInt32, _) in AudioDevice.Listening.Capabilities(mask: mask) }
            return current == nil && capabilities == nil ? nil : AudioDevice.Listening(current: current, capabilities: capabilities, isSettable: isSettable(active, of: device.target))
        }
    }
}
