private import Algorithms
private import Concurrency
private import CoreFoundation
public import CoreHID
private import DequeModule
private import Dispatch
private import Encoding
internal import Foundation
private import Host
private import IOKit
private import IOKit.hid
private import MemberwiseInit
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDDiscovery {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct ReportCollection: Hashable, Sendable {
        public let vendorID: UInt32
        public let productID: UInt32?
        public let usage: HIDUsage?
        public var responseDelay: Duration?

        fileprivate var predicate: [String: Any] {
            let values: [String: Any?] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID, kIOHIDDeviceUsagePageKey: usage?.page, kIOHIDDeviceUsageKey: usage?.usage]
            return values.compactMapValues(\.self)
        }

        fileprivate func narrowed(vendor: UInt32?, product: UInt32?, usages: [HIDUsage]) -> Self? {
            switch usage {
            case _ where vendorID != vendor || productID != nil && productID != product: nil
            case let usage?: usages.first(where: usage.matches).map { Self(vendorID: vendorID, productID: product, usage: $0, responseDelay: responseDelay) }
            case nil: Self(vendorID: vendorID, productID: product, responseDelay: responseDelay)
            }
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

    private struct Match: Sendable {
        let collection: ReportCollection
        let isProtected: Bool
        let service: RegistryEntry
        let id: UInt64

        init?(_ device: IOHIDDevice, among criteria: [ReportCollection]) {
            let (primary, reported) = device.usages
            let usages = Array(HIDUsage.declared(primary, reported))
            let collection = criteria.firstNonNil { criterion in criterion.narrowed(vendor: device[kIOHIDVendorIDKey], product: device[kIOHIDProductIDKey], usages: usages) }
            let service = RegistryEntry(retaining: IOHIDDeviceGetService(device))
            switch (collection, service, service?.id) {
            case (let collection?, let service?, let id?): (self.collection, self.service, self.id, isProtected) = (collection, service, id, usages.contains(where: \.isProtected))
            default: return nil
            }
        }
    }

    private actor Manager {
        private static let callbacks = CallbackRegistry<Manager>()

        private let queue = DispatchSerialQueue(label: String(reflecting: Manager.self))
        private let native = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        private let watch: Watch
        private let criteria: [ReportCollection]
        private var removals: [UInt64: @Sendable () -> Void] = [:]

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
            watch.install { self.queue.async { self.assumeIsolated { manager in IOHIDManagerCancel(manager.native) } } }
        }

        @unsafe private static func handler(_ context: UnsafeMutableRawPointer?, _ result: IOReturn) -> Manager? {
            let manager = unsafe callbacks[context]
            switch result {
            case kIOReturnSuccess: return manager
            default:
                manager?.watch.finish(.ioKit(result))
                return nil
            }
        }

        private nonisolated func matched(_ device: IOHIDDevice) {
            let (object, match) = (device.callbackID, Match(device, among: criteria))
            assumeIsolated { manager in manager.removals[object] = match.map { match in manager.present(match, object: object) } }
        }

        private func present(_ match: Match, object: UInt64) -> @Sendable () -> Void {
            let service = match.service
            watch.match(.reportCollection(match.collection), deviceID: match.id, object: object, isProtected: match.isProtected) { connection async throws(DeviceError) in
                defer { extendLifetime(self) }
                return try await Device().open(service, connection: connection)
            }
            return { [watch, id = match.id] in watch.remove(deviceID: id, object: object) }
        }

        private nonisolated func removed(_ object: UInt64) { assumeIsolated { manager in manager.removals.removeValue(forKey: object)?() } }
    }

    private actor Device {
        private final class Input: Sendable {
            private struct Frame: Sendable {
                let receipt: HIDConnection.BufferedReport
                let status: Int32
                let isInput: Bool
                let id: UInt32
                let count: Int?
                let time: UInt64
                let offset: Int
            }

            private struct Buffer: ~Copyable, Sendable {
                var bytes: [UInt8]
                let depth: Int
                var pending: RigidDeque<Frame>
                var offset = 0

                init(size: Int, depth: Int) {
                    self.depth = depth
                    pending = RigidDeque(capacity: depth + 1)
                    bytes = Array(repeating: 0, count: size * depth)
                }
            }

            private let connection: HIDConnection
            private let descriptor: HIDConnection.Descriptor
            private let size: Int
            private let buffer: Mutex<Buffer>
            private enum Signal: UInt8, CaseIterable {
                case lost = 1
                case removed = 2
            }

            private let pending = Atomic<UInt8>(0)
            private let signal: any DispatchSourceUserDataAdd

            init(_ connection: HIDConnection, descriptor: HIDConnection.Descriptor, size: Int, depth: Int, queue: DispatchSerialQueue) {
                (self.connection, self.descriptor, self.size) = (connection, descriptor, size)
                buffer = Mutex(Buffer(size: size, depth: depth))
                signal = DispatchSource.makeUserDataAddSource(queue: queue)
                signal.setEventHandler { [weak self] in self?.drain() }
                signal.activate()
            }

            @unsafe func register(on device: IOHIDDevice) -> UnsafeMutablePointer<UInt8>? {
                let context = unsafe Unmanaged.passUnretained(self).toOpaque()
                unsafe IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in unsafe Input.handler(context)?.remove() }, context)
                let reports: IOHIDReportWithTimeStampCallback = { context, status, _, type, id, bytes, count, time in
                    unsafe Input.handler(context)?.receive(status, type: type, id: id, bytes: bytes, count: count, time: time)
                }
                let address: UnsafeMutablePointer<UInt8>? = size == 0 ? nil : .allocate(capacity: size)
                unsafe address?.register(reports, on: device, count: size, context)
                return unsafe address
            }

            @unsafe private static func handler(_ context: UnsafeMutableRawPointer?) -> Input? { unsafe context.map { address in unsafe Unmanaged<Input>.fromOpaque(address).takeUnretainedValue() } }

            @unsafe private func receive(_ status: Int32, type: IOHIDReportType, id: UInt32, bytes: UnsafePointer<UInt8>, count: Int, time: UInt64) {
                buffer.withLockIfAvailable { storage in
                    switch storage.pending.count {
                    case _ where pending.load(ordering: .acquiring) & Signal.removed.rawValue != 0: return
                    case ...storage.depth:
                        let length = storage.pending.count == storage.depth ? nil : count
                        let frame = Frame(receipt: connection.bufferReport(at: .now), status: status, isInput: type == kIOHIDReportTypeInput, id: id, count: length, time: time, offset: storage.offset)
                        storage.pending.append(frame)
                        let valid = status == kIOReturnSuccess && frame.isInput && UInt8(exactly: id) != nil && length != nil && count > 0 && count <= size
                        storage.bytes.withUnsafeMutableBufferPointer { destination in unsafe destination.baseAddress?.advanced(by: frame.offset).update(from: bytes, count: valid ? count : 0) }
                        storage.offset = (frame.offset + size) % storage.bytes.count
                    default: return
                    }
                } ?? record(.lost)
                signal.add(data: 1)
            }

            private func remove() {
                record(.removed)
                signal.add(data: 1)
            }

            private func record(_ event: Signal) { _ = pending.bitwiseOr(event.rawValue, ordering: .releasing) }

            private func drain() {
                while let frame = buffer.withLock({ $0.pending.popFirst() }) {
                    connection.receive(timestamp: .ioKit(frame.time), receipt: connection.beginReceipt(frame.receipt)) { () throws(DeviceError) in
                        let report = try ReportCollection.report(
                            status: frame.status, type: frame.isInput ? .input : nil, rawID: frame.id, count: try DeviceError.require(frame.count, or: .inputLost), capacity: size,
                            descriptor: descriptor
                        ) { length in buffer.withLock { storage in Data(storage.bytes[frame.offset..<(frame.offset + length)]) } }
                        return (report, report.id)
                    }
                }
                let bits = pending.exchange(0, ordering: .acquiring)
                Signal.allCases.filter { bits & $0.rawValue != 0 }.forEach { event in
                    switch event {
                    case .lost: connection.stop(.inputLost)
                    case .removed: connection.removed()
                    }
                }
            }

            func finish() {
                signal.cancel()
                drain()
            }
        }

        @safe private final class Monitoring {
            private let device: IOHIDDevice
            private let address: UnsafeMutablePointer<UInt8>?
            let drained = Deferred<Void, Never>()

            init(_ device: IOHIDDevice, input: Input) {
                self.device = device
                unsafe address = input.register(on: device)
            }

            deinit { unsafe address?.deallocate() }

            func cancel() async {
                defer { extendLifetime(self) }
                IOHIDDeviceCancel(device)
                await drained.wait().get()
            }
        }

        private static let queueLimit = 131_072

        private let queue = DispatchSerialQueue(label: String(reflecting: Device.self))
        private let input = DispatchSerialQueue(label: String(reflecting: Input.self))
        private var device: IOHIDDevice?
        private var monitoring: Monitoring?

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        func open(_ service: RegistryEntry, connection: HIDConnection) throws(DeviceError) -> HIDConnection.Client {
            let native = try DeviceError.require(service.withObject { IOHIDDeviceCreate(kCFAllocatorDefault, $0) }, or: .openFailed)
            try connection.confirm()
            let options = IOOptionBits(kIOHIDOptionsTypeNone)
            switch IOHIDDeviceOpen(native, options) {
            case kIOReturnSuccess: device = native
            case kIOReturnExclusiveAccess:
                let status = IOHIDDeviceClose(native, options)
                throw DeviceError.ioKit(kIOReturnExclusiveAccess).adding([status == kIOReturnSuccess ? nil : .ioKit(status)])
            case let status: throw .ioKit(status)
            }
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
            let depth = Swift.min(capacity ?? 0, Self.queueLimit / Swift.max(native[kIOHIDReportBufferEntrySizeKey] ?? 0, size, 1))
            let holdsDepth = size == 0 || depth <= (native[kIOHIDMaxReportBufferCountKey] ?? 0)
            try DeviceError.require(holdsDepth || IOHIDDeviceSetProperty(native, kIOHIDMaxReportBufferCountKey as CFString, depth as CFNumber), .inputLost)
            let entries = Swift.max(1, depth, native[kIOHIDMaxReportBufferCountKey] ?? 0)
            let slots = Swift.min(entries, Swift.max(1, Self.queueLimit / Swift.max(size, 1)))
            try DeviceError.require(size <= Int.max / (slots + 1), .unsupportedReport)
            let active = Input(connection, descriptor: descriptor, size: size, depth: slots, queue: input)
            let current = Monitoring(native, input: active)
            IOHIDDeviceSetDispatchQueue(native, input)
            IOHIDDeviceSetCancelHandler(native) { [drained = current.drained] in
                active.finish()
                drained.resolve()
            }
            monitoring = current
            IOHIDDeviceActivate(native)
        }

        private func send(_ report: HIDReport, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) {
            let (native, type) = (try DeviceError.require(device, or: .closed), try DeviceError.require(report.type.controlType, or: .unsupportedRoute))
            try report.wireBytes.span.withUnsafeBufferPointer { bytes throws(DeviceError) in
                let address = try unsafe DeviceError.require(bytes.baseAddress, or: .unsupportedReport)
                _ = try admit()
                try DeviceError.check(unsafe IOHIDDeviceSetReport(native, type, CFIndex(report.id?.rawValue ?? 0), address, bytes.count))
            }
        }

        private func report(_ type: HIDReportType, id: HIDReportID?, declared: Int, admit: @Sendable () throws(DeviceError) -> Duration) throws(DeviceError) -> Data {
            let (native, kind) = (try DeviceError.require(device, or: .closed), try DeviceError.require(type.controlType, or: .unsupportedRoute))
            let size: Int = Swift.max(native[type == .feature ? kIOHIDMaxFeatureReportSizeKey : kIOHIDMaxOutputReportSizeKey] ?? 0, declared)
            var (data, count) = (Data(count: size), size)
            var span = data.mutableSpan
            try span.withUnsafeMutableBufferPointer { bytes throws(DeviceError) in
                let address = try unsafe DeviceError.require(bytes.baseAddress, or: .unsupportedReport)
                _ = try admit()
                try DeviceError.check(unsafe IOHIDDeviceGetReport(native, kind, CFIndex(id?.rawValue ?? 0), address, &count))
            }
            try DeviceError.require((0...size).contains(count), .inputLost)
            data.count = count
            return data
        }

        private func close() async throws(DeviceError) {
            let native = try DeviceError.require(device.take(), or: .closed)
            await monitoring.take()?.cancel()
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
            watch.finish(.cancelled, discarding: true)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UnsafeMutablePointer<UInt8> {
    @unsafe fileprivate func register(_ callback: IOHIDReportWithTimeStampCallback, on device: IOHIDDevice, count: Int, _ context: UnsafeMutableRawPointer) {
        unsafe IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, self, count, callback, context)
    }
}

