private import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarMeasurements
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct VirtualPointer: HIDVirtualDeviceDelegate {
    static let descriptor: Data = {
        func item(_ tag: UInt8, _ value: UInt16) -> [UInt8] { [tag | 2, UInt8(truncatingIfNeeded: value), UInt8(value >> 8)] }
        let axes: [HIDUsage.GenericDesktopUsage] = [.x, .y, .wheel]
        let relative: [UInt8] = [0x81, 6]
        let fields: [[UInt8]] = [
            item(0x04, HIDUsage.GenericDesktopUsage.page), item(0x08, HIDUsage.GenericDesktopUsage.mouse.rawValue), [0xA1, 1], item(0x08, HIDUsage.GenericDesktopUsage.pointer.rawValue), [0xA1, 0],
            [0x15, UInt8(bitPattern: .min), 0x25, UInt8(Int8.max), 0x75, UInt8(Int8.bitWidth), 0x95, UInt8(axes.count)], axes.flatMap { item(0x08, $0.rawValue) }, relative,
            item(0x04, HIDUsage.ConsumerUsage.page), item(0x08, HIDUsage.ConsumerUsage.acPan.rawValue), [0x95, 1], relative, [0xC0, 0xC0]
        ]
        return Data(fields.joined())
    }()

    func hidVirtualDevice(_: HIDVirtualDevice, receivedSetReportRequestOfType _: HIDReportType, id _: HIDReportID?, data _: Data) throws(HIDDeviceError) { throw .unsupported }
    func hidVirtualDevice(_: HIDVirtualDevice, receivedGetReportRequestOfType _: HIDReportType, id _: HIDReportID?, maxSize _: Int) throws(HIDDeviceError) -> Data { throw .unsupported }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Experiment.Drive {
    @concurrent func drive() async throws(any Error) -> Experiment.Report {
        let (vendor, times) =
            switch self {
            case .motion(let vendor, let reports): (vendor, reports.map(\.seconds))
            case .keys(let vendor, _, let reports): (vendor, reports.map(\.seconds))
            }
        try Archive.MeasurementError.require(!times.isEmpty, .missing("reports in the drive plan"))
        try Archive.MeasurementError.require(times.allSatisfy { $0 >= 0 && $0 < Experiment.budget / .seconds(1) }, .limit)
        try Archive.MeasurementError.require(times.adjacentPairs().allSatisfy(<=), .unordered)
        try Task.checkCancellation()
        let manager = HIDDeviceManager()
        defer { extendLifetime(manager) }
        let notifications = await manager.monitorNotifications(matchingCriteria: [.init(vendorID: vendor, transport: .virtual)])
        func send(_ id: UInt64, dispatch: (Int, SuspendingClock.Instant) async throws(any Error) -> Void) async throws(DeviceError) -> Duration {
            try await DeviceError.catching {
                let found = try await notifications.contains { change in
                    switch change {
                    case .deviceMatched(let reference): reference.deviceID == id
                    default: false
                    }
                }
                try DeviceError.checkCancellation()
                try DeviceError.require(found, .openFailed)
                let start = SuspendingClock.now
                try await times.indices.async.forEach { index async throws(any Error) in
                    try await Task.sleep(until: start.advanced(by: .seconds(times[index])), tolerance: .zero, clock: .suspending)
                    try Task.checkCancellation()
                    try await dispatch(index, .now)
                }
                return start.duration(to: .now)
            }
        }
        let id: UInt64
        let sent: Result<Duration, DeviceError>
        switch self {
        case .motion(_, let reports):
            let properties = HIDVirtualDevice.Properties(descriptor: VirtualPointer.descriptor, vendorID: vendor, transport: .virtual)
            let device = try DeviceError.require(HIDVirtualDevice(properties: properties), or: .openFailed)
            id = device.deviceReference.deviceID
            let exclusion = HIDDiscovery.exclude(device.deviceReference)
            defer { exclusion.cancel() }
            await device.activate(delegate: VirtualPointer())
            sent = await Result { () async throws(DeviceError) in
                try await send(id) { index, stamp in
                    let report = reports[index]
                    let payload = Data([report.x, report.y, report.wheel, report.pan].map(UInt8.init(bitPattern:)))
                    try await device.dispatchInputReport(data: payload, timestamp: stamp)
                }
            }
        case .keys(_, let layout, let reports):
            let usages = reports.map { HIDUsage(page: $0.page, usage: $0.usage) }
            let keyboard = try await DeviceError.require(VirtualKeyboard(vendorID: vendor, standardType: layout, usages: Set(usages)), or: .openFailed)
            id = keyboard.deviceID
            sent = await Result { () async throws(DeviceError) in
                try await DeviceError.withCleanup { () async throws(DeviceError) in
                    try await send(id) { index, stamp in
                        let change = reports[index].down ? KeyboardReport.Change.pressed(usages[index]) : .released(usages[index])
                        try await keyboard.send([change], at: stamp).forEach { try $0.result.get() }
                    }
                } cleanup: { () async throws(DeviceError) in
                    try await keyboard.finish()
                }
            }
        }
        let released = try await Task.withDeadline(in: Experiment.limit - Experiment.budget, clock: ContinuousClock()) {
            try await notifications.contains { change in
                switch change {
                case .deviceRemoved(let reference): reference.deviceID == id
                default: false
                }
            }
        }
        try Task.checkCancellation()
        let lines = ["virtual device: \(id)\tplanned reports: \(times.count)"]
        return switch sent {
        case .success(let elapsed): .init(lines: lines + ["sent: \(times.count)\telapsed: \(elapsed)"], clean: released == true)
        case .failure(let error): .init(lines: lines, clean: released == true, failures: [error.localizedDescription])
        }
    }
}
