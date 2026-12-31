private import Algorithms
private import Concurrency
public import CoreHID
private import Encoding
public import Foundation
internal import IOKit.hid
private import IOKit.usb
private import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    @MemberwiseInit(.internal, optionalsDefaultNil: true) public struct Element: Identifiable, Sendable {
        @Init(default: Tagged<Element, UUID>(UUID())) public let id: Tagged<Element, UUID>
        public let type: HIDReportType
        public internal(set) var usage: HIDUsage
        public let reportID: HIDReportID?
        public let reportSize: UInt32
        public let unit: UInt32?
        public let unitExponent: Int8?
        public let logicalMinimum: Int64?
        public let logicalMaximum: Int64?
        public let physicalMinimum: Int64?
        public let physicalMaximum: Int64?
        public internal(set) var fieldIndex: Int?
        public internal(set) var position: Int?
        public internal(set) var isRelative: Bool?
        @Init(default: []) public internal(set) var ancestry: [Descriptor.Collection]
        public let cookie: UInt32?

        fileprivate func located(in descriptor: Descriptor) -> Self {
            let matches = descriptor.fields.indices.compactMap { index in place(in: descriptor.fields[index], of: descriptor).map { (index: index, position: $0.position, usage: $0.usage) } }
            let match = matches.count == 1 ? matches.first : nil
            let field = match.map { descriptor.fields[$0.index] }
            var located = self
            located.usage = match?.usage ?? usage
            (located.fieldIndex, located.position) = (match?.index, match?.position)
            located.isRelative = isRelative ?? field?.isRelative
            located.ancestry = field.map(descriptor.ancestry) ?? ancestry
            return located
        }

        private func place(in field: Descriptor.Field, of descriptor: Descriptor) -> (position: Int?, usage: HIDUsage)? {
            let size = Int(reportSize)
            let isReported = !field.isConstant && field.type == type && field.reportID == reportID
            let isNested = isReported && descriptor.ancestry(of: field).elementsEqual(ancestry) { declared, held in declared.type == held.type && declared.usage == held.usage }
            let isWhole = field.holds(page: usage.page) && field.size * field.count == size && field.logicalMinimum == logicalMinimum && field.logicalMaximum == logicalMaximum
            return switch (isNested, field.isVariable, field.positions(of: usage), usage.usage) {
            case (false, _, _, _): nil
            case (true, true, let position?, _) where position.first == position.last && field.size == size: (position.first, usage)
            case (true, false, .some, _) where size == 1 && logicalMinimum == 0 && logicalMaximum == 1: (nil, usage)
            case (true, false, _, nil) where isWhole, (true, false, _, UInt16.max?) where isWhole: (nil, HIDUsage(page: usage.page, usage: nil))
            case (true, false, .some, _) where isWhole: (nil, usage)
            default: nil
            }
        }
    }

    @MemberwiseInit(.internal, optionalsDefaultNil: true) public struct Value: Sendable {
        public let id: Element.ID
        public let bytes: Data
        public let timestamp: Event.Timestamp
        public let integerValue: Int128?
        public let logicalValue: Int128?
        public let physicalValue: Double?
    }

    public enum Update: Sendable {
        case read([Element.ID], pollDevice: Bool)
        case write([Element.ID: Data])
    }

    public enum Outcome: Sendable {
        case values([Value?])
        case written
        case missing
        case failed(DeviceError)
        case uncertain(DeviceError)
        case skipped(DeviceError)
    }

    fileprivate struct Index: Sendable {
        let elements: [Element]
        let native: [Element.ID: HIDElement]
        let ids: [HIDElement: Element.ID]

        init(_ client: isolated HIDDeviceClient, _ descriptor: Descriptor) {
            let sources = client.elements
            let paths = sources.map { Array(sequence(first: $0.parentCollection, next: \.parentCollection)) }
            let numbers = Dictionary(uniqueKeysWithValues: paths.joined().uniqued().enumerated().map { number, collection in (collection, number) })
            elements = zip(sources, paths).map { source, path in
                let record = Element(
                    type: source.type, usage: source.usage, reportID: source.reportID, reportSize: source.reportSize, unit: source.unit, unitExponent: source.unitExponent,
                    logicalMinimum: source.logicalMinimum, logicalMaximum: source.logicalMaximum, physicalMinimum: source.physicalMinimum, physicalMaximum: source.physicalMaximum,
                    ancestry: Descriptor.Collection.path(path.reversed().map { (numbers[$0] ?? 0, $0.usage, $0.type.code) }))
                return record.located(in: descriptor)
            }
            native = Dictionary(uniqueKeysWithValues: zip(elements.map(\.id), sources))
            ids = Dictionary(zip(sources, elements.map(\.id)), uniquingKeysWith: { first, _ in first })
        }

        func resolve(_ ids: some Sequence<Element.ID>) throws(DeviceError) -> [HIDElement] { try ids.map { id throws(DeviceError) in try DeviceError.require(native[id], or: .staleTarget) } }

        func value(_ source: HIDElement.Value) -> Value? {
            ids[source.element].map { id in
                let (bytes, bits) = (source.bytes, Int(source.element.reportSize))
                func value<Integer: FixedWidthInteger>(as type: Integer.Type) -> Value {
                    Value(
                        id: id, bytes: bytes, timestamp: .coreHID(source.timestamp), integerValue: Int128(exactly: source.integerValue(asTypeTruncatingIfNeeded: type)),
                        logicalValue: source.logicalValue(asTypeTruncatingIfNeeded: type).flatMap { Int128(exactly: $0) },
                        physicalValue: source.physicalValue(fromTypeTruncatingIfNeeded: type, as: Double.self))
                }
                let fits = (1...Int128.bitWidth).contains(bits) && bytes.count == (bits + 7) / 8
                return fits ? (source.element.logicalMinimum ?? 0) < 0 ? value(as: Int128.self) : value(as: UInt128.self) : Value(id: id, bytes: bytes, timestamp: .coreHID(source.timestamp))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    func open(_ reference: HIDDeviceClient.DeviceReference) async throws(DeviceError) -> Client {
        try await DeviceError.require(HIDDeviceClient(deviceReference: reference), or: .openFailed).opened(for: self)
    }
}

extension HIDConnection.Descriptor.Collection {
    fileprivate static func path(_ nodes: [(id: Int, usage: HIDUsage?, type: UInt8)]) -> [Self] {
        nodes.indices.map { index in Self(id: nodes[index].id, parent: index > 0 ? nodes[index - 1].id : nil, usage: nodes[index].usage, type: nodes[index].type) }
    }
}

extension HIDConnection.Descriptor {
    func elements(of device: IOHIDDevice) -> [HIDConnection.Element] {
        func usage(of element: IOHIDElement) -> HIDUsage? {
            let (page, usage) = (UInt16(exactly: IOHIDElementGetUsagePage(element)), IOHIDElementGetUsage(element))
            return page.flatMap { page in usage == .max ? HIDUsage(page: page, usage: nil) : UInt16(exactly: usage).map { HIDUsage(page: page, usage: $0) } }
        }
        return (IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] ?? []).compactMap { element in
            let type: HIDReportType? =
                switch IOHIDElementGetType(element) {
                case kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_Button, kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_ScanCodes: .input
                case kIOHIDElementTypeOutput: .output
                case kIOHIDElementTypeFeature: .feature
                default: nil
                }
            let parents = IOHIDElementGetParent(element).map { Array(sequence(first: $0) { IOHIDElementGetParent($0) }) } ?? []
            let ancestry = Collection.path(parents.reversed().map { (Int(IOHIDElementGetCookie($0)), usage(of: $0), UInt8(truncatingIfNeeded: IOHIDElementGetCollectionType($0).rawValue)) })
            let (size, overflow) = IOHIDElementGetReportSize(element).multipliedReportingOverflow(by: IOHIDElementIsArray(element) ? IOHIDElementGetReportCount(element) : 1)
            return switch (type, usage(of: element), UInt8(exactly: IOHIDElementGetReportID(element))) {
            case (let type?, let usage?, let id?) where !overflow:
                HIDConnection.Element(
                    type: type, usage: usage, reportID: HIDReportID(rawValue: id), reportSize: size, unit: IOHIDElementGetUnit(element),
                    unitExponent: Int8(bitPattern: UInt8(truncatingIfNeeded: IOHIDElementGetUnitExponent(element) << 4)) >> 4, logicalMinimum: Int64(IOHIDElementGetLogicalMin(element)),
                    logicalMaximum: Int64(IOHIDElementGetLogicalMax(element)), physicalMinimum: Int64(IOHIDElementGetPhysicalMin(element)), physicalMaximum: Int64(IOHIDElementGetPhysicalMax(element)),
                    isRelative: IOHIDElementIsRelative(element), ancestry: ancestry, cookie: IOHIDElementGetCookie(element)
                ).located(in: self)
            default: nil
            }
        }
    }
}

extension HIDElementCollection.CollectionType {
    fileprivate var code: UInt8 {
        switch self {
        case .physical: 0
        case .application: 1
        case .logical: 2
        case .report: 3
        case .namedArray: 4
        case .usageSwitch: 5
        case .usageModifier: 6
        @unknown default: .max
        }
    }
}

extension HIDDeviceClient {
    fileprivate func opened(for connection: HIDConnection) -> HIDConnection.Client {
        let reader = Deferred<Task<Void, Never>, Never>()
        let (description, index, operations) = generation()
        return HIDConnection.Client(
            descriptor: description, elements: index.elements, transport: operations, seize: { admit async throws(DeviceError) in try await self.seize(admit) },
            monitor: { selection, admit async throws(DeviceError) in reader.resolve(try await self.monitor(connection, selection: selection, index: index, admit: admit)) },
            close: { () async throws(DeviceError) in
                let task = reader.result?.get()
                task?.cancel()
                await task?.value
            })
    }

    private func generation() -> (HIDConnection.Descriptor, HIDConnection.Index, HIDConnection.Transport) {
        let description = HIDConnection.Descriptor(
            bytes: descriptor, vendorID: vendorID, productID: productID, usages: deviceUsages,
            usbInterfaceNumber: transport == .usb ? RegistryEntry.integer(self[kUSBHostMatchingPropertyInterfaceNumber]?.unsafeObject) : nil,
            standardType: RegistryEntry.integer(self[kIOHIDStandardTypeKey]?.unsafeObject), keyboardLayoutValue: RegistryEntry.integer(self[kIOHIDKeyboardLayoutValueKey]?.unsafeObject),
            primaryUsage: primaryUsage, transport: transport, versionNumber: versionNumber, locationID: locationID, isBuiltIn: isBuiltIn, localizationCode: localizationCode, product: product,
            manufacturer: manufacturer, modelNumber: modelNumber, serialNumber: serialNumber, uniqueID: uniqueID)
        let index = HIDConnection.Index(self, description)
        let operations = HIDConnection.Transport(
            send: { report, admit async throws(DeviceError) in try await self.send(report, admit: admit) },
            report: { type, id, admit async throws(DeviceError) in try await self.report(type, id: id, admit: admit) },
            update: { step, admit async throws(DeviceError) in try await self.update(step, index: index, admit: admit) })
        return (description, index, operations)
    }

    private func seize(_ admit: @Sendable () throws(DeviceError) -> Void) throws(DeviceError) {
        try admit()
        try DeviceError.catching { try seizeDevice() }
    }

    private func send(_ report: HIDReport, admit: @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) {
        try await DeviceError.catching { try await dispatchSetReportRequest(type: report.type, id: report.id, data: report.wireBytes, timeout: admit()) }
    }

    private func report(_ type: HIDReportType, id: HIDReportID?, admit: @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Data {
        try await DeviceError.catching { try await dispatchGetReportRequest(type: type, id: id, timeout: admit()) }
    }

    private func update(_ step: HIDConnection.Update, index: HIDConnection.Index, admit: @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> HIDConnection.Outcome {
        switch step {
        case .read(let ids, let poll):
            let request = RequestElementUpdate(elements: try index.resolve(ids), pollDevice: poll)
            switch try await updateElements([request], timeout: admit())[request] {
            case .success(let values)?:
                let readings = Dictionary(values.compactMap(index.value).map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
                return .values(ids.map { readings[$0] })
            case .failure(let error)?: return .failed(DeviceError(classifying: error))
            case nil: return .missing
            }
        case .write(let bytes):
            let (ids, now) = (index.elements.map(\.id).filter { bytes[$0] != nil }, SuspendingClock.now)
            let values = try zip(index.resolve(ids), ids.compactMap { bytes[$0] }).map { element, bytes in HIDElement.Value(element: element, fromBytes: bytes, timestamp: now) }
            let request = ProvideElementUpdate(values: values)
            switch try await updateElements([request], timeout: admit())[request] {
            case .success?: return .written
            case .failure(let error)?:
                let failure = DeviceError(classifying: error)
                return failure.isUnresolved ? .uncertain(failure) : .failed(failure)
            case nil: return .missing
            }
        }
    }

    private func monitor(
        _ connection: HIDConnection, selection: HIDConnection.Selection?, index: HIDConnection.Index, admit: @Sendable () throws(DeviceError) -> Void
    ) throws(DeviceError) -> Task<Void, Never> {
        let selected = try index.resolve(selection?.elements ?? [])
        try admit()
        let notifications = monitorNotifications(reportIDsToMonitor: selection?.reportIDs ?? [], elementsToMonitor: selected)
        return Task {
            var (current, notices) = (index, notifications.makeAsyncIterator())
            do {
                while let notice = try await notices.next(isolation: self) {
                    switch notice {
                    case .inputReport(let id, let data, let timestamp): connection.receive(bytes: data, id: id, timestamp: .coreHID(timestamp))
                    case .elementUpdates(let values): connection.receive(values: values.compactMap(current.value))
                    case .deviceSeized: connection.seized()
                    case .deviceUnseized:
                        let (descriptor, refreshed, transport) = generation()
                        current = refreshed
                        connection.unseized(descriptor: descriptor, elements: refreshed.elements, transport: transport)
                    case .deviceRemoved: connection.removed()
                    @unknown default: connection.stop(.inputLost)
                    }
                }
                connection.stop(.inputLost)
            } catch { connection.stop(DeviceError(classifying: error)) }
        }
    }
}
