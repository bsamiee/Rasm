private import Concurrency
public import CoreHID
private import Encoding
public import Foundation
public import HIDDevices
private import IOKit
private import IOKit.hid
private import IOKit.hidsystem
private import MemberwiseInit
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class VirtualPointer: Sendable {
    public enum AxisWidth: Sendable {
        case short
        case long

        fileprivate var format: (stride: Int, range: ClosedRange<Int>) {
            switch self {
            case .short: (MemoryLayout<Int16>.size, Int(Int16.min)...Int(Int16.max))
            case .long: (MemoryLayout<Int32>.size, Int(Int32.min)...Int(Int32.max))
            }
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Configuration: Sendable {
        public let reportID: HIDReportID?
        @Init(default: HIDUsage.genericDesktop(.mouse)) public let application: HIDUsage
        @Init(default: HIDUsage.genericDesktop(.pointer)) public let collection: HIDUsage
        @Init(default: 3) public let buttonCount: Int
        @Init(default: AxisWidth.short) public let axisWidth: AxisWidth
        @Init(default: MotionDecoder.pointing) public let axes: Set<HIDUsage>
        @Init(default: []) public let absoluteAxes: Set<HIDUsage>
        public let countsPerInch: Double?
        public let scrollCountsPerInch: Double?
        public let scrollAxisCountsPerInch: SIMD3<Double>?

        fileprivate var prefix: Int { reportID == nil ? 0 : 1 }

        fileprivate var buttonBytes: Int { (buttonCount + UInt8.bitWidth - 1) / UInt8.bitWidth }
        fileprivate var size: Int { prefix + buttonBytes + (absoluteAxes.count + axes.count) * axisWidth.format.stride }

        fileprivate func resolutions() throws(DeviceError) -> [String: NSNumber] {
            let all = axes.union(absoluteAxes)
            let declared = UInt16(exactly: buttonCount) != nil && (buttonCount > 0 || !all.isEmpty) && axes.isDisjoint(with: absoluteAxes)
            try DeviceError.require(declared && all.allSatisfy { $0.usage != nil } && application.usage != nil && collection.usage != nil, .unsupportedReport)
            let rates = [
                kIOHIDPointerResolutionKey: countsPerInch, kIOHIDScrollResolutionKey: scrollCountsPerInch, kIOHIDScrollResolutionXKey: scrollAxisCountsPerInch?.x,
                kIOHIDScrollResolutionYKey: scrollAxisCountsPerInch?.y, kIOHIDScrollResolutionZKey: scrollAxisCountsPerInch?.z
            ]
            return try rates.compactMapValues(\.self).mapValues { rate throws(DeviceError) in
                let fixed = try DeviceError.require(rate.fixedPointWord, or: .unsupportedReport)
                try DeviceError.require(fixed > 0, .unsupportedReport)
                return fixed as NSNumber
            }
        }
    }

    @MemberwiseInit(.public) public struct Report: Hashable, Sendable {
        public var buttons: Set<Int> = []
        public var values: [HIDUsage: Int32] = [:]
    }

    final class Delegate: HIDVirtualDeviceDelegate {
        private let configuration: Configuration
        private let accepted: Mutex<Data>

        init(_ configuration: Configuration) {
            self.configuration = configuration
            let payload = Data(count: configuration.size - configuration.prefix)
            accepted = Mutex(HIDReport(type: .input, id: configuration.reportID, payload: payload).wireBytes)
        }

        var released: Data {
            var bytes = accepted.withLock(\.self)
            bytes.resetBytes(in: configuration.prefix..<(configuration.prefix + configuration.buttonBytes))
            return bytes
        }

        func accept(_ payload: Data) {
            let end = configuration.size - configuration.axes.count * configuration.axisWidth.format.stride
            accepted.withLock { $0.replaceSubrange(0..<end, with: payload.prefix(end)) }
        }

        func get(_ type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            try HIDDeviceError.require(type == .input && id == configuration.reportID, .unsupported)
            try HIDDeviceError.require(configuration.size <= maxSize, .messageTooLarge)
            return try HIDDeviceError.require(accepted.withLockIfAvailable(\.self), or: .notReady)
        }

        func hidVirtualDevice(_: HIDVirtualDevice, receivedSetReportRequestOfType _: HIDReportType, id _: HIDReportID?, data _: Data) throws(HIDDeviceError) { throw .unsupported }
        func hidVirtualDevice(_: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?, maxSize: Int) throws(HIDDeviceError) -> Data {
            try get(type, id: id, maxSize: maxSize)
        }
    }

    public let deviceID: UInt64
    public let configuration: Configuration
    private let axes: [HIDUsage]
    private let reports: Delegate
    private let turns = AsyncLock<Never>()
    private let state: Mutex<(device: (any HIDConnection.VirtualDevice)?, needsRelease: Bool)>

    private init(_ device: any HIDConnection.VirtualDevice, _ configuration: Configuration, axes: [HIDUsage]) {
        (deviceID, self.configuration, self.axes) = (device.deviceID, configuration, axes)
        reports = Delegate(configuration)
        state = Mutex((device, false))
    }

    // --- [LIFETIME]

    public static func withDevice<Value: Sendable>(
        _ configuration: Configuration, properties: (Data, [String: NSNumber]) -> HIDVirtualDevice.Properties, _ body: (VirtualPointer) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try await withDevice(
            configuration,
            creating: { descriptor, resolutions in
                let device = properties(descriptor, resolutions)
                return device.descriptor == descriptor ? HIDVirtualDevice(properties: device) : nil
            }, body)
    }

    static func withDevice<Value: Sendable>(
        _ configuration: Configuration, creating create: (Data, [String: NSNumber]) -> (any HIDConnection.VirtualDevice)?, _ body: (VirtualPointer) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try DeviceError.checkCancellation()
        let resolutions = try configuration.resolutions()
        func order(_ first: HIDUsage, _ second: HIDUsage) -> Bool { (first.page, first.usage ?? 0) < (second.page, second.usage ?? 0) }
        let axes = configuration.absoluteAxes.sorted(by: order) + configuration.axes.sorted(by: order)
        let descriptor = HIDConnection.Descriptor.Tag.pointer(configuration, axes: axes)
        let device = try DeviceError.require(create(descriptor, resolutions), or: .openFailed)
        let release = device.exclude()
        defer { release() }
        let pointer = VirtualPointer(device, configuration, axes: axes)
        await device.activate(delegate: pointer.reports)
        return try await DeviceError.withCleanup { () async throws(DeviceError) in
            try DeviceError.checkCancellation()
            return try await body(pointer)
        } cleanup: { () async throws(DeviceError) in
            try await pointer.finish()
        }
    }

    private func finish() async throws(DeviceError) {
        try await turns.withLock { () async throws(DeviceError) in
            let holder = state.withLock { state in
                let device = state.device.take()
                return state.needsRelease ? device : nil
            }
            try await holder?.submit(reports.released, recording: reports, at: .now)
        }
    }

    // --- [OUTPUT]

    public func send(_ report: Report, at time: SuspendingClock.Instant = .now) async throws(DeviceError) {
        let valid =
            report.buttons.allSatisfy { $0 > 0 && $0 <= configuration.buttonCount }
            && report.values.allSatisfy { usage, value in
                configuration.axisWidth.format.range.contains(Int(value)) && (configuration.axes.contains(usage) || configuration.absoluteAxes.contains(usage))
            }
        try DeviceError.require(valid, .unsupportedReport)
        try await turns.withLock { () async throws(DeviceError) in
            var payload = reports.released
            report.buttons.forEach { button in payload[configuration.prefix + (button - 1) / UInt8.bitWidth] |= 1 << ((button - 1) % UInt8.bitWidth) }
            axes.enumerated().lazy.compactMap { index, axis in report.values[axis].map { (index, $0) } }.forEach { index, value in
                let offset = configuration.prefix + configuration.buttonBytes + index * configuration.axisWidth.format.stride
                var bytes = payload.mutableBytes
                switch configuration.axisWidth {
                case .short: bytes.storeBytes(of: Int16(value), toByteOffset: offset, as: Int16.self, .littleEndian)
                case .long: bytes.storeBytes(of: value, toByteOffset: offset, as: Int32.self, .littleEndian)
                }
            }
            let device = state.withLock { state in
                state.needsRelease = state.needsRelease || !report.buttons.isEmpty
                return state.device
            }
            try await DeviceError.require(device, or: .closed).submit(payload, recording: reports, at: time)
            state.withLock { $0.needsRelease = !report.buttons.isEmpty }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Descriptor.Tag {
    fileprivate static func pointer(_ configuration: VirtualPointer.Configuration, axes: [HIDUsage]) -> Data {
        let count = configuration.buttonCount
        func fields(_ usages: [[UInt8]], in range: ClosedRange<Int>, size: Int, count: Int, flags: HIDConnection.Descriptor.Field.Flags = []) -> [[UInt8]] {
            let extent: [[UInt8]] = [logicalMinimum.encoded(range.lowerBound), logicalMaximum.encoded(range.upperBound), reportSize.encoded(size), reportCount.encoded(count)]
            let attributes = input.encoded(Int(flags.union(.variable).rawValue))
            return count == 0 ? [] : usages + extent + [attributes]
        }
        let buttons = [usagePage.encoded(Int(HIDUsage.ButtonUsage.page)), usageMinimum.encoded(1), usageMaximum.encoded(count)]
        func motion(_ axes: ArraySlice<HIDUsage>, flags: HIDConnection.Descriptor.Field.Flags) -> [[UInt8]] {
            let usages: [[UInt8]] = axes.flatMap { axis -> [[UInt8]] in [usagePage.encoded(Int(axis.page)), usage.encoded(Int(axis.usage ?? 0))] }
            let format = configuration.axisWidth.format
            return fields(usages, in: format.range, size: format.stride * UInt8.bitWidth, count: axes.count, flags: flags)
        }
        let prefix = configuration.reportID.map { [reportID.encoded(Int($0.rawValue))] } ?? []
        let switches = fields(buttons, in: 0...1, size: 1, count: count)
        let padding = fields([], in: 0...1, size: 1, count: -count & (UInt8.bitWidth - 1), flags: .constant)
        let absolute = motion(axes.prefix(configuration.absoluteAxes.count), flags: [])
        let relative = motion(axes.suffix(configuration.axes.count), flags: .relative)
        let items = [prefix, switches, padding, absolute, relative].flatMap(\.self)
        let collection = group(configuration.collection, as: .physical, items)
        return Data(group(configuration.application, as: .application, [collection]))
    }
}

extension HIDConnection.VirtualDevice {
    fileprivate func submit(_ payload: Data, recording reports: VirtualPointer.Delegate, at time: SuspendingClock.Instant) async throws(DeviceError) {
        try await DeviceError.catching { try await dispatchInputReport(data: payload, timestamp: time) }
        reports.accept(payload)
    }
}
