internal import AsyncAlgorithms
internal import Concurrency
public import CoreHID
internal import Encoding
internal import Foundation
public import HIDDevices
internal import IOKit.hid
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class VirtualKeyboard: Sendable {
    actor Delegate: HIDVirtualDeviceDelegate {
        fileprivate let layout: VirtualKeyboardLayout
        private nonisolated let inputs: Mutex<OrderedDictionary<HIDReportID?, (neutral: HIDReport, accepted: HIDReport?)>>
        private let changes = Broadcast<Bool>()
        private var leds: UInt8?
        private var isFinished = false

        init(_ layout: VirtualKeyboardLayout) {
            self.layout = layout
            inputs = Mutex(OrderedDictionary(uniqueKeysWithValues: layout.neutral.lazy.map { report in (report.id, (neutral: report, accepted: Optional(report))) }))
        }

        nonisolated var unsettled: [HIDReport] { inputs.withLock(\.values).reversed().compactMap { neutral, accepted in accepted == neutral ? nil : neutral } }

        nonisolated func report(for change: VirtualKeyboardLayout.Change) throws(DeviceError) -> HIDReport {
            let committed = inputs.withLock { $0[change.id]?.accepted }
            return try change.applying(to: DeviceError.require(committed, or: .unsupportedReport))
        }

        nonisolated func record(_ report: HIDReport, isAccepted: Bool) {
            inputs.withLock { inputs in
                switch inputs.index(forKey: report.id) {
                case let index?:
                    inputs.values[index].accepted = isAccepted ? report : nil
                    inputs.moveSubrange(index...index, to: inputs.count)
                case nil: return
                }
            }
        }

        func hidVirtualDevice(_: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?, data: Data) throws(HIDDeviceError) { try set(type, id: id, data: data) }

        func hidVirtualDevice(_: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            try get(type, id: id, maxSize: maxSize)
        }

        func set(_ type: HIDReportType, id: HIDReportID?, data: Data) throws(HIDDeviceError) {
            switch (type, id, data.last) {
            case _ where isFinished: throw .notReady
            case (.output, layout.ledID, let value?) where data.count == 1 || data.count == 2 && data.first == layout.ledID.rawValue:
                try HIDDeviceError.require(value & ~VirtualKeyboardLayout.ledMask == 0, .badArgument)
                leds = value
                changes.yield(value & VirtualKeyboardLayout.capsLock != 0)
            case (.output, layout.ledID, _): throw .badArgument
            default: throw .unsupported
            }
        }

        func get(_ type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            let bytes: Data
            switch (type, id) {
            case _ where isFinished: throw .notReady
            case (.output, layout.ledID): bytes = Data([layout.ledID.rawValue, leds ?? 0])
            case (.input, _):
                let input = try HIDDeviceError.require(inputs.withLock { $0[id] }, or: .unsupported)
                bytes = try HIDDeviceError.require(input.accepted, or: .notReady).wireBytes
            default: throw .unsupported
            }
            try HIDDeviceError.require(bytes.count <= maxSize, .messageTooLarge)
            return bytes
        }

        func capsLockChanges() -> AsyncStream<Bool> { changes.stream(initial: leds.map { leds in [leds & VirtualKeyboardLayout.capsLock != 0] } ?? [], bufferingPolicy: .bufferingNewest(1)) }

        func finish() {
            (isFinished, leds) = (true, nil)
            inputs.withLock { $0.removeAll() }
            changes.finish()
        }
    }

    public let deviceID: UInt64
    public let standardType: KeyboardReport.StandardType
    public let usages: Set<HIDUsage>

    private let reports: Delegate
    private let host: Mutex<(device: any HIDConnection.VirtualDevice, isAccepting: Bool)?>
    private let completion = Deferred<Void, DeviceError>()
    private let release: @Sendable () -> Void
    private let turns = AsyncLock<Never>()

    public convenience init?(
        vendorID: UInt32, standardType: KeyboardReport.StandardType, countryCode: UInt8? = nil, usages: Set<HIDUsage>, configuring: @Sendable (inout HIDVirtualDevice.Properties) -> Void = { _ in }
    ) async throws(DeviceError) {
        func device(_ original: HIDVirtualDevice.Properties) -> (any HIDConnection.VirtualDevice)? {
            var properties = original
            configuring(&properties)
            return properties.descriptor == original.descriptor ? HIDVirtualDevice(properties: properties) : nil
        }
        try await self.init(vendorID: vendorID, standardType: standardType, countryCode: countryCode, usages: usages, create: device)
    }

    init?(
        vendorID: UInt32, standardType: KeyboardReport.StandardType, countryCode: UInt8? = nil, usages: Set<HIDUsage>, create: (HIDVirtualDevice.Properties) -> (any HIDConnection.VirtualDevice)?
    ) async throws(DeviceError) {
        (self.standardType, self.usages) = (standardType, Set(usages.lazy.map(\.canonical)))
        let layout = try VirtualKeyboardLayout(self.usages)
        try DeviceError.checkCancellation()
        let identifiers = standardType.identifiers
        let codes = [kIOHIDStandardTypeKey: identifiers.standard, kIOHIDKeyboardLayoutValueKey: identifiers.layout, kIOHIDCountryCodeKey: countryCode.map(Int.init)]
        let properties = HIDVirtualDevice.Properties(descriptor: layout.descriptor, vendorID: vendorID, transport: .virtual, extraProperties: codes.compactMapValues { $0.map(NSNumber.init(value:)) })
        switch create(properties) {
        case nil: return nil
        case let device?:
            deviceID = device.deviceID
            release = device.exclude()
            reports = Delegate(layout)
            host = Mutex((device: device, isAccepting: true))
            await device.activate(delegate: reports)
        }
        do throws(DeviceError) { try DeviceError.checkCancellation() } catch { throw error.adding([await DeviceError.failure(of: finish)]) }
    }

    // --- [OUTPUT]

    public func send(_ changes: [KeyboardReport.Change], at time: SuspendingClock.Instant) async throws(DeviceError) -> [(id: HIDReportID, result: Result<Void, DeviceError>)] {
        try await turns.withLock { () async throws(DeviceError) in
            let device = try DeviceError.require(host.withLock { current in current?.isAccepting == true ? current?.device : nil }, or: .cancelled)
            let steps = try changes.map(reports.layout.change)
            return steps.isEmpty ? [] : try await send(steps, on: device, at: time)
        }
    }

    private func send(
        _ steps: [VirtualKeyboardLayout.Change], on device: isolated any HIDConnection.VirtualDevice, at time: SuspendingClock.Instant
    ) async throws(DeviceError) -> [(id: HIDReportID, result: Result<Void, DeviceError>)] {
        var results: [(id: HIDReportID, result: Result<Void, DeviceError>)] = []
        results.reserveCapacity(steps.count)
        do throws(DeviceError) {
            for step in steps {
                try DeviceError.require(host.withLock { $0 != nil && !Task.isCancelled }, .cancelled)
                try await results.append((step.id, device.submit(reports.report(for: step), recording: reports, at: time)))
                try results.last?.result.get()
            }
        } catch where !results.isEmpty { host.withLock { state -> Void in state?.isAccepting = false } }
        return results
    }

    // --- [LEDS]

    public func capsLockChanges() async -> AsyncStream<Bool> { await reports.capsLockChanges() }

    // --- [SHUTDOWN]

    public func finish() async throws(DeviceError) {
        switch await withTaskCancellationShield(operation: neutralize) {
        case nil: try await completion.wait().get()
        case let result?:
            release()
            completion.resolve(with: result)
            try result.get()
        }
    }

    private func neutralize() async -> Result<Void, DeviceError>? {
        switch host.withLock({ $0.take() }) {
        case nil: return nil
        case let current?:
            return await Result { () async throws(DeviceError) -> Void in
                defer { await reports.finish() }
                let pending = try await turns.withLock { () async throws(DeviceError) in reports.unsettled }
                let failures = await Array(pending.async.map { [reports] report in await current.device.submit(report, recording: reports, at: .now).failure })
                try DeviceError(failures)?.raise()
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.VirtualDevice {
    fileprivate func submit(_ report: HIDReport, recording reports: VirtualKeyboard.Delegate, at time: SuspendingClock.Instant) async -> Result<Void, DeviceError> {
        let result = await Result { try await dispatchInputReport(data: report.wireBytes, timestamp: time) }.mapError(DeviceError.init(classifying:))
        reports.record(report, isAccepted: result.failure == nil)
        return result
    }
}
