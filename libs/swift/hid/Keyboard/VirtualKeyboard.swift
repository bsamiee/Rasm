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
    protocol Device: Actor {
        nonisolated func exclude() -> @Sendable () -> Void
        func activate(delegate: any HIDVirtualDeviceDelegate)
        func dispatchInputReport(data: Data, timestamp: SuspendingClock.Instant) async throws(any Error)
    }

    actor Delegate: HIDVirtualDeviceDelegate {
        private let ledID: HIDReportID
        private nonisolated let inputs: Mutex<OrderedDictionary<HIDReportID?, (report: HIDReport, isAccepted: Bool)>>
        private let changes = Broadcast<Bool>()
        private var leds: UInt8?
        private var isFinished = false

        init(_ layout: VirtualKeyboardLayout) {
            ledID = layout.ledID
            inputs = Mutex(OrderedDictionary(uniqueKeysWithValues: layout.neutral.map { report in (report.id, (report: report, isAccepted: true)) }))
        }

        nonisolated var latest: [HIDReport] { inputs.withLock { inputs in inputs.values.map(\.report) } }

        nonisolated var unsettled: [HIDReport] {
            inputs.withLock(\.values).reversed().filter { report, isAccepted in !isAccepted || report.payload.contains { byte in byte != 0 } }.map { report, _ in
                HIDReport(type: report.type, id: report.id, payload: Data(count: report.payload.count))
            }
        }

        nonisolated func record(_ report: HIDReport, isAccepted: Bool) {
            inputs.withLock { inputs in
                inputs.removeValue(forKey: report.id)
                inputs[report.id] = (report, isAccepted)
            }
        }

        func hidVirtualDevice(_: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?, data: Data) throws(HIDDeviceError) { try set(type, id: id, data: data) }

        func hidVirtualDevice(_: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            try get(type, id: id, maxSize: maxSize)
        }

        func set(_ type: HIDReportType, id: HIDReportID?, data: Data) throws(HIDDeviceError) {
            switch (type, id, data.last) {
            case _ where isFinished: throw .notReady
            case (.output, ledID, let value?) where (data.count == 1 || data.elementsEqual([ledID.rawValue, value])) && value & ~VirtualKeyboardLayout.ledMask == 0:
                leds = value
                changes.yield(value & VirtualKeyboardLayout.capsLock != 0)
            case (.output, ledID, _): throw .badArgument
            default: throw .unsupported
            }
        }

        func get(_ type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            let bytes: Data =
                switch (type, id, inputs.withLock { inputs in inputs[id] }) {
                case _ where isFinished: throw .notReady
                case (.output, ledID, _): Data([ledID.rawValue, leds ?? 0])
                case (.input, _, let input?) where input.isAccepted: input.report.wireBytes
                case (.input, _, .some): throw .notReady
                default: throw .unsupported
                }
            return switch maxSize {
            case bytes.count...: bytes
            default: throw .messageTooLarge
            }
        }

        func capsLockChanges() -> AsyncStream<Bool> {
            changes.stream(initial: leds.map { leds in [leds & VirtualKeyboardLayout.capsLock != 0] } ?? [], bufferingPolicy: .bufferingNewest(1))
        }

        func finish() {
            (isFinished, leds) = (true, nil)
            changes.finish()
        }
    }

    private struct Host: Sendable {
        let device: any Device
        let delegate: Delegate
        let release: @Sendable () -> Void
    }

    public let standardType: KeyboardReport.StandardType
    public let usages: Set<HIDUsage>
    private let layout: VirtualKeyboardLayout
    private let host: Mutex<(live: Host?, isAccepting: Bool, closing: Task<Result<Void, DeviceError>, Never>?)>
    private let turns = AsyncLock<Never>()

    public convenience init?(vendorID: UInt32, standardType: KeyboardReport.StandardType, usages: Set<HIDUsage>) async throws(DeviceError) {
        try await self.init(vendorID: vendorID, standardType: standardType, usages: usages) { properties in HIDVirtualDevice(properties: properties) }
    }

    init?(
        vendorID: UInt32, standardType: KeyboardReport.StandardType, usages: Set<HIDUsage>, create: @Sendable (HIDVirtualDevice.Properties) -> (any Device)?
    ) async throws(DeviceError) {
        (self.standardType, self.usages) = (standardType, Set(usages.map(\.canonical)))
        layout = try VirtualKeyboardLayout(self.usages)
        try DeviceError.checkCancellation()
        let properties = HIDVirtualDevice.Properties(
            descriptor: layout.descriptor, vendorID: vendorID, transport: .virtual, extraProperties: [kIOHIDStandardTypeKey: NSNumber(value: standardType.identifiers.standard)])
        switch create(properties) {
        case nil: return nil
        case let device?:
            let live = Host(device: device, delegate: Delegate(layout), release: device.exclude())
            host = Mutex((live, true, nil))
            await device.activate(delegate: live.delegate)
        }
        do throws(DeviceError) { try DeviceError.checkCancellation() } catch {
            try await finish()
            throw error
        }
    }

    // --- [OUTPUT]

    public func send(_ changes: [KeyboardReport.Change], at time: SuspendingClock.Instant) async throws(DeviceError) -> [(id: HIDReportID, result: Result<Void, DeviceError>)] {
        try await turns.withLock { () async throws(DeviceError) in
            let live = try DeviceError.require(host.withLock { host in host.isAccepting ? host.live : nil }, or: .cancelled)
            return try await send(layout.reports(applying: changes, after: live.delegate.latest), through: live, on: live.device, at: time)
        }
    }

    private func send(
        _ reports: [HIDReport], through live: Host, on device: isolated any Device, at time: SuspendingClock.Instant
    ) async throws(DeviceError) -> [(id: HIDReportID, result: Result<Void, DeviceError>)] {
        var results: [(id: HIDReportID, result: Result<Void, DeviceError>)] = []
        do throws(DeviceError) {
            for report in reports { try await attempt(report, through: live, on: device, at: time, into: &results) }
        } catch {
            host.withLock { host in host.isAccepting = host.isAccepting && results.isEmpty }
            try DeviceError.require(!results.isEmpty, error)
        }
        return results
    }

    private func attempt(
        _ report: HIDReport, through live: Host, on device: isolated any Device, at time: SuspendingClock.Instant, into results: inout [(id: HIDReportID, result: Result<Void, DeviceError>)]
    ) async throws(DeviceError) {
        try DeviceError.checkCancellation()
        let id = try DeviceError.require(host.withLock { host in host.isAccepting } ? report.id : nil, or: .cancelled)
        let result = await submit(report, through: live, on: device, at: time)
        results.append((id, result))
        try result.get()
    }

    private func submit(_ report: HIDReport, through live: Host, on device: isolated any Device, at time: SuspendingClock.Instant) async -> Result<Void, DeviceError> {
        do {
            try await device.dispatchInputReport(data: report.wireBytes, timestamp: time)
            live.delegate.record(report, isAccepted: true)
            return .success(())
        } catch {
            live.delegate.record(report, isAccepted: false)
            return .failure(DeviceError(classifying: error))
        }
    }

    // --- [LEDS]

    public func capsLockChanges() async -> AsyncStream<Bool> {
        let delegate = host.withLock { host in host.live?.delegate }
        return await delegate?.capsLockChanges() ?? AsyncStream { continuation in continuation.finish() }
    }

    // --- [SHUTDOWN]

    public func finish() async throws(DeviceError) {
        let closing = host.withLock { host in
            let live = host.live.take()
            host.isAccepting = false
            host.closing = host.closing ?? live.map(close)
            return host.closing
        }
        try await closing?.value.get()
    }

    private func close(_ live: Host) -> Task<Result<Void, DeviceError>, Never> {
        Task { await Result { () async throws(DeviceError) in try await turns.withLock { () async throws(DeviceError) in try await release(live) } } }
    }

    private func release(_ live: Host) async throws(DeviceError) {
        let results = await Array(live.delegate.unsettled.async.map { report in await self.submit(report, through: live, on: live.device, at: .now) })
        await live.delegate.finish()
        live.release()
        _ = try results.mapCollectingErrors { result throws(DeviceError) in try result.get() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDVirtualDevice: VirtualKeyboard.Device { nonisolated func exclude() -> @Sendable () -> Void { HIDDiscovery.exclude(deviceReference).cancel } }
