private import Algorithms
public import CoreHID
private import Encoding
public import Foundation
private import Host
internal import IOKit.hid
private import MemberwiseInit
private import Synchronization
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

        fileprivate func located(in descriptor: Descriptor, along path: [Descriptor.Collection]?) -> Self {
            func match(_ index: Int) -> (index: Int, position: Int?, usage: HIDUsage)? {
                let field = descriptor.fields[index]
                return place(in: field).flatMap { placement in
                    let samePath = path?.reversed().elementsEqual(descriptor.ancestors(of: field)) { parent, ancestor in (parent.type, parent.usage) == (ancestor.type, ancestor.usage) }
                    return samePath == true ? (index, placement.position, placement.usage) : nil
                }
            }
            var matches = descriptor.fieldIndices(type, id: reportID).lazy.compactMap(match).makeIterator()
            var located = self
            switch (matches.next(), matches.next()) {
            case (let match?, nil):
                let field = descriptor.fields[match.index]
                (located.fieldIndex, located.position, located.usage) = (match.index, match.position, match.usage)
                located.isRelative = isRelative ?? field.isRelative
                located.ancestry = descriptor.ancestry(of: field)
            default: located.ancestry = path ?? []
            }
            return located
        }

        private func place(in field: Descriptor.Field) -> (position: Int?, usage: HIDUsage)? {
            let size = Int(reportSize)
            let isWhole = field.size * field.count == size && field.logicalMinimum == logicalMinimum && field.logicalMaximum == logicalMaximum && field.holds(page: usage.page)
            let positions = field.positions(of: usage)
            return switch (field.isVariable, positions.first, usage.usage) {
            case _ where isRelative != nil && isRelative != field.isRelative: nil
            case (true, let position?, _) where positions.count == 1 && position.count == 1 && field.size == size: (position.lowerBound, usage)
            case (true, .some, _) where isWhole && field.usageCount == 1: (nil, usage)
            case (false, .some, _) where size == 1 && logicalMinimum == 0 && logicalMaximum == 1: (nil, usage)
            case (false, .some, _) where isWhole: (nil, usage)
            case (false, _, nil) where isWhole, (false, _, UInt16.max?) where isWhole: (nil, HIDUsage(page: usage.page, usage: nil))
            default: nil
            }
        }
    }

    @MemberwiseInit(.internal, optionalsDefaultNil: true) public struct Value: Equatable, Sendable {
        public let id: Element.ID
        public let bytes: Data
        public let timestamp: Event.Timestamp
        public let integerValue: Int128?
        public let logicalValue: Int128?
        public let physicalValue: Double?
    }

    public enum Update: Equatable, Sendable {
        case read([Element.ID], pollDevice: Bool)
        case write([Element.ID: Data])
    }

    public enum Outcome: Equatable, Sendable {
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
            let sources = Array(client.elements.uniqued())
            let paths = sources.map { Array(sequence(first: $0.parentCollection, next: \.parentCollection)) }
            let numbers = Dictionary(uniqueKeysWithValues: paths.joined().uniqued().enumerated().map { ($0.element, $0.offset) })
            elements = zip(sources, paths).map { source, path in
                let ancestry = Descriptor.Collection.path(path) { parent in numbers[parent].flatMap { id in parent.type.kind.map { (id, parent.usage, .known($0)) } } }
                return Element(
                    type: source.type, usage: source.usage, reportID: source.reportID, reportSize: source.reportSize, unit: source.unit, unitExponent: source.unitExponent,
                    logicalMinimum: source.logicalMinimum, logicalMaximum: source.logicalMaximum, physicalMinimum: source.physicalMinimum, physicalMaximum: source.physicalMaximum
                ).located(in: descriptor, along: ancestry)
            }
            let identifiers = elements.lazy.map(\.id)
            native = Dictionary(uniqueKeysWithValues: zip(identifiers, sources))
            ids = Dictionary(uniqueKeysWithValues: zip(sources, identifiers))
        }

        func resolve(_ ids: some Sequence<Element.ID>) throws(DeviceError) -> [HIDElement] { try ids.map { id throws(DeviceError) in try DeviceError.require(native[id], or: .staleTarget) } }

        func ordered(_ bytes: [Element.ID: Data]) throws(DeviceError) -> [(element: HIDElement, bytes: Data)] {
            let written = try elements.inDescriptorOrder.compactMap { element in bytes[element.id].map { (element.id, $0) } }.map { id, bytes throws(DeviceError) in
                (element: try DeviceError.require(native[id], or: .staleTarget), bytes: bytes)
            }
            try DeviceError.require(written.count == bytes.count, .staleTarget)
            return written
        }

        func values(_ sources: [HIDElement.Value]) throws(DeviceError) -> [Value] { try sources.map { source throws(DeviceError) in try DeviceError.require(value(source), or: .inputLost) } }

        func value(_ source: HIDElement.Value) -> Value? {
            ids[source.element].map { id in
                let (bytes, bits) = (source.bytes, Int(source.element.reportSize))
                func value<Integer: FixedWidthInteger>(as type: Integer.Type) -> Value {
                    Value(
                        id: id, bytes: bytes, timestamp: .coreHID(source.timestamp), integerValue: Int128(exactly: source.integerValue(asTypeTruncatingIfNeeded: type)),
                        logicalValue: source.logicalValue(asTypeTruncatingIfNeeded: type).flatMap { Int128(exactly: $0) },
                        physicalValue: source.physicalValue(fromTypeTruncatingIfNeeded: type, as: Double.self))
                }
                let fits = (1...Int128.bitWidth).contains(bits) && bytes.count == (bits - 1) / UInt8.bitWidth + 1
                return switch (fits, source.element.logicalMinimum) {
                case (false, _): Value(id: id, bytes: bytes, timestamp: .coreHID(source.timestamp))
                case (true, let minimum?) where minimum < 0: value(as: Int128.self)
                case (true, _): value(as: UInt128.self)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [HIDConnection.Element] {
    var inDescriptorOrder: Self {
        indexed().sorted { first, second in
            (first.element.fieldIndex ?? .max, first.element.position ?? .max, first.index) < (second.element.fieldIndex ?? .max, second.element.position ?? .max, second.index)
        }.map(\.element)
    }
}

extension HIDConnection.Descriptor.Collection {
    fileprivate static func path<Node>(_ path: [Node], read: (Node) -> (id: Int, usage: HIDUsage?, type: OpenEnum<Kind>)?) -> [Self]? {
        let nodes = path.reversed().compactMap(read)
        return nodes.count == path.count
            ? nodes.indices.map { index in Self(id: nodes[index].id, parent: index > 0 ? nodes[index - 1].id : nil, usage: nodes[index].usage, type: nodes[index].type) } : nil
    }
}

extension HIDConnection.Descriptor {
    func elements(of device: IOHIDDevice) -> [HIDConnection.Element] {
        func usage(of element: IOHIDElement) -> HIDUsage? {
            let (page, usage) = (UInt16(exactly: IOHIDElementGetUsagePage(element)), IOHIDElementGetUsage(element))
            return page.flatMap { page in usage == .max ? HIDUsage(page: page, usage: nil) : UInt16(exactly: usage).map { HIDUsage(page: page, usage: $0) } }
        }
        return (IOHIDDeviceCopyMatchingElements(device, nil, .init(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []).compactMap { element in
            let type: HIDReportType? =
                switch IOHIDElementGetType(element) {
                case kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_Button, kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_ScanCodes: .input
                case kIOHIDElementTypeOutput: .output
                case kIOHIDElementTypeFeature: .feature
                default: nil
                }
            let parents = IOHIDElementGetParent(element).map { Array(sequence(first: $0) { IOHIDElementGetParent($0) }) } ?? []
            let ancestry = Collection.path(parents) { parent in
                UInt8(exactly: IOHIDElementGetCollectionType(parent).rawValue).map { (Int(IOHIDElementGetCookie(parent)), usage(of: parent), OpenEnum(rawValue: $0)) }
            }
            let (size, overflow) = IOHIDElementGetReportSize(element).multipliedReportingOverflow(by: IOHIDElementIsArray(element) ? IOHIDElementGetReportCount(element) : 1)
            return switch (type, usage(of: element), UInt8(exactly: IOHIDElementGetReportID(element))) {
            case (let type?, let usage?, let id?) where !overflow:
                HIDConnection.Element(
                    type: type, usage: usage, reportID: HIDReportID(rawValue: id), reportSize: size, unit: IOHIDElementGetUnit(element),
                    unitExponent: Int8(hidExponent: IOHIDElementGetUnitExponent(element)), logicalMinimum: Int64(IOHIDElementGetLogicalMin(element)),
                    logicalMaximum: Int64(IOHIDElementGetLogicalMax(element)), physicalMinimum: Int64(IOHIDElementGetPhysicalMin(element)), physicalMaximum: Int64(IOHIDElementGetPhysicalMax(element)),
                    isRelative: IOHIDElementIsRelative(element), cookie: IOHIDElementGetCookie(element)
                ).located(in: self, along: ancestry)
            default: nil
            }
        }
    }
}

extension HIDElementCollection.CollectionType {
    fileprivate var kind: HIDConnection.Descriptor.Collection.Kind? {
        switch self {
        case .physical: .physical
        case .application: .application
        case .logical: .logical
        case .report: .report
        case .namedArray: .namedArray
        case .usageSwitch: .usageSwitch
        case .usageModifier: .usageModifier
        @unknown default: nil
        }
    }
}

extension HIDDeviceClient {
    func opened(for connection: HIDConnection) -> HIDConnection.Client {
        let reader = Mutex<Task<Void, Never>?>(nil)
        let (description, index, operations) = generation()
        return HIDConnection.Client(
            descriptor: description, elements: index.elements, transport: operations, seize: { admit async throws(DeviceError) in try await self.seize(admit) },
            monitor: { selection, admit async throws(DeviceError) in
                let task = try await self.monitor(connection, selection: selection, index: index, admit: admit)
                reader.withLock { $0 = task }
            },
            close: { () async throws(DeviceError) in
                let task = reader.withLock { $0.take() }
                task?.cancel()
                await task?.value
            })
    }

    private func generation() -> (HIDConnection.Descriptor, HIDConnection.Index, HIDConnection.Transport) {
        let description = HIDConnection.Descriptor(
            bytes: descriptor,
            .init(
                vendorID: vendorID, productID: productID, usages: deviceUsages, primaryUsage: primaryUsage, transport: transport, versionNumber: versionNumber, locationID: locationID,
                isBuiltIn: isBuiltIn, localizationCode: localizationCode, product: product, manufacturer: manufacturer, modelNumber: modelNumber, serialNumber: serialNumber, uniqueID: uniqueID),
            registryID: deviceReference.deviceID, service: RegistryEntry(matching: deviceReference.deviceID, conformingTo: kIOHIDDeviceKey), property: { self[$0]?.unsafeObject })
        let index = HIDConnection.Index(self, description)
        let operations = HIDConnection.Transport(send: send, report: report) { step, admit async throws(DeviceError) in try await self.update(step, index: index, admit: admit) }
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
        func outcome<Value, Failure: Error>(_ result: Result<Value, Failure>?, writing: Bool, success: (Value) -> HIDConnection.Outcome) -> HIDConnection.Outcome {
            switch result {
            case .success(let value)?: return success(value)
            case .failure(let error)?:
                let failure = DeviceError(classifying: error)
                return writing && failure.isUnresolved ? .uncertain(failure) : .failed(failure)
            case nil: return .missing
            }
        }
        switch step {
        case .read(let ids, let poll):
            let request = RequestElementUpdate(elements: try index.resolve(ids), pollDevice: poll)
            return try await outcome(updateElements([request], timeout: admit())[request], writing: false) { values in
                let readings = values.lazy.compactMap(index.value).keyed(by: \.id)
                return .values(ids.map { readings[$0] })
            }
        case .write(let bytes):
            let now = SuspendingClock.now
            let values = try index.ordered(bytes).map { element, bytes in HIDElement.Value(element: element, fromBytes: bytes, timestamp: now) }
            let request = ProvideElementUpdate(values: values)
            return try await outcome(updateElements([request], timeout: admit())[request], writing: true) { _ in .written }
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
                    try Task.checkCancellation()
                    switch notice {
                    case .inputReport(let id, let data, let timestamp): connection.receive(bytes: data, id: id, timestamp: .coreHID(timestamp))
                    case .elementUpdates(let values): connection.receive { [current] () throws(DeviceError) in try current.values(values) }
                    case .deviceSeized: connection.seized()
                    case .deviceUnseized:
                        let (descriptor, refreshed, transport) = generation()
                        current = refreshed
                        connection.unseized(descriptor: descriptor, elements: refreshed.elements, transport: transport)
                    case .deviceRemoved: return connection.removed()
                    @unknown default: return connection.stop(.inputLost)
                    }
                }
                try Task.checkCancellation()
                connection.stop(.inputLost)
            } catch is CancellationError where Task.isCancelled { return } catch { connection.stop(DeviceError(classifying: error)) }
        }
    }
}
