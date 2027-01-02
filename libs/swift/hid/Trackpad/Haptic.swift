public import AppKit
public import CasePaths
internal import Concurrency
internal import CoreFoundation
public import Encoding
internal import IOKit
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension MultitouchDevice {
    public struct Haptic: Hashable, Codable, Sendable {
        @CasePathable @dynamicMemberLookup public enum Outcome: Equatable, Sendable {
            case actuated
            case fallback(NSHapticFeedbackManager.FeedbackPattern, after: TrackpadError)

            @MainActor public func performFallback(at time: NSHapticFeedbackManager.PerformanceTime = .now) { self[case: \.fallback]?.0.perform(at: time) }
        }

        @MemberwiseInit(.public) public struct ActuationID: RawRepresentable, Hashable, Codable, Sendable {
            public static let alignment = Self(rawValue: 1)
            public static let levelChange = Self(rawValue: 6)

            public let rawValue: Int32
        }

        @MemberwiseInit(.public) public struct Waveform: Hashable, Codable, Sendable {
            @MemberwiseInit(.public) public struct Tone: Hashable, Codable, Sendable {
                public enum Shape: String, CaseIterable, Codable, Sendable {
                    case sine = "Sine"
                    case square = "Square"
                    case sawtooth = "Sawtooth"
                }

                public var shape: Shape
                public var frequencyKilohertz: Float
                public var amplitude: Float
                @Init @Seconds public var duration: Duration
                @Init @Seconds public var delay: Duration = .zero

                fileprivate func parameters() throws(TrackpadError) -> [String: Any] {
                    try TrackpadError.require(duration > .zero && delay >= .zero && frequencyKilohertz.isFinite && frequencyKilohertz > 0 && amplitude.isFinite && amplitude >= 0, .invalidWaveform)
                    return [
                        kMTActuationTypeKey: shape.rawValue, kMTActuationFrequencykHzKey: frequencyKilohertz, kMTActuationAmplitudeKey: amplitude,
                        kMTActuationDurationMSKey: duration / .milliseconds(1), kMTActuationDelayMSKey: delay / .milliseconds(1)
                    ]
                }
            }

            @MemberwiseInit(.public) public struct Multipliers: Hashable, Codable, Sendable {
                public var light: Float = 1
                public var medium: Float = 1
                public var firm: Float = 1

                fileprivate var parameters: [String: Float] { [Level.light.rawValue: light, Level.medium.rawValue: medium, Level.firm.rawValue: firm] }
            }

            private enum Level: String {
                case light = "Light"
                case medium = "Medium"
                case firm = "Firm"
            }

            public static let maximumToneCount = 5

            public var amplitude: Float
            @Init @Seconds public var duration: Duration
            public var tones: [Tone] = []
            public var baseMultipliers: Multipliers = .init()
            public var toneMultipliers: Multipliers = .init()

            fileprivate func parameters() throws(TrackpadError) -> CFDictionary {
                try TrackpadError.require(duration > .zero && amplitude.isFinite && amplitude > 0 && tones.count <= Self.maximumToneCount, .invalidWaveform)
                let (base, tone) = (baseMultipliers.parameters, toneMultipliers.parameters)
                try TrackpadError.require(base.values.allSatisfy { $0.isFinite && $0 > 0 } && tone.values.allSatisfy { $0.isFinite && $0 >= 0 }, .invalidWaveform)
                let components = try tones.map { component throws(TrackpadError) in try component.parameters() }
                let gaussian: [String: Any] = [kMTActuationTypeKey: kMTActuationTypeGaussian, kMTActuationAmplitudeKey: amplitude, kMTActuationDurationMSKey: duration / .milliseconds(1)]
                let parameters: [String: Any] = [kMTActuationBaseWaveformKey: gaussian, kMTActuationTonesKey: components, kMTActuationBaseMultipliersKey: base, kMTActuationToneMultipliersKey: tone]
                return parameters as CFDictionary
            }
        }

        public static let generic = Self(fallback: .generic)
        public static let alignment = Self()
        public static let levelChange = Self(actuationID: .levelChange, fallback: .levelChange)

        public var actuationID: ActuationID
        public var flags: UInt32
        public var intensity: Float
        @Seconds public var duration: Duration
        private var pattern: Int?

        public init(
            actuationID: ActuationID = .alignment, flags: UInt32 = 0, intensity: Float = 1, duration: Duration = .milliseconds(10), fallback: NSHapticFeedbackManager.FeedbackPattern? = .alignment
        ) { (self.actuationID, self.flags, self.intensity, self.duration, pattern) = (actuationID, flags, intensity, duration, fallback?.rawValue) }

        public var fallback: NSHapticFeedbackManager.FeedbackPattern? {
            get { pattern.flatMap(NSHapticFeedbackManager.FeedbackPattern.init(rawValue:)) }
            set { pattern = newValue?.rawValue }
        }

        static func play(open: () -> Int32, isOpen: () -> Bool? = { false }, actuate: () -> Int32, close: () -> Int32) throws(TrackpadError) {
            let borrowed = try TrackpadError.require(isOpen(), or: .unsupportedActuator)
            let opened = borrowed ? KERN_SUCCESS : open()
            try TrackpadError.withCleanup { () throws(TrackpadError) in
                try TrackpadError.require(opened == KERN_SUCCESS, .actuatorOpenFailed(opened))
                let performed = actuate()
                try TrackpadError.require(performed == KERN_SUCCESS, .actuationFailed(performed))
            } cleanup: { () throws(TrackpadError) in
                let closed = !borrowed && (opened == KERN_SUCCESS || isOpen() == true) ? close() : KERN_SUCCESS
                try TrackpadError.require(closed == KERN_SUCCESS, .actuatorCloseFailed(closed))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchDevice {
    public func actuate(_ haptic: Haptic = .alignment) throws(TrackpadError) -> Haptic.Outcome {
        let seconds = Float(haptic.duration / .seconds(1))
        return try perform(intensity: haptic.intensity, duration: seconds, fallback: haptic.fallback) { () throws(TrackpadError) in
            try play { actuator in actuator.actuate(haptic.actuationID.rawValue, flags: haptic.flags, intensity: haptic.intensity, duration: seconds) }
        }
    }

    public func actuate(
        _ waveform: Haptic.Waveform, click: TrackpadSettings.Click? = nil, intensity: Float = 1, durationMultiplier: Float = 1, fallback: NSHapticFeedbackManager.FeedbackPattern? = nil
    ) throws(TrackpadError) -> Haptic.Outcome {
        let parameters = try waveform.parameters()
        return try perform(intensity: intensity, duration: durationMultiplier, fallback: fallback) { () throws(TrackpadError) in
            let actuation = try TrackpadError.require(MTActuation(dictionary: parameters, reserved: 0), or: .waveformCreationFailed)
            let flags: UInt32 = click.map { 1 << $0.driverLevel } ?? 0
            try play { actuation.actuate(on: $0, flags: flags, intensity: intensity, duration: durationMultiplier) }
        }
    }

    public func withSystemActuationsDisabled<Value: ~Copyable>(_ body: (_ originallyEnabled: Bool) async throws(TrackpadError) -> Value) async throws(TrackpadError) -> Value {
        let (attachment, originallyEnabled) = try await SystemActuations.shared.suppress(self)
        let finished = Deferred<Void, Never>()
        async let restoration = SystemActuations.shared.release(attachment, after: finished)
        let result = await Result { () async throws(TrackpadError) in
            try TrackpadError.checkCancellation()
            let value = try await body(originallyEnabled)
            try TrackpadError.checkCancellation()
            return value
        }
        finished.resolve()
        return try result.joined(with: await restoration)
    }

    public func restoreSystemActuations() async throws(TrackpadError) { try await SystemActuations.shared.retry(self) }

    func openedActuator() throws(TrackpadError) -> (handle: Handle, actuator: MTActuator) {
        let handle = try Handle(opening: self)
        return (handle, try TrackpadError.require(handle.device.actuator, or: handle.device.supportsActuation ? .deviceNotFound(id) : .unsupportedActuator))
    }

    private func play(_ pulse: (MTActuator) -> Int32) throws(TrackpadError) {
        let (handle, actuator) = try openedActuator()
        defer { extendLifetime(handle) }
        func isOpen() -> Bool? {
            var open = false
            return unsafe actuator.getOpen(&open) == KERN_SUCCESS ? open : nil
        }
        try Haptic.play(open: { actuator.open(options: 0) }, isOpen: isOpen, actuate: { pulse(actuator) }, close: { actuator.close() })
    }

    private func perform(intensity: Float, duration: Float, fallback: NSHapticFeedbackManager.FeedbackPattern?, _ body: () throws(TrackpadError) -> Void) throws(TrackpadError) -> Haptic.Outcome {
        try TrackpadError.require(intensity.isFinite && intensity > 0 && duration.isFinite && duration > 0, .invalidWaveform)
        let failure = id == 0 ? TrackpadError.deviceNotFound(id) : TrackpadError.failure(of: body)
        return switch (failure, fallback) {
        case (nil, _): .actuated
        case (let error?, let pattern?) where !error.is(\.actuatorCloseFailed): .fallback(pattern, after: error)
        case (let error?, _): throw error
        }
    }
}

extension NSHapticFeedbackManager.FeedbackPattern {
    @MainActor fileprivate func perform(at time: NSHapticFeedbackManager.PerformanceTime) { NSHapticFeedbackManager.defaultPerformer.perform(self, performanceTime: time) }
}
