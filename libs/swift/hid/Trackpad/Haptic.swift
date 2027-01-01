public import AppKit
internal import CasePaths
internal import Concurrency
internal import CoreFoundation
public import Encoding
internal import IOKit
internal import IOKit.hidsystem
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension MultitouchDevice {
    public struct Haptic: Hashable, Codable, Sendable {
        public enum Outcome: Equatable, Sendable {
            case actuated
            case fallbackScheduled(after: TrackpadError)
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
                    return ["Type": shape.rawValue, "FrequencykHz": frequencyKilohertz, "Amplitude": amplitude, "DurationMS": duration / .milliseconds(1), "DelayMS": delay / .milliseconds(1)]
                }
            }

            @MemberwiseInit(.public) public struct Multipliers: Hashable, Codable, Sendable {
                public var light: Float = 1
                public var medium: Float = 1
                public var firm: Float = 1

                fileprivate var parameters: [String: Float] { ["Light": light, "Medium": medium, "Firm": firm] }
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
                let gaussian: [String: Any] = ["Type": "Gaussian", "Amplitude": amplitude, "DurationMS": duration / .milliseconds(1)]
                let parameters: [String: Any] = ["BaseWaveform": gaussian, "Tones": components, "BaseMultipliers": base, "ToneMultipliers": tone]
                return parameters as CFDictionary
            }
        }

        public static let generic = Self(fallback: .generic)
        public static let alignment = Self()
        public static let levelChange = Self(actuationID: 6, fallback: .levelChange)

        public var actuationID: Int32
        public var flags: UInt32
        public var intensity: Float
        public var duration: Float
        private var pattern: Int?

        public init(actuationID: Int32 = 1, flags: UInt32 = 0, intensity: Float = 1, duration: Float = 0.01, fallback: NSHapticFeedbackManager.FeedbackPattern? = .alignment) {
            (self.actuationID, self.flags, self.intensity, self.duration, pattern) = (actuationID, flags, intensity, duration, fallback?.rawValue)
        }

        public var fallback: NSHapticFeedbackManager.FeedbackPattern? {
            get { pattern.flatMap(NSHapticFeedbackManager.FeedbackPattern.init(rawValue:)) }
            set { pattern = newValue?.rawValue }
        }

        static func play(open: () -> Int32, isOpen: () -> Bool = { false }, actuate: () -> Int32, close: () -> Int32) throws(TrackpadError) {
            let borrowed = isOpen()
            let opened = borrowed ? KERN_SUCCESS : open()
            try TrackpadError.withCleanup { () throws(TrackpadError) in
                try TrackpadError.require(opened == KERN_SUCCESS, .actuatorOpenFailed(opened))
                let performed = actuate()
                try TrackpadError.require(performed == KERN_SUCCESS, .actuationFailed(performed))
            } cleanup: { () throws(TrackpadError) in
                let closed = !borrowed && (opened == KERN_SUCCESS || isOpen()) ? close() : KERN_SUCCESS
                try TrackpadError.require(closed == KERN_SUCCESS, .actuatorCloseFailed(closed))
            }
        }
    }
}

