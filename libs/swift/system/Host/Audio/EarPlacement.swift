private import CDarwin.CoreAudio
internal import CoreAudio
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension AudioDevice {
    public struct EarPlacement: Hashable, Sendable {
        static let directions: [AudioHardwareDirection] = [.output, .input]

        public enum Side: UInt32, Hashable, Sendable {
            case left = 1
            case right = 2

            var opposite: Self { self == .left ? .right : .left }
        }

        public enum State: UInt32, Hashable, Sendable {
            case inEar = 1
            case outOfEar = 2
            case inCase = 3
        }

        public struct Status: Hashable, Sendable {
            public let primary: OpenEnum<State>
            public let secondary: OpenEnum<State>

            public var isWorn: Bool? {
                switch (primary, secondary) {
                case (.known(.inEar), _), (_, .known(.inEar)): true
                case (.known, .known): false
                case (.unknown, _), (_, .unknown): nil
                }
            }
        }

        public let isEnabled: Result<Bool, HostError>?
        public let primarySide: Result<OpenEnum<Side>, HostError>?
        public let status: Result<Status, HostError>?

        public var issues: [HostError] { [isEnabled?.failure, primarySide?.failure, status?.failure].compactMap(\.self) }

        public func state(of side: Side) throws(HostError) -> OpenEnum<State>? {
            switch try (primarySide?.get(), status?.get()) {
            case (.known(let primary)?, let status?): primary == side ? status.primary : status.secondary
            default: nil
            }
        }
    }

    // --- [READINGS]

    public var earPlacement: EarPlacement? { get throws(HostError) { try AudioSystem.shared.earPlacement(on: self) } }

    public func earPlacementChanges() -> some AsyncSequence<Result<EarPlacement?, HostError>, Never> & Sendable {
        AudioSystem.shared.observations(of: .devices, reading: .earPlacement(self), failed: { $0?.issues.isEmpty == false }, { system throws(HostError) in try system.earPlacement(on: self) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioSystem {
    func earPlacement(on device: AudioDevice) throws(HostError) -> AudioDevice.EarPlacement? {
        try accessory(on: device, directions: AudioDevice.EarPlacement.directions) {
            let enabled = reading(.init(kAudioDevicePropertyInEarDetection, of: device.objectID), of: device.target, Self.flag)
            let side = reading(.init(kAudioDevicePropertyPrimarySide, of: device.objectID), of: device.target) { (word: UInt32, _) in OpenEnum<AudioDevice.EarPlacement.Side>(rawValue: word) }
            let status = reading(.init(kAudioDevicePropertyInEarStatus, of: device.objectID), of: device.target) { (words: SIMD2<UInt32>, _) in
                AudioDevice.EarPlacement.Status(primary: OpenEnum(rawValue: words.x), secondary: OpenEnum(rawValue: words.y))
            }
            return enabled == nil && side == nil && status == nil ? nil : AudioDevice.EarPlacement(isEnabled: enabled, primarySide: side, status: status)
        }
    }
}
