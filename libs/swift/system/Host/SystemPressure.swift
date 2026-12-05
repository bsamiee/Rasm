import AsyncAlgorithms
@unsafe @preconcurrency package import Dispatch
import Encoding
import Foundation
import IOKit.pwr_mgt
import libkern.OSThermalNotification

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemPressure: Encodable, Equatable, Sendable {
    package enum ThermalLevel: Equatable, Hashable, Sendable, Encodable {
        case nominal
        case moderate
        case heavy
        case trapping
        case sleeping
        case unknown(UInt32)

        init(_ level: OSThermalPressureLevel) {
            self =
                switch level {
                    case kOSThermalPressureLevelNominal: .nominal
                    case kOSThermalPressureLevelModerate: .moderate
                    case kOSThermalPressureLevelHeavy: .heavy
                    case kOSThermalPressureLevelTrapping: .trapping
                    case kOSThermalPressureLevelSleeping: .sleeping
                    default: .unknown(level.rawValue)
                }
        }

        package var label: String {
            switch self {
                case .nominal: "nominal"
                case .moderate: "moderate"
                case .heavy: "heavy"
                case .trapping: "trapping"
                case .sleeping: "sleeping"
                case .unknown(let raw): String(raw)
            }
        }

        package func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(label)
        }
    }

    package enum AdvisoryLevel: Equatable, Hashable, Sendable, Encodable {
        case bad
        case ok
        case great
        case unknown(Int)

        init(_ level: Int) {
            self =
                switch level {
                    case kIOSystemLoadAdvisoryLevelBad: .bad
                    case kIOSystemLoadAdvisoryLevelOK: .ok
                    case kIOSystemLoadAdvisoryLevelGreat: .great
                    default: .unknown(level)
                }
        }

        package var label: String {
            switch self {
                case .bad: "bad"
                case .ok: "ok"
                case .great: "great"
                case .unknown(let raw): String(raw)
            }
        }

        package func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(label)
        }
    }

    private enum CodingKeys: CodingKey {
        case memory, thermal, advisory, lowPowerMode
    }

    package let memory: DispatchSource.MemoryPressureEvent
    package let thermal: ThermalLevel
    package let advisory: Result<[String: AdvisoryLevel], HostFailure>
    package let lowPowerMode: Bool

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(memory.description, forKey: .memory)
        try fields.encode(thermal, forKey: .thermal)
        try fields.encode(EncodedResult(advisory), forKey: .advisory)
        try fields.encode(lowPowerMode, forKey: .lowPowerMode)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemPressure {
    package init() throws(HostFailure) {
        let thermal: UInt64
        do throws(DarwinNotification.Failure) {
            thermal = try DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName)).state
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        try self.init(
            memory: DispatchSource.MemoryPressureEvent(rawValue: UInt(Sysctl.value("kern.memorystatus_vm_pressure_level", UInt32()))),
            thermal: ThermalLevel(OSThermalPressureLevel(rawValue: UInt32(truncatingIfNeeded: thermal))),
            advisory: Result { () throws(HostFailure) -> [String: AdvisoryLevel] in
                guard let detailed: CFDictionary = unsafe IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue() else {
                    throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .absent)
                }
                guard let levels = detailed as? [String: Int] else { throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .malformed(String(describing: detailed))) }
                return levels.mapValues(AdvisoryLevel.init)
            },
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
        )
    }

    package static func changes() throws(HostFailure) -> some AsyncSequence<Result<Self, HostFailure>, Never> & Sendable {
        let darwin: AsyncStream<Void>
        do throws(DarwinNotification.Failure) {
            darwin = try DarwinNotification.observe([kIOSystemLoadAdvisoryNotifyName, unsafe String(cString: kOSThermalNotificationPressureLevelName)])
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        let (pressed, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .global())
        source.setEventHandler { signal.yield() }
        signal.onTermination = { _ in source.cancel() }
        source.activate()
        let lowPowerMode = NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange).map { _ in () }
        return chain([()].async, merge(pressed, darwin, lowPowerMode))
            .map { _ in Result { () throws(HostFailure) in try Self() } }
            .removeDuplicates()
    }
}