private actor SystemActuations {
    struct Attachment: Sendable {
        let device: MTDevice
        let actuator: MTActuator
        let id: UInt64

        init(_ target: MultitouchDevice) throws(TrackpadError) {
            try TrackpadError.require(MTActuator.canControlSystemActuations() && MTDevice.canReadService(), .unavailable)
            let attachment = try target.openedActuator()
            id = try TrackpadError.require(attachment.handle.registryID, or: .deviceNotFound(target.id))
            (device, actuator) = (attachment.handle.device, attachment.actuator)
        }

        func read() throws(TrackpadError) -> Bool {
            let client = try TrackpadError.require(makePassiveHIDEventSystemClient(), or: .unavailable)
            defer { extendLifetime(client) }
            let enabled = copyHIDService(in: client, registryID: id).flatMap { IOHIDServiceClientCopyProperty($0, "SystemActuations" as CFString) }.flatMap { decodedProperty($0, as: Bool.self) }
            return try TrackpadError.require(enabled, or: .systemActuationsUnreadable(id))
        }

        func set(_ enabled: Bool) -> (observed: Bool?, failure: TrackpadError?) {
            defer { extendLifetime(device) }
            let status = actuator.setSystemActuationsEnabled(enabled)
            let readback = Result(catching: read)
            let write: TrackpadError? = status == KERN_SUCCESS ? nil : .systemActuationsWriteFailed(enabled: enabled, status: status)
            let mismatch: TrackpadError? = readback.success == !enabled ? .systemActuationsUnconfirmed(enabled: enabled) : nil
            return (readback.success, TrackpadError([write, readback.failure, mismatch]))
        }
    }

    static let shared = SystemActuations()
    private var claims: [UInt64: (originallyEnabled: Bool, count: Int)] = [:]

    func suppress(_ target: MultitouchDevice) throws(TrackpadError) -> (attachment: Attachment, originallyEnabled: Bool) {
        try TrackpadError.checkCancellation()
        let attachment = try Attachment(target)
        let enabled = try attachment.read()
        let claim = claims[attachment.id] ?? (originallyEnabled: enabled, count: 0)
        try TrackpadError.require(claim.count == 0 || !enabled, .systemActuationsUnconfirmed(enabled: false))
        try TrackpadError.checkCancellation()
        let attempt = enabled ? attachment.set(false) : nil
        try attempt?.failure?.adding([restore(attachment, observed: attempt?.observed)]).raise()
        claims[attachment.id] = (claim.originallyEnabled, claim.count + 1)
        return (attachment, claim.originallyEnabled)
    }

    func release(_ attachment: Attachment, after finished: Deferred<Void, Never>) async -> TrackpadError? {
        _ = await finished.outcome()
        claims[attachment.id]?.count -= 1
        let released = claims[attachment.id]?.count == 0 ? claims.removeValue(forKey: attachment.id) : nil
        return released?.originallyEnabled == true ? restore(attachment) : nil
    }

    func retry(_ target: MultitouchDevice) throws(TrackpadError) {
        switch target.registryID {
        case let id? where claims[id]?.count != 0: return
        case nil where !claims.values.contains(where: { $0.count == 0 }): return
        default:
            let attachment = try Attachment(target)
            try (claims[attachment.id]?.count == 0 ? restore(attachment, observed: attachment.read()) : nil)?.raise()
        }
    }

    private func restore(_ attachment: Attachment, observed: Bool? = nil) -> TrackpadError? {
        let attempt = observed == true ? nil : withTaskCancellationShield { attachment.set(true) }
        claims[attachment.id] = (attempt?.observed ?? observed) == true ? nil : (true, 0)
        return attempt?.failure
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchDevice {
    @discardableResult public func actuate(_ haptic: Haptic = .alignment, allowingFallback: @escaping @Sendable () -> Bool = { true }) throws(TrackpadError) -> Haptic.Outcome {
        try perform(intensity: haptic.intensity, duration: haptic.duration, fallback: haptic.fallback, allowingFallback: allowingFallback) { () throws(TrackpadError) in
            try TrackpadError.require(MTActuator.isAvailable(), .unavailable)
            try play { $0.actuate(haptic.actuationID, flags: haptic.flags, intensity: haptic.intensity, duration: haptic.duration) }
        }
    }

    @discardableResult public func actuate(
        _ waveform: Haptic.Waveform, click: TrackpadSettings.Click? = nil, intensity: Float = 1, durationMultiplier: Float = 1, fallback: NSHapticFeedbackManager.FeedbackPattern? = nil,
        allowingFallback: @escaping @Sendable () -> Bool = { true }
    ) throws(TrackpadError) -> Haptic.Outcome {
        let parameters = try waveform.parameters()
        return try perform(intensity: intensity, duration: durationMultiplier, fallback: fallback, allowingFallback: allowingFallback) { () throws(TrackpadError) in
            try TrackpadError.require(MTActuation.isAvailable(), .unavailable)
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

    fileprivate func openedActuator() throws(TrackpadError) -> (handle: Handle, actuator: MTActuator) {
        try TrackpadError.require(MTDevice.canAccessActuator(), .unavailable)
        let handle = try Handle(opening: self)
        return (handle, try TrackpadError.require(handle.device.actuator, or: MTDevice.canReadActuationSupport() && !handle.device.supportsActuation ? .unsupportedActuator : .deviceNotFound(id)))
    }

    private func play(_ pulse: (MTActuator) -> Int32) throws(TrackpadError) {
        let (handle, actuator) = try openedActuator()
        defer { extendLifetime(handle) }
        try Haptic.play(open: { actuator.open(options: 0) }, isOpen: { MTActuator.canReadOpenState() && actuator.isOpen }, actuate: { pulse(actuator) }, close: { actuator.close() })
    }

    private func perform(
        intensity: Float, duration: Float, fallback: NSHapticFeedbackManager.FeedbackPattern?, allowingFallback: @escaping @Sendable () -> Bool, _ body: () throws(TrackpadError) -> Void
    ) throws(TrackpadError) -> Haptic.Outcome {
        try TrackpadError.require(intensity.isFinite && intensity > 0 && duration.isFinite && duration > 0, .invalidWaveform)
        let failure = id == 0 ? TrackpadError.deviceNotFound(id) : TrackpadError.failure(of: body)
        switch (failure, fallback) {
        case (nil, _): return .actuated
        case (let error?, let pattern?) where !error.is(\.actuatorCloseFailed):
            Task { @MainActor in (allowingFallback() ? NSHapticFeedbackManager.defaultPerformer : nil)?.perform(pattern, performanceTime: .now) }
            return .fallbackScheduled(after: error)
        case (let error?, _): throw error
        }
    }
}
