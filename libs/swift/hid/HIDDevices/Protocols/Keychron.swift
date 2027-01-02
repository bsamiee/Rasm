private import Algorithms
internal import CoreHID
private import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct Keychron: HIDConnection.Peripheral {
    public enum Layout: Sendable {
        case classic
        case m3HighRate
        case m5Battery
        case m6Battery
        case unidentified
    }

    public enum Component: UInt8, Sendable {
        case mouse = 0
        case receiver = 0xAA
    }

    public enum Field: HIDConnection.Setting {
        case pollingRate
        case preset
        case sensor
        case debounce
        case button(UInt8)
    }

    public enum PollingRate: UInt16, CaseIterable, Sendable {
        case hz125 = 125
        case hz500 = 500
        case hz1000 = 1000

        fileprivate var code: UInt8 { UInt8(clamping: Self.allCases.prefix { $0 != self }.count) }

        fileprivate init?(code: UInt8) {
            switch Self.allCases.dropFirst(Int(code)).first {
            case let rate?: self = rate
            case nil: return nil
            }
        }
    }

    fileprivate enum Channel: UInt8 {
        case command = 0x51
        case page = 0x52
        case notice = 0x54
        case query = 0xB3
        case values = 0xB4
        case setting = 0xB5
        case selection = 0xB6

        var id: HIDReportID? { HIDReportID(rawValue: rawValue) }

        var frame: (type: HIDReportType, length: Int) {
            switch self {
            case .command: (.feature, 21)
            case .page: (.feature, 65)
            case .query: (.output, 64)
            case .setting: (.output, 21)
            case .notice: (.input, 3)
            case .values: (.input, 2)
            case .selection: (.input, 1)
            }
        }

        func length(in descriptor: HIDConnection.Descriptor) -> Int? {
            let (type, length) = frame
            return descriptor.wireLength(type, id: id).flatMap { declared in (type == .input ? declared >= length : declared == length) ? declared : nil }
        }

        func request(_ payload: [UInt8]) -> HIDReport { HIDReport(frame.type, id: id, length: frame.length, payload: payload) }
    }

    public struct Rate: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let report: HIDReport
        let selector: Int

        public var selections: [UInt8] { Array(report.bytes(3..<6)) }
        public var value: PollingRate? { PollingRate(code: report[selector] >> 4 & 7) }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await Keychron(transaction.connection, layout: .classic).rate(transaction) }
    }

    public struct Battery: Sendable {
        public let target: HIDConnection.Target
        public let report: HIDReport
        public let isLinked: Bool?
        public let rawPercentage: UInt8
        public let percentage: UInt8?
        public let isCharging: Bool?
    }

    public struct Mouse: Sendable {
        public let vendorID: UInt16
        public let productID: UInt16
        public let target: HIDConnection.Target?
        public let isLinked: Bool
        public let report: HIDReport
    }

    public struct Sensor: Equatable, Sendable {
        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let liftHeight: UInt8?
            public let usesRippleControl: Bool?
            public let usesAngleCorrection: Bool?
            public let usesMotionSync: Bool?
            public let reversesScroll: Bool?
        }

        public let liftHeight: UInt8
        public let usesRippleControl: Bool
        public let usesAngleCorrection: Bool
        public let usesMotionSync: Bool
        public let reversesScroll: Bool

        fileprivate var encoded: [UInt8] { [liftHeight, usesRippleControl ? 1 : 2, usesAngleCorrection ? 1 : 2, usesMotionSync ? 1 : 2, 0, reversesScroll ? 2 : 1] }
    }

    public struct Presets: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let report: HIDReport
        let selector: Int?

        fileprivate var layout: Layout { selector == nil ? .m3HighRate : .classic }
        fileprivate var table: Data { report.wireBytes.dropFirst(6).prefix(10) }

        public var profile: UInt8? { selector.map { _ in report[2] } }
        public var stage: UInt8 { selector.map { report[$0] & 0x0F } ?? report[4] }
        public var selections: [UInt8] { selector.map { _ in Array(report.bytes(3..<6)) } ?? [stage] }
        public var count: UInt8 { selector.map { _ in report[16] } ?? UInt8(table.count / 2) }
        public var values: [UInt16] { table.chunks(ofCount: 2).map { $0.bytes.load(fromByteOffset: 0, as: UInt16.self, .littleEndian) } }
        public var flags: UInt8? { selector.map { _ in report[17] } }
        public var debounce: UInt8? { selector.map { _ in report[18] } }
        public var enabledFlags: [UInt8]? { layout == .classic ? nil : Array(report.bytes(31..<37)) }

        public var sensor: Sensor? {
            flags.map { flags in
                func isSet(_ bit: UInt8) -> Bool { flags & bit != 0 }
                return Sensor(liftHeight: isSet(1) ? 1 : 2, usesRippleControl: isSet(4), usesAngleCorrection: isSet(8), usesMotionSync: isSet(16), reversesScroll: isSet(64))
            }
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await Keychron(transaction.connection, layout: layout).presets(transaction) }
    }

    public struct Button: HIDConnection.Observation {
        public enum Action: Equatable, Sendable {
            case factory
            case mouse(buttons: UInt8, vertical: Int8, horizontal: Int8)
            case keyboard(modifiers: UInt8, key: UInt8)
            case consumer(UInt8)
            case macro
            case dpi(UInt8)
            case lighting(UInt8)
            case shortcut(page: UInt8, payload: Data)
            case disabled
            case unknown(type: UInt8, payload: Data)

            fileprivate init(type: UInt8, data: Data) {
                self =
                    switch type {
                    case 0: .factory
                    case 1: .mouse(buttons: data[0], vertical: Int8(bitPattern: data[1]), horizontal: Int8(bitPattern: data[2]))
                    case 2: .keyboard(modifiers: data[0], key: data[1])
                    case 3: .consumer(data[0])
                    case 4: .macro
                    case 5: .dpi(data[0])
                    case 6: .lighting(data[0])
                    case 8: .shortcut(page: data[0], payload: Data(data.dropFirst()))
                    case 9: .disabled
                    default: .unknown(type: type, payload: data)
                    }
            }

            fileprivate func encoded() throws(DeviceError) -> [UInt8] {
                let bytes: [UInt8] =
                    switch self {
                    case .factory: [0]
                    case .mouse(let buttons, let vertical, let horizontal): [1, buttons, UInt8(bitPattern: vertical), UInt8(bitPattern: horizontal)]
                    case .keyboard(let modifiers, let key): [2, modifiers, key]
                    case .consumer(let usage): [3, usage]
                    case .dpi(let code) where (1...3).contains(code): [5, code]
                    case .lighting(let code): [6, code]
                    case .shortcut(let page, let value) where [7, 12].contains(page) && (1...5).contains(value.count): [8, page] + Array(value)
                    case .disabled: [9]
                    case .macro, .dpi, .shortcut, .unknown: throw .unsupportedReport
                    }
                return bytes.padded(to: 10)
            }
        }

        public let target: HIDConnection.Target
        public let index: UInt8
        public let profile: UInt8
        public let types: HIDReport
        public let detail: HIDReport?

        public var action: Action { Action(type: types[2 + Int(index)], data: detail?.bytes(5..<11) ?? Data()) }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await Keychron(transaction.connection, layout: .classic).button(index, transaction) }
    }

    struct Session: HIDConnection.Session {
        private let layouts: [Layout]
        fileprivate let isReceiver: Bool
        private let notice: Int?
        private let values: Int?
        private let selection: Int?
        private var link: (target: HIDConnection.Target, productID: UInt16)?

        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            let (layouts, isReceiver): ([Layout], Bool) =
                switch descriptor.productID {
                case let product? where mice.contains(product): ([.classic], false)
                case 0xD030, 0xD031: ([.classic], true)
                case 0xD050: ([.m3HighRate], false)
                case 0xD048: ([.m5Battery], false)
                case 0xD049: ([.m6Battery], false)
                case 0xD028: ([.m3HighRate, .m5Battery, .m6Battery], true)
                case 0xD038, 0xD043: ([.unidentified], true)
                default: ([], false)
                }
            return descriptor.vendorID == UInt32(vendorID) && !layouts.isEmpty
                ? Self(
                    layouts: layouts, isReceiver: isReceiver, notice: isReceiver ? Channel.notice.length(in: descriptor) : nil, values: Channel.values.length(in: descriptor),
                    selection: Channel.selection.length(in: descriptor)) : nil
        }

        fileprivate func layout(_ requested: Layout?, in descriptor: HIDConnection.Descriptor) -> Layout? {
            let isHighRate = descriptor.supports(highRate) && Channel.query.length(in: descriptor) != nil
            let isClassic = descriptor.supports(classic) && Channel.command.length(in: descriptor) != nil && Channel.page.length(in: descriptor) != nil
            let choice = requested ?? (layouts.count == 1 ? layouts.first : nil)
            func supports(_ layout: Layout) -> Bool {
                switch layout {
                case .classic: isClassic && isReceiver == (notice != nil)
                case .m3HighRate: isHighRate && values ?? 0 >= 37
                case .m5Battery, .m6Battery: isHighRate && values ?? 0 >= 21 && descriptor.usbInterfaceNumber == 4
                case .unidentified: descriptor.supports(highRate)
                }
            }
            return choice.flatMap { layouts.contains($0) && supports($0) ? $0 : nil }
        }

        var targets: Set<HIDConnection.Target> { link.map { [$0.target] } ?? [] }
        func accepts(_ target: HIDConnection.Target) -> Bool { link?.target == target }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            func input(_ use: HIDConnection.Expectation.Use, _ channel: Channel, _ length: Int?, _ fields: [UInt8?] = []) -> [HIDConnection.Expectation] {
                length.map { [.init(use: use, alternatives: [.init(fields: fields, id: channel.id, length: $0, offset: 1)])] } ?? []
            }
            let channel = request.id.flatMap { Channel(rawValue: $0.rawValue) }.flatMap { $0.frame.type == request.type ? $0 : nil }
            let (code, isWhole) = (request[ifPresent: 1], channel.map { request.wireBytes.count == $0.frame.length } == true)
            let isClassic = layouts == [.classic] && isReceiver == (notice != nil)
            let isHighRate = !layouts.contains(.classic) && !layouts.contains(.unidentified)
            func read(relayed: Bool) -> [HIDConnection.Expectation]? {
                let control = HIDConnection.Expectation(use: .get(after: .zero), alternatives: [.init(fields: [code], id: request.id, length: request.wireBytes.count, offset: 1)])
                let response = relayed ? input(.wait, .notice, notice, [0xE4, 1]) : []
                return isClassic ? [control] + input(.observe(.interrupt), .notice, notice, [0xE4, 0]) + response : nil
            }
            return switch (channel, code, isWhole) {
            case (.command?, .some(0x03...0x04), true), (.command?, .some(0x06...0x07), true): read(relayed: false)
            case (.page?, .some(0x61...0x62), true), (.page?, 0x67, true), (.command?, 0x12, true): read(relayed: true)
            case (.command?, .some(0x22...0x23), true), (.command?, .some(0x27...0x28), true), (.command?, .some(0x40...0x43), true), (.page?, 0x52, true):
                isClassic ? input(.wait, .notice, notice, [0xE4, 0]) : nil
            case (.command?, 0x0B, false) where request.wireBytes.count == 64: isClassic ? input(.wait, .notice, notice, [0xE4, 0]) : nil
            case (.query?, 0x06, true) where isHighRate && values != nil: input(.wait, .values, values, [code])
            case (.setting?, 0x40, true) where isHighRate: input(.observe(.interrupt), .selection, selection)
            default: nil
            }
        }

        private static func identity(_ report: HIDReport) -> (vendor: UInt16, product: UInt16) { (report.word(at: 3, .littleEndian), report.word(at: 5, .littleEndian)) }
        private static func linked(_ report: HIDReport) -> Bool { report[10] & 8 != 0 }

        fileprivate mutating func mouse(_ pairing: HIDReport, status: HIDReport, at endpoint: HIDConnection.Target) -> Mouse {
            let (vendor, product) = Self.identity(pairing)
            let linked = Self.linked(status)
            link = linked && vendor == vendorID && mice.contains(UInt32(product)) ? link ?? (HIDConnection.Target(endpoint: endpoint.connectionID), product) : nil
            return Mouse(vendorID: vendor, productID: product, target: link?.target, isLinked: linked, report: pairing)
        }

        mutating func receive(_ report: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification {
            func answers(_ query: HIDReport) -> Bool { report.type == query.type && report.id == query.id && report.wireBytes.count == query.wireBytes.count && report[1] == query[1] }
            switch link {
            case let current? where answers(pairing) && Self.identity(report) != (vendorID, current.productID) || answers(linkStatus) && !Self.linked(report):
                link = nil
                return .init(target: endpoint, expired: [current.target])
            default: return .init(target: endpoint)
            }
        }
    }

    private static let vendorID: UInt16 = 0x3434
    private static let mice: Set<UInt32> = [0xD032, 0xD033, 0xD035, 0xD036, 0xD03B, 0xD03D, 0xD03E, 0xD03F, 0xD044]
    private static let pairing = Channel.command.request([0x03])
    private static let linkStatus = Channel.command.request([0x06])

    public let target: HIDConnection.Target
    public let layout: Layout
    public let productID: UInt32
    public let isReceiver: Bool
    let connection: HIDConnection

    private static let classic = HIDUsage.barcodeScanner(.barcodeBadgeReader)
    private static let highRate = HIDUsage(page: 0xFF0A, usage: nil)
    public static let collections: [HIDDiscovery.ReportCollection] = [classic, highRate].map { .init(vendorID: UInt32(vendorID), usage: $0) }

    fileprivate var selector: Int { isReceiver ? 4 : 3 }

    fileprivate func rate(_ transaction: HIDConnection.Transaction) async throws(DeviceError) -> Rate {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        return Rate(target: target, report: try await transaction.query(Channel.command.request([0x07])), selector: selector)
    }

    fileprivate func presets(_ transaction: HIDConnection.Transaction) async throws(DeviceError) -> Presets {
        switch layout {
        case .classic:
            let subject = try await linkedMouse(transaction).target
            return Presets(target: subject, report: try await transaction.query(Channel.page.request([0x67])), selector: selector)
        case .m3HighRate:
            let report = try await transaction.query(Channel.query.request([0x06]))
            try DeviceError.require(report[2] == 0, .refused(report))
            return Presets(target: target, report: report, selector: nil)
        case .m5Battery, .m6Battery, .unidentified: throw .unsupportedRoute
        }
    }

    fileprivate func button(_ index: UInt8, _ transaction: HIDConnection.Transaction) async throws(DeviceError) -> Button {
        let mouse = try await linkedMouse(transaction)
        try DeviceError.require(Self.supports(button: index, on: mouse.productID), .unsupportedReport)
        let profile = try await transaction.query(Channel.page.request([0x67]))[2]
        let types = try await transaction.query(Channel.page.request([0x61]))
        let type = types[2 + Int(index)]
        let detail = [0, 4].contains(type) ? nil : try await transaction.query(Channel.page.request([0x62, index]))
        let isMatched = detail.map { $0[4] == type } ?? true
        try DeviceError.require(isMatched, .unexpectedReply(detail ?? types))
        return Button(target: mouse.target, index: index, profile: profile, types: types, detail: detail)
    }

    private func status(_ transaction: HIDConnection.Transaction) async throws(DeviceError) -> (mouse: Mouse, report: HIDReport) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let pairing = isReceiver ? try await transaction.query(Self.pairing) : nil
        let report = try await transaction.query(Self.linkStatus)
        let mouse = try pairing.map { pairing throws(DeviceError) in try transaction.session(Session.self) { $0.mouse(pairing, status: report, at: target) } }
        return (mouse ?? Mouse(vendorID: Self.vendorID, productID: UInt16(productID), target: target, isLinked: true, report: report), report)
    }

    private func linkedMouse(_ transaction: HIDConnection.Transaction) async throws(DeviceError) -> (target: HIDConnection.Target, productID: UInt16) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let mouse = isReceiver ? try await status(transaction).mouse : nil
        return try mouse.map { mouse throws(DeviceError) in (try DeviceError.require(mouse.target, or: .staleTarget), mouse.productID) } ?? (target, UInt16(productID))
    }

    private static func supports(button index: UInt8, on product: UInt16) -> Bool {
        switch (product, index) {
        case (_, 0...4), (_, 13...14), (0xD032, 7), (0xD033, 7), (0xD044, 7), (0xD035, 5...6), (0xD03F, 8...11): true
        default: false
        }
    }

    private func verify(_ component: Component, _ transaction: HIDConnection.Transaction) async throws(DeviceError) {
        switch component {
        case .mouse: _ = try await linkedMouse(transaction)
        case .receiver: try DeviceError.require(layout == .classic && isReceiver, .unsupportedRoute)
        }
    }
}

