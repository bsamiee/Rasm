private import Algorithms
private import Concurrency
private import CoreFoundation
public import CoreHID
private import Dispatch
private import Encoding
internal import Foundation
private import IOKit
private import IOKit.hid
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDDiscovery {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct ReportCollection: Hashable, Sendable {
        enum USBNode: Equatable, Sendable {
            case interface(id: UInt64, number: UInt8?)
            case device
            case ambiguous

            var interfaceNumber: UInt8? { if case .interface(_, let number) = self { number } else { nil } }

            static func service(parents: [Self]?) -> Self {
                parents.flatMap { parents in parents.first.map { first in parents.dropFirst().allSatisfy { $0 == first } ? first : .ambiguous } } ?? .ambiguous
            }
        }

        public let vendorID: UInt32
        public let productID: UInt32?
        public let usage: HIDUsage?

        fileprivate var predicate: [String: Any] {
            let values: [String: Any?] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID, kIOHIDDeviceUsagePageKey: usage?.page, kIOHIDDeviceUsageKey: usage?.usage]
            return values.compactMapValues(\.self)
        }

        static func report(
            status: Int32, type: HIDReportType?, rawID: UInt32, count: Int, capacity: Int, descriptor: borrowing HIDConnection.Descriptor, copy: (Int) -> Data
        ) throws(DeviceError) -> HIDReport {
            try DeviceError.check(status)
            let id = try DeviceError.require(UInt8(exactly: rawID), or: .inputLost)
            try DeviceError.require(type == .input && count >= 0 && count <= capacity, .inputLost)
            let report = try HIDReport(type: .input, id: HIDReportID(rawValue: id), wireBytes: copy(count))
            try descriptor.require(report)
            return report
        }
    }

    private actor Manager {
        private static let callbacks = CallbackRegistry<Manager>()

        private let queue = DispatchSerialQueue(label: String(reflecting: Manager.self))
        private let native = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        private let watch: Watch
        private let criteria: [ReportCollection]
        private var devices: [UInt64: UInt64] = [:]

        init(watch: Watch, criteria: [ReportCollection]) { (self.watch, self.criteria) = (watch, criteria) }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        func start() throws(DeviceError) {
            try DeviceError.checkCancellation()
            let registration = Self.callbacks.register(self)
            IOHIDManagerSetDeviceMatchingMultiple(native, criteria.map(\.predicate) as CFArray)
            unsafe IOHIDManagerRegisterDeviceMatchingCallback(native, { context, result, _, device in unsafe Manager.handler(context, result)?.matched(device) }, registration.context)
            unsafe IOHIDManagerRegisterDeviceRemovalCallback(native, { context, result, _, device in unsafe Manager.handler(context, result)?.removed(device.callbackID) }, registration.context)
            IOHIDManagerSetDispatchQueue(native, queue)
            IOHIDManagerSetCancelHandler(native) { registration.cancel() }
            IOHIDManagerActivate(native)
            watch.install { Task { await self.cancel() } }
        }

        private func cancel() { IOHIDManagerCancel(native) }

        @unsafe private static func handler(_ context: UnsafeMutableRawPointer?, _ result: IOReturn) -> Manager? {
            let manager = unsafe callbacks[context]
            switch result {
            case kIOReturnSuccess: return manager
            default:
                manager?.watch.finish(DeviceError.ioKit(result))
                return nil
            }
        }

        private nonisolated func matched(_ device: IOHIDDevice) {
            let object = device.callbackID
            let (vendor, product): (UInt32?, UInt32?) = (device[kIOHIDVendorIDKey], device[kIOHIDProductIDKey])
            lazy var usages = device.usages
            let collection = criteria.firstNonNil { criterion -> ReportCollection? in
                switch criterion.usage {
                case _ where criterion.vendorID != vendor || criterion.productID != nil && criterion.productID != product: nil
                case let usage?: HIDUsage.declared(usages.primary, usages.reported).first(where: usage.matches).map { ReportCollection(vendorID: criterion.vendorID, productID: product, usage: $0) }
                case nil: ReportCollection(vendorID: criterion.vendorID, productID: product)
                }
            }
            switch (collection, RegistryEntry.Device(retaining: device)) {
            case (let collection?, let service?):
                assumeIsolated { manager in
                    manager.devices[object] = service.id
                    manager.watch.match(.reportCollection(collection), deviceID: service.id, object: object) { [manager, service] connection async throws(DeviceError) in
                        defer { extendLifetime(manager) }
                        return try await Device().open(service, connection: connection)
                    }
                }
            default: break
            }
        }

        private nonisolated func removed(_ object: UInt64) {
            assumeIsolated { manager in
                switch manager.devices.removeValue(forKey: object) {
                case let id?: manager.watch.remove(deviceID: id, object: object)
                case nil: ()
                }
            }
        }
    }

    private actor Device {
        @safe private final class Input: ~Sendable {
            let connection: HIDConnection
            let descriptor: HIDConnection.Descriptor
            let buffer: UnsafeMutablePointer<UInt8>?
            let capacity: Int
            let drained = Deferred<Void, Never>()

            init(_ connection: HIDConnection, descriptor: HIDConnection.Descriptor, size: Int) {
                (self.connection, self.descriptor, capacity) = (connection, descriptor, size)
                unsafe buffer = size > 0 ? .allocate(capacity: size) : nil
            }

            deinit { unsafe buffer?.deallocate() }

            @unsafe static func handler(_ context: UnsafeMutableRawPointer?) -> Input? { unsafe context.map { address in unsafe Unmanaged<Input>.fromOpaque(address).takeUnretainedValue() } }

            func receive(_ status: Int32, type: IOHIDReportType, id: UInt32, count: Int, time: UInt64, copy: (Int) -> Data) {
                connection.receive(timestamp: .ioKit(time), timebase: HIDConnection.Event.Timestamp.timebase) { () throws(DeviceError) in
                    let report = try ReportCollection.report(
                        status: status, type: type == kIOHIDReportTypeInput ? .input : nil, rawID: id, count: count, capacity: capacity, descriptor: descriptor, copy: copy)
                    return (report, report.id)
                }
            }
        }

        private let queue = DispatchSerialQueue(label: String(reflecting: Device.self))
        private let input = DispatchSerialQueue(label: String(reflecting: Input.self))
        private var device: IOHIDDevice?
        private var monitoring: Input?

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        func open(_ service: RegistryEntry.Device, connection: HIDConnection) throws(DeviceError) -> HIDConnection.Client {
            defer { extendLifetime(service) }
            let native = try DeviceError.require(IOHIDDeviceCreate(kCFAllocatorDefault, service.entry.object), or: .openFailed)
            try connection.confirm()
            let options = IOOptionBits(kIOHIDOptionsTypeNone)
            switch IOHIDDeviceOpen(native, options) {
            case kIOReturnSuccess: break
            case kIOReturnExclusiveAccess:
                let status = IOHIDDeviceClose(native, options)
                throw DeviceError.ioKit(kIOReturnExclusiveAccess).adding([status == kIOReturnSuccess ? nil : .ioKit(status)])
            case let status: throw .ioKit(status)
            }
            device = native
            let descriptor = native.descriptor(of: service)
            return HIDConnection.Client(
                descriptor: descriptor, elements: descriptor.elements(of: native),
                transport: HIDConnection.Transport(
                    send: { report, admit async throws(DeviceError) in try await self.send(report, admit: admit) },
                    report: { type, id, admit async throws(DeviceError) in try await self.report(type, id: id, declared: descriptor.wireLength(type, id: id) ?? 0, admit: admit) },
                    update: { _, _ in .failed(.unsupportedRoute) }), seize: { _ async throws(DeviceError) in throw .unsupportedRoute },
                monitor: { selection, admit async throws(DeviceError) in try await self.monitor(connection, descriptor, capacity: selection?.capacity, admit: admit) },
                close: { () async throws(DeviceError) in try await self.close() })
        }

        private func monitor(_ connection: HIDConnection, _ descriptor: HIDConnection.Descriptor, capacity: Int?, admit: @Sendable () throws(DeviceError) -> Void) throws(DeviceError) {
            let native = try DeviceError.require(device, or: .closed)
            let declared = descriptor.inputIDs.lazy.compactMap { descriptor.wireLength(.input, id: $0) }.max() ?? 0
            let size: Int = declared == 0 ? 0 : Swift.max(native[kIOHIDMaxInputReportSizeKey] ?? 0, declared)
            try admit()
            switch capacity {
            case let depth? where size > 0 && depth > (native[kIOHIDMaxReportBufferCountKey] ?? 0):
                try DeviceError.require(IOHIDDeviceSetProperty(native, kIOHIDMaxReportBufferCountKey as CFString, NSNumber(value: UInt32(clamping: depth))), .inputLost)
            default: ()
            }
            let active = Input(connection, descriptor: descriptor, size: size)
            let context = unsafe Unmanaged.passUnretained(active).toOpaque()
            unsafe IOHIDDeviceRegisterRemovalCallback(native, { context, _, _ in unsafe Input.handler(context)?.connection.removed() }, context)
            switch unsafe active.buffer {
            case let buffer?:
                unsafe IOHIDDeviceRegisterInputReportWithTimeStampCallback(
                    native, buffer, size,
                    { context, status, _, type, id, bytes, count, time in
                        unsafe Input.handler(context)?.receive(status, type: type, id: id, count: count, time: time) { length in unsafe Data(bytes: bytes, count: length) }
                    }, context)
            case nil: ()
            }
            IOHIDDeviceSetDispatchQueue(native, input)
            IOHIDDeviceSetCancelHandler(native) { [drained = active.drained] in drained.resolve() }
            monitoring = active
            IOHIDDeviceActivate(native)
        }

        private func send(_ report: HIDReport, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) {
            let (native, type) = (try DeviceError.require(device, or: .closed), try DeviceError.require(report.type.controlType, or: .unsupportedRoute))
            try unsafe report.wireBytes.withUnsafeBytes { bytes throws(DeviceError) in
                let address = try unsafe DeviceError.require(bytes.bindMemory(to: UInt8.self).baseAddress, or: .unsupportedReport)
                _ = try admit()
                try DeviceError.check(unsafe IOHIDDeviceSetReport(native, type, CFIndex(report.id?.rawValue ?? 0), address, bytes.count))
            }
        }

        private func report(_ type: HIDReportType, id: HIDReportID?, declared: Int, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) -> Data {
            let (native, kind) = (try DeviceError.require(device, or: .closed), try DeviceError.require(type.controlType, or: .unsupportedRoute))
            let size: Int = Swift.max(native[type == .feature ? kIOHIDMaxFeatureReportSizeKey : kIOHIDMaxOutputReportSizeKey] ?? 0, declared)
            var (data, count) = (Data(count: size), size)
            try unsafe data.withUnsafeMutableBytes { bytes throws(DeviceError) in
                let address = try unsafe DeviceError.require(bytes.bindMemory(to: UInt8.self).baseAddress, or: .unsupportedReport)
                _ = try admit()
                try DeviceError.check(unsafe IOHIDDeviceGetReport(native, kind, CFIndex(id?.rawValue ?? 0), address, &count))
            }
            try DeviceError.require((0...size).contains(count), .inputLost)
            data.count = count
            return data
        }

        private func close() async throws(DeviceError) {
            let native = try DeviceError.require(device.take(), or: .closed)
            switch monitoring.take() {
            case let active?:
                IOHIDDeviceCancel(native)
                await active.drained.wait().get()
                extendLifetime(active)
            case nil: ()
            }
            try DeviceError.check(IOHIDDeviceClose(native, IOOptionBits(kIOHIDOptionsTypeNone)))
        }
    }

    public convenience init(reportCollections: [ReportCollection]) async throws(DeviceError) {
        try DeviceError.checkCancellation()
        try DeviceError.require(!reportCollections.isEmpty && reportCollections.allSatisfy { $0.productID != nil || $0.usage != nil }, .unsupportedReport)
        self.init()
        try await withTaskCancellationHandler { [watch] () async throws(DeviceError) in
            try await Manager(watch: watch, criteria: reportCollections).start()
            try DeviceError.checkCancellation()
        } onCancel: { [watch] in
            watch.finish(DeviceError.cancelled, discarding: true)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DeviceError { fileprivate static func check(_ status: Int32) throws(Self) { try require(status == kIOReturnSuccess, .ioKit(status)) } }

extension IOHIDDevice {
    fileprivate var callbackID: UInt64 { UInt64(UInt(bitPattern: ObjectIdentifier(self))) }

    fileprivate subscript<Value>(key: String) -> Value? { IOHIDDeviceGetProperty(self, key as CFString) as? Value }

    fileprivate subscript<Value: FixedWidthInteger>(key: String) -> Value? { RegistryEntry.integer(IOHIDDeviceGetProperty(self, key as CFString)) }

    fileprivate var usages: (primary: HIDUsage?, reported: [HIDUsage]) {
        func usage(page: Any?, value: Any?) -> HIDUsage? {
            let number: UInt16? = RegistryEntry.integer(value)
            return RegistryEntry.integer(page).flatMap { value == nil || number != nil ? HIDUsage(page: $0, usage: number) : nil }
        }
        let primary = usage(page: IOHIDDeviceGetProperty(self, kIOHIDPrimaryUsagePageKey as CFString), value: IOHIDDeviceGetProperty(self, kIOHIDPrimaryUsageKey as CFString))
        let pairs: [[String: Any]] = self[kIOHIDDeviceUsagePairsKey] ?? []
        return (primary, pairs.compactMap { pair in usage(page: pair[kIOHIDDeviceUsagePageKey], value: pair[kIOHIDDeviceUsageKey]) })
    }

    fileprivate func descriptor(of service: RegistryEntry.Device) -> HIDConnection.Descriptor {
        let (primary, usages) = self.usages
        return HIDConnection.Descriptor(
            bytes: self[kIOHIDReportDescriptorKey] ?? Data(), usages: usages, primaryUsage: primary, service: service, property: { IOHIDDeviceGetProperty(self, $0 as CFString) })
    }
}

extension HIDDeviceLocalizationCode {
    init?(country: UInt8) {
        let codes: [Self] = [
            .unsupported, .arabic, .belgium, .canada, .canadaFrench, .czechia, .denmark, .finland, .france, .germany, .greece, .hebrew, .hungary, .unitedStatesISO, .italy, .japan, .korea,
            .latinAmerica, .netherlands, .norway, .persian, .poland, .portugal, .russia, .slovakia, .spain, .sweden, .switzerlandFrench, .switzerlandGerman, .switzerland, .chineseZhuyin,
            .turkeyQWERTY, .unitedKingdom, .unitedStates, .yugoslavia, .turkeyStandard
        ]
        switch codes.dropFirst(Int(country)).first {
        case let code?: self = code
        case nil: return nil
        }
    }
}
