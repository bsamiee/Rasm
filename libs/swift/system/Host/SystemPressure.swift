import AsyncAlgorithms
import Concurrency
@unsafe @preconcurrency import Dispatch
import Encoding
import Foundation
import IOKit.pwr_mgt
import libkern.OSThermalNotification

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemPressure: Encodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case memory, thermal, advisory, lowPowerMode
    }

    let memory: DispatchSource.MemoryPressureEvent
    let thermal: OSThermalPressureLevel
    let advisory: Result<[String: Int], HostFailure>
    let lowPowerMode: Bool

    private static let thermals: [OSThermalPressureLevel: String] = [
        kOSThermalPressureLevelNominal: "nominal", kOSThermalPressureLevelModerate: "moderate", kOSThermalPressureLevelHeavy: "heavy",
        kOSThermalPressureLevelTrapping: "trapping", kOSThermalPressureLevelSleeping: "sleeping",
    ]
    private static let advisories: [Int: String] = [kIOSystemLoadAdvisoryLevelBad: "bad", kIOSystemLoadAdvisoryLevelOK: "ok", kIOSystemLoadAdvisoryLevelGreat: "great"]

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(memory.description, forKey: .memory)
        try fields.encode(Self.thermals[thermal] ?? String(thermal.rawValue), forKey: .thermal)
        try fields.encode(
            EncodedResult(advisory.map { (levels: [String: Int]) -> [String: String] in levels.mapValues { (level: Int) -> String in Self.advisories[level] ?? String(level) } }),
            forKey: .advisory,
        )
        try fields.encode(lowPowerMode, forKey: .lowPowerMode)
    }
}

extension SystemPressure {
    init() throws(HostFailure) {
        let thermal: UInt64
        do throws(DarwinNotification.Failure) {
            thermal = try DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName)).state
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        try self.init(
            memory: DispatchSource.MemoryPressureEvent(rawValue: UInt(sysctlValue("kern.memorystatus_vm_pressure_level", UInt32()))),
            thermal: OSThermalPressureLevel(rawValue: UInt32(truncatingIfNeeded: thermal)),
            advisory: Result { () throws(HostFailure) -> [String: Int] in
                guard let detailed: CFDictionary = unsafe IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue() else {
                    throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .absent)
                }
                guard let levels = detailed as? [String: Int] else { throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .unparsable(String(describing: detailed))) }
                return levels
            },
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
        )
    }

    package static func changes() throws(HostFailure) -> some AsyncSequence<Result<Self, HostFailure>, Never> & Sendable {
        let advised: AsyncStream<Void>
        let thermal: AsyncStream<Void>
        do throws(DarwinNotification.Failure) {
            advised = try DarwinNotification(name: kIOSystemLoadAdvisoryNotifyName).notifications()
            thermal = try DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName)).notifications()
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        let (pressed, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .global())
        source.setEventHandler { signal.yield() }
        signal.onTermination = { _ in source.cancel() }
        source.activate()
        let lowPowerMode = NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange).map { (_: ProcessInfo.PowerStateDidChangeMessage) -> Void in () }
        return chain([()].async, merge(merge(pressed, advised, thermal), lowPowerMode))
            .map { (_: Void) -> Result<Self, HostFailure> in Result { () throws(HostFailure) in try Self() } }
            .removeDuplicates()
    }
}