extension DeviceError { fileprivate static func check(_ status: Int32) throws(Self) { try require(status == kIOReturnSuccess, .ioKit(status)) } }

extension IOHIDDevice {
    fileprivate var callbackID: UInt64 { UInt64(UInt(bitPattern: ObjectIdentifier(self))) }

    fileprivate subscript<Value>(key: String) -> Value? { IOHIDDeviceGetProperty(self, key as CFString) as? Value }

    fileprivate subscript<Value: FixedWidthInteger>(key: String) -> Value? { RegistryEntry.integer(IOHIDDeviceGetProperty(self, key as CFString)) }

    fileprivate var usages: (primary: HIDUsage?, reported: [HIDUsage]) {
        let primary = HIDUsage(page: IOHIDDeviceGetProperty(self, kIOHIDPrimaryUsagePageKey as CFString), value: IOHIDDeviceGetProperty(self, kIOHIDPrimaryUsageKey as CFString))
        return (primary, HIDUsage.declared(IOHIDDeviceGetProperty(self, kIOHIDDeviceUsagePairsKey as CFString)))
    }

    fileprivate func descriptor(of service: RegistryEntry) -> HIDConnection.Descriptor {
        let (primary, usages) = self.usages
        return HIDConnection.Descriptor(
            bytes: self[kIOHIDReportDescriptorKey] ?? Data(), .init(usages: usages, primaryUsage: primary), service: service, property: { IOHIDDeviceGetProperty(self, $0 as CFString) })
    }
}

extension HIDDeviceLocalizationCode {
    private static let countries: [Self] = [
        .unsupported, .arabic, .belgium, .canada, .canadaFrench, .czechia, .denmark, .finland, .france, .germany, .greece, .hebrew, .hungary, .unitedStatesISO, .italy, .japan, .korea, .latinAmerica,
        .netherlands, .norway, .persian, .poland, .portugal, .russia, .slovakia, .spain, .sweden, .switzerlandFrench, .switzerlandGerman, .switzerland, .chineseZhuyin, .turkeyQWERTY, .unitedKingdom,
        .unitedStates, .yugoslavia, .turkeyStandard
    ]

    init?(country: UInt8) {
        switch Self.countries.dropFirst(Int(country)).first {
        case let code?: self = code
        case nil: return nil
        }
    }
}
