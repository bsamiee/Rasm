private import Concurrency
private import CoreFoundation
public import CoreHID
private import Dispatch
private import Encoding
internal import Foundation
private import IOKit
private import IOKit.hid
private import IOKit.usb
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDDiscovery {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct ReportCollection: Hashable, Sendable {
        enum USBNode: Sendable {
            case interface(id: UInt64, number: UInt8?)
            case device
            case service(parents: [Self]?)

            var interfaceNumber: UInt8? {
                switch interfaces {
                case let found? where found.count == 1: found.values.first.flatMap { $0 }
                default: nil
                }
            }

            private var interfaces: [UInt64: UInt8?]? {
                switch self {
                case .interface(let id, let number): [id: number]
                case .device: [:]
                case .service(let parents):
                    parents?.reduce(Optional<[UInt64: UInt8?]>.some([:])) { found, parent in
                        found.flatMap { found in parent.interfaces.map { found.merging($0) { left, right in left == right ? left : nil } } }
                    }
                }
            }
        }

        public let vendorID: UInt32
        public let productID: UInt32?
        public let usage: HIDUsage?

        fileprivate var predicate: [String: Any] {
            let values: [String: Any?] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID, kIOHIDDeviceUsagePageKey: usage?.page, kIOHIDDeviceUsageKey: usage?.usage]
            return values.compactMapValues(\.self)
        }

        fileprivate func matched(_ device: IOHIDDevice) -> Self? {
            let (vendor, product): (UInt32?, UInt32?) = (device[kIOHIDVendorIDKey], device[kIOHIDProductIDKey])
            let found = usage.map { usage in device.usages.first { $0.page == usage.page && (usage.usage == nil || $0.usage == usage.usage) } }
            let isMatch = vendor == vendorID && (productID == nil || productID == product) && found != .some(nil)
            return isMatch ? Self(vendorID: vendorID, productID: product, usage: found ?? nil) : nil
        }

        static func report(status: Int32, type: HIDReportType?, rawID: UInt32, count: Int, capacity: Int, descriptor: HIDConnection.Descriptor, copy: (Int) -> Data) throws(DeviceError) -> HIDReport {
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
        private var devices: [UInt64: Service]? = [:]

        private final class Service: Sendable {
            let object: io_service_t
            let id: UInt64

            init?(_ object: io_service_t) {
                switch RegistryEntry(object).id {
                case let id? where IOObjectRetain(object) == KERN_SUCCESS: (self.object, self.id) = (object, id)
                default: return nil
                }
            }

            deinit { _ = IOObjectRelease(object) }
        }

        init(watch: Watch, criteria: [ReportCollection]) { (self.watch, self.criteria) = (watch, criteria) }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        func start() {
            let registration = Self.callbacks.register(self)
            IOHIDManagerSetDeviceMatchingMultiple(native, criteria.map(\.predicate) as CFArray)
            unsafe IOHIDManagerRegisterDeviceMatchingCallback(native, { context, _, _, device in unsafe Manager.callbacks[context]?.matched(device) }, registration.context)
            unsafe IOHIDManagerRegisterDeviceRemovalCallback(native, { context, _, _, device in unsafe Manager.callbacks[context]?.removed(device) }, registration.context)
            IOHIDManagerSetDispatchQueue(native, queue)
            IOHIDManagerSetCancelHandler(native) { registration.cancel() }
            IOHIDManagerActivate(native)
        }

        func cancel() {
            devices = nil
            IOHIDManagerCancel(native)
        }

        private nonisolated func matched(_ device: IOHIDDevice) {
            let object = UInt64(UInt(bitPattern: ObjectIdentifier(device)))
            let collection = criteria.lazy.compactMap { $0.matched(device) }.first
            let service = IOHIDDeviceGetService(device)
            assumeIsolated { $0.match(collection, service: service, object: object) }
        }

        private nonisolated func removed(_ device: IOHIDDevice) {
            let object = UInt64(UInt(bitPattern: ObjectIdentifier(device)))
            assumeIsolated { $0.remove(object) }
        }

        private func match(_ collection: ReportCollection?, service: io_service_t, object: UInt64) {
            switch (collection, Service(service)) {
            case (let collection?, let matched?) where devices != nil:
                devices?[object] = matched
                watch.match(.reportCollection(collection), deviceID: matched.id, object: object) { [self, matched] connection async throws(DeviceError) in
                    defer { extendLifetime(self) }
                    return try await Device().open(matched.object, connection: connection)
                }
            default: devices?[object] = nil
            }
        }

        private func remove(_ object: UInt64) {
            switch devices?.removeValue(forKey: object) {
            case let known?: watch.remove(deviceID: known.id, object: object)
            case nil: ()
            }
        }

    }

    @safe private actor Device {
        private struct Input: Sendable {
            let connection: HIDConnection
            let descriptor: HIDConnection.Descriptor
            let capacity: Int

            func receive(_ status: Int32, type: IOHIDReportType, id: UInt32, count: Int, time: UInt64, copy: (Int) -> Data) {
                connection.receive(timestamp: .ioKit(time), timebase: HIDConnection.Event.Timestamp.timebase) { () throws(DeviceError) in
                    let report = try ReportCollection.report(
                        status: status, type: type == kIOHIDReportTypeInput ? .input : nil, rawID: id, count: count, capacity: capacity, descriptor: descriptor, copy: copy)
                    return (report, report.id)
                }
            }
        }

        @safe private struct Monitoring {
            let registration: CallbackRegistry<Input>.Registration
            let buffer: UnsafeMutablePointer<UInt8>?
            let drained = Deferred<Void, Never>()
        }

        private static let callbacks = CallbackRegistry<Input>()

        private let queue = DispatchSerialQueue(label: String(reflecting: Device.self))
        private let input = DispatchSerialQueue(label: "\(String(reflecting: Device.self)).input")
        private var device: IOHIDDevice?
        private var monitoring: Monitoring?

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        func open(_ service: io_service_t, connection: HIDConnection) throws(DeviceError) -> HIDConnection.Client {
            let native = try DeviceError.require(IOHIDDeviceCreate(kCFAllocatorDefault, service), or: .openFailed)
            try connection.confirm()
            try DeviceError.check(IOHIDDeviceOpen(native, 0))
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
            let declared = descriptor.inputIDs.compactMap { descriptor.wireLength(.input, id: $0) }.max() ?? 0
            let size: Int = declared == 0 ? 0 : Swift.max(native[kIOHIDMaxInputReportSizeKey] ?? 0, declared)
            let (entry, current): (Int, Int) = (native[kIOHIDReportBufferEntrySizeKey] ?? size, native[kIOHIDMaxReportBufferCountKey] ?? 0)
            try admit()
            let registration = Self.callbacks.register(Input(connection: connection, descriptor: descriptor, capacity: size))
            let active = unsafe Monitoring(registration: registration, buffer: size > 0 ? .allocate(capacity: size) : nil)
            monitoring = active
            switch capacity.flatMap({ size > 0 ? Swift.min($0, 131_072 / Swift.max(entry, size)) : nil }) {
            case let depth? where depth > current: IOHIDDeviceSetProperty(native, kIOHIDMaxReportBufferCountKey as CFString, NSNumber(value: depth))
            default: ()
            }
            unsafe IOHIDDeviceRegisterRemovalCallback(native, { context, _, _ in unsafe Device.callbacks[context]?.connection.removed() }, registration.context)
            switch unsafe active.buffer {
            case let buffer?:
                unsafe IOHIDDeviceRegisterInputReportWithTimeStampCallback(
                    native, buffer, size,
                    { context, status, _, type, id, bytes, count, time in
                        unsafe Device.callbacks[context]?.receive(status, type: type, id: id, count: count, time: time) { length in unsafe Data(bytes: bytes, count: length) }
                    }, registration.context)
            case nil: ()
            }
            IOHIDDeviceSetDispatchQueue(native, input)
            IOHIDDeviceSetCancelHandler(native) { [drained = active.drained] in drained.resolve() }
            IOHIDDeviceActivate(native)
        }

        private func send(_ report: HIDReport, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) {
            let (native, type) = (try DeviceError.require(device, or: .closed), try DeviceError.require(report.type.native, or: .unsupportedRoute))
            let bytes = Array(report.wireBytes)
            _ = try admit()
            try DeviceError.check(unsafe IOHIDDeviceSetReport(native, type, CFIndex(report.id?.rawValue ?? 0), bytes, bytes.count))
        }

        private func report(_ type: HIDReportType, id: HIDReportID?, declared: Int, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) -> Data {
            let (native, kind) = (try DeviceError.require(device, or: .closed), try DeviceError.require(type.native, or: .unsupportedRoute))
            let size: Int = Swift.max(native[type == .feature ? kIOHIDMaxFeatureReportSizeKey : kIOHIDMaxOutputReportSizeKey] ?? 0, declared)
            var (bytes, count) = ([UInt8](repeating: 0, count: size), size)
            _ = try admit()
            try DeviceError.check(unsafe IOHIDDeviceGetReport(native, kind, CFIndex(id?.rawValue ?? 0), &bytes, &count))
            try DeviceError.require((0...size).contains(count), .inputLost)
            return Data(bytes.prefix(count))
        }

        private func close() async throws(DeviceError) {
            let native = try DeviceError.require(device.take(), or: .closed)
            let active = monitoring.take()
            defer {
                active?.registration.cancel()
                unsafe active?.buffer?.deallocate()
            }
            switch active {
            case let active?:
                IOHIDDeviceCancel(native)
                _ = await active.drained.wait()
            case nil: ()
            }
            try DeviceError.check(IOHIDDeviceClose(native, 0))
        }
    }

    public convenience init(reportCollections: [ReportCollection]) async throws(DeviceError) {
        try DeviceError.require(!reportCollections.isEmpty && reportCollections.allSatisfy { $0.productID != nil || $0.usage != nil }, .unsupportedReport)
        self.init()
        let manager = Manager(watch: watch, criteria: reportCollections)
        await manager.start()
        watch.install { Task { await manager.cancel() } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DeviceError { fileprivate static func check(_ status: Int32) throws(Self) { try require(status == kIOReturnSuccess, .ioKit(status)) } }

extension HIDReportType {
    fileprivate var native: IOHIDReportType? {
        switch self {
        case .output: kIOHIDReportTypeOutput
        case .feature: kIOHIDReportTypeFeature
        default: nil
        }
    }
}

extension IOHIDDevice {
    fileprivate subscript<Value>(key: String) -> Value? { IOHIDDeviceGetProperty(self, key as CFString) as? Value }

    fileprivate subscript<Value: FixedWidthInteger>(key: String) -> Value? { RegistryEntry.integer(IOHIDDeviceGetProperty(self, key as CFString)) }

    fileprivate var primaryUsage: HIDUsage? { self[kIOHIDPrimaryUsagePageKey].map { (page: UInt16) in HIDUsage(page: page, usage: self[kIOHIDPrimaryUsageKey]) } }

    fileprivate var usages: [HIDUsage] {
        let pairs: [[String: Any]] = self[kIOHIDDeviceUsagePairsKey] ?? []
        return ([primaryUsage] + pairs.map { pair in RegistryEntry.integer(pair[kIOHIDDeviceUsagePageKey]).map { HIDUsage(page: $0, usage: RegistryEntry.integer(pair[kIOHIDDeviceUsageKey])) } })
            .compactMap(\.self)
    }

    fileprivate func descriptor(of service: io_service_t) -> HIDConnection.Descriptor {
        let transport = self[kIOHIDTransportKey].map(HIDDeviceTransport.init(property:))
        return HIDConnection.Descriptor(
            bytes: self[kIOHIDReportDescriptorKey] ?? Data(), vendorID: self[kIOHIDVendorIDKey], productID: self[kIOHIDProductIDKey], usages: usages,
            usbInterfaceNumber: transport == .usb ? RegistryEntry(service).usbInterfaceNumber : nil, standardType: self[kIOHIDStandardTypeKey], keyboardLayoutValue: self[kIOHIDKeyboardLayoutValueKey],
            primaryUsage: primaryUsage, transport: transport, versionNumber: self[kIOHIDVersionNumberKey], locationID: self[kIOHIDLocationIDKey], isBuiltIn: self[kIOHIDBuiltInKey],
            localizationCode: self[kIOHIDCountryCodeKey].flatMap(HIDDeviceLocalizationCode.init(country:)), product: self[kIOHIDProductKey], manufacturer: self[kIOHIDManufacturerKey],
            modelNumber: self[kIOHIDModelNumberKey], serialNumber: self[kIOHIDSerialNumberKey], uniqueID: self[kIOHIDUniqueIDKey])
    }
}

extension RegistryEntry {
    fileprivate var usbInterfaceNumber: UInt8? {
        switch property(kUSBHostMatchingPropertyInterfaceNumber) {
        case let stated?: RegistryEntry.integer(stated)
        case nil: usbNode.interfaceNumber
        }
    }

    private var usbNode: HIDDiscovery.ReportCollection.USBNode {
        switch (conforms(to: kIOUSBHostInterfaceClassName), conforms(to: kIOUSBHostDeviceClassName)) {
        case (true, _): id.map { .interface(id: $0, number: RegistryEntry.integer(property(kUSBHostMatchingPropertyInterfaceNumber))) } ?? .service(parents: nil)
        case (false, true): .device
        case (false, false): .service(parents: parents { parent in parent.usbNode })
        }
    }
}

extension HIDDeviceTransport {
    fileprivate init(property: String) {
        self =
            switch property {
            case kIOHIDTransportUSBValue: .usb
            case kIOHIDTransportBluetoothValue: .bluetooth
            case kIOHIDTransportBluetoothLowEnergyValue: .bluetoothLowEnergy
            case kIOHIDTransportBTAACPValue: .bluetoothAACP
            case kIOHIDTransportAIDBValue: .aid
            case kIOHIDTransportI2CValue: .i2c
            case kIOHIDTransportSPIValue: .spi
            case kIOHIDTransportSerialValue: .serial
            case kIOHIDTransportIAPValue: .iap
            case kIOHIDTransportAirPlayValue: .airPlay
            case kIOHIDTransportSPUValue: .spu
            case kIOHIDTransportFIFOValue: .fifo
            case kIOHIDTransportInductiveInBandValue: .inductiveInBand
            case kIOHIDTransportVirtualValue: .virtual
            default: .unknown(property)
            }
    }
}

extension HIDDeviceLocalizationCode {
    fileprivate init?(country: UInt8) {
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