extension Keychron {

    // --- [STATUS]

    public func connectedMouse(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Mouse {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await status(transaction).mouse }
    }

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in
            switch layout {
            case .m5Battery, .m6Battery:
                let report = try await transaction.query(Channel.query.request([0x06]))
                return Battery(target: target, report: report, isLinked: nil, rawPercentage: report[20], percentage: report[20] <= 100 ? report[20] : nil, isCharging: nil)
            case .classic:
                let (mouse, report) = try await status(transaction)
                let (level, isAttributed) = (report[11], mouse.target != nil)
                return Battery(
                    target: mouse.target ?? target, report: report, isLinked: isReceiver ? mouse.isLinked : nil, rawPercentage: level, percentage: isAttributed && level <= 100 ? level : nil,
                    isCharging: isAttributed ? report[12] != 0 : nil)
            case .m3HighRate, .unidentified: throw .unsupportedRoute
            }
        }
    }

    public func firmware(of component: Component, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> String {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in
            try await verify(component, transaction)
            let report = try await transaction.query(Channel.command.request([0x04, component.rawValue]))
            let (count, text) = (Int(report[2]), report.wireBytes.dropFirst(3))
            return try DeviceError.require(text.count >= count ? String(bytes: text.prefix(count), encoding: .ascii) : nil, or: .malformed(report.wireBytes, offset: 2))
        }
    }

    // --- [SETTINGS]

    public func pollingRate(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Rate {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await rate(transaction) }
    }

    public func setPollingRate(_ rate: PollingRate, expecting expected: Rate, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Rate, PollingRate> {
        try await connection.edit(rate, of: target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let table = PollingRate.allCases.flatMap { rate in rate.rawValue.bytes(.littleEndian) }
            try DeviceError.require(live.selections == expected.selections, .conflict)
            return live.value == rate ? [] : [.report(Channel.command.request([0x41] + Array(repeating: rate.code, count: 3) + table), fields: [Field.pollingRate])]
        }
    }

    public func presets(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Presets {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await presets(transaction) }
    }

    public func selectPreset(_ stage: UInt8, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, UInt8> {
        try DeviceError.require(expected.layout == layout, .unsupportedRoute)
        return try await connection.edit(stage, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let table = live.table
            let isSame = live.selections == expected.selections && live.count == expected.count && live.enabledFlags == expected.enabledFlags && table == expected.table
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            try DeviceError.require(Int(live.count) * 2 <= table.count && max(stage, live.stage) < live.count, .unsupportedReport)
            try DeviceError.require(isSame, .conflict)
            let payload = [0x40] + Array(repeating: stage, count: 3) + Array(table.prefix(Int(live.count) * 2)) + [live.count]
            return stage == live.stage ? [] : [.report((layout == .classic ? Channel.command : .setting).request(payload), fields: [Field.preset])]
        }
    }

    public func setSensor(_ change: Sensor.Change, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, Sensor.Change> {
        try DeviceError.require(expected.sensor != nil, .unsupportedRoute)
        return try await connection.edit(change, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let sensor = try DeviceError.require(live.sensor, or: .unsupportedReport)
            func merged<Value: Equatable>(_ requested: Value?, _ field: KeyPath<Sensor, Value>) throws(DeviceError) -> Value {
                try live.difference(requested, expecting: expected) { $0.sensor?[keyPath: field] } ?? sensor[keyPath: field]
            }
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            let next = Sensor(
                liftHeight: try merged(change.liftHeight, \.liftHeight), usesRippleControl: try merged(change.usesRippleControl, \.usesRippleControl),
                usesAngleCorrection: try merged(change.usesAngleCorrection, \.usesAngleCorrection), usesMotionSync: try merged(change.usesMotionSync, \.usesMotionSync),
                reversesScroll: try merged(change.reversesScroll, \.reversesScroll))
            try DeviceError.require((1...2).contains(next.liftHeight), .unsupportedReport)
            return next == sensor ? [] : [.report(Channel.command.request([0x42] + next.encoded), fields: [Field.sensor])]
        }
    }

    public func setDebounce(_ milliseconds: UInt8, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, UInt8> {
        try DeviceError.require(layout == .classic && milliseconds <= 20, .unsupportedReport)
        return try await connection.edit(milliseconds, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            return try live.difference(milliseconds, expecting: expected) { $0.debounce }.map { [.report(Channel.command.request([0x43, $0]), fields: [Field.debounce])] } ?? []
        }
    }

    // --- [BUTTONS]

    public func button(at index: UInt8, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Button {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await button(index, transaction) }
    }

    public func setButton(_ action: Button.Action, expecting expected: Button, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Button, Button.Action> {
        let request = try Channel.page.request([0x52, expected.index, 0] + action.encoded())
        return try await connection.edit(action, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            return try live.difference(action, expecting: expected) { $0.action } == nil ? [] : [.report(request, fields: [Field.button(expected.index)])]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Keychron {
    public init(_ connection: HIDConnection, layout requested: Layout? = nil) throws(DeviceError) {
        let (target, session, descriptor) = try connection.recognized(Session.self)
        let (layout, product) = (try DeviceError.require(session.layout(requested, in: descriptor), or: .unsupportedRoute), try DeviceError.require(descriptor.productID, or: .unsupportedRoute))
        self.init(target: target, layout: layout, productID: product, isReceiver: session.isReceiver, connection: connection)
    }
}
