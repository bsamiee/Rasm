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

    public enum PollingRate: UInt8, CaseIterable, Sendable {
        case hz125
        case hz500
        case hz1000

        fileprivate var frequency: UInt16 {
            switch self {
            case .hz125: 125
            case .hz500: 500
            case .hz1000: 1000
            }
        }
    }

    public struct Rate: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let report: HIDReport
        let selector: Int

        public var selections: [UInt8] { Array(report.bytes(3..<6)) }
        public var value: PollingRate? { PollingRate(rawValue: report[selector] >> 4 & 7) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.connection.keychron(layout: .classic).rate(turn) }
    }

    public struct Battery: Sendable {
        public let target: HIDConnection.Target
        public let report: HIDReport
        public let linked: Bool?
        public let rawPercentage: UInt8
        public let percentage: UInt8?
        public let charging: Bool?
    }

    public struct Mouse: Sendable {
        public let vendorID: UInt16
        public let productID: UInt16
        public let target: HIDConnection.Target?
        public let linked: Bool
        public let report: HIDReport
    }

    public struct Sensor: Equatable, Sendable {
        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let liftHeight: UInt8?
            public let ripple: Bool?
            public let angleCorrection: Bool?
            public let motionSync: Bool?
            public let reversedScroll: Bool?
        }

        public let liftHeight: UInt8
        public let ripple: Bool
        public let angleCorrection: Bool
        public let motionSync: Bool
        public let reversedScroll: Bool

        fileprivate var encoded: [UInt8] { [liftHeight, ripple ? 1 : 2, angleCorrection ? 1 : 2, motionSync ? 1 : 2, 0, reversedScroll ? 2 : 1] }
    }

    public struct Presets: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let report: HIDReport
        let selector: Int?

        fileprivate var layout: Layout { selector == nil ? .m3HighRate : .classic }
        fileprivate var table: Data { report.wireBytes.dropFirst(6).prefix(10) }

        public var profile: UInt8? { layout == .classic ? report[2] : nil }
        public var stage: UInt8 { selector.map { report[$0] & 0x0F } ?? report[4] }
        public var selections: [UInt8] { layout == .classic ? Array(report.bytes(3..<6)) : [stage] }
        public var count: UInt8 { layout == .classic ? report[16] : UInt8(table.count / 2) }
        public var values: [UInt16] { table.chunks(ofCount: 2).map { $0.bytes.load(fromByteOffset: 0, as: UInt16.self, .littleEndian) } }
        public var flags: UInt8? { layout == .classic ? report[17] : nil }
        public var debounce: UInt8? { layout == .classic ? report[18] : nil }
        public var enabledFlags: [UInt8]? { layout == .classic ? nil : Array(report.bytes(31..<37)) }

        public var sensor: Sensor? {
            flags.map { flags in
                func isSet(_ bit: UInt8) -> Bool { flags & bit != 0 }
                return Sensor(liftHeight: isSet(1) ? 1 : 2, ripple: isSet(4), angleCorrection: isSet(8), motionSync: isSet(16), reversedScroll: isSet(64))
            }
        }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.connection.keychron(layout: layout).presets(turn) }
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

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.connection.keychron(layout: .classic).button(index, turn) }
    }

    struct Session: HIDConnection.Session {
        private let layouts: [Layout]
        fileprivate let isReceiver: Bool
        private let notice: Int?
        private let values: Int?
        private let selection: Int?
        private var link: (target: HIDConnection.Target, productID: UInt16)?

        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            func length(_ id: UInt8, atLeast minimum: Int = 1) -> Int? { descriptor.wireLength(.input, id: HIDReportID(rawValue: id)).flatMap { $0 >= minimum ? $0 : nil } }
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
                ? Self(layouts: layouts, isReceiver: isReceiver, notice: isReceiver ? length(0x54, atLeast: 3) : nil, values: length(0xB4, atLeast: 2), selection: length(0xB6)) : nil
        }

        fileprivate func layout(_ requested: Layout?, in descriptor: HIDConnection.Descriptor) -> Layout? {
            func holds(_ type: HIDReportType, _ id: UInt8, _ length: Int) -> Bool { descriptor.wireLength(type, id: HIDReportID(rawValue: id)) == length }
            let isHighRate = descriptor.supports(highRate) && holds(.output, 0xB3, 64)
            let choice = requested ?? (layouts.count == 1 ? layouts.first : nil)
            return layouts.first { layout in
                switch layout {
                case _ where layout != choice: false
                case .classic: descriptor.supports(classic) && holds(.feature, 0x51, 21) && holds(.feature, 0x52, 65) && isReceiver == (notice != nil)
                case .m3HighRate: isHighRate && values ?? 0 >= 37
                case .m5Battery, .m6Battery: isHighRate && values ?? 0 >= 21 && descriptor.usbInterfaceNumber == 4
                case .unidentified: descriptor.supports(highRate)
                }
            }
        }

        var targets: Set<HIDConnection.Target> { link.map { [$0.target] } ?? [] }
        func accepts(_ target: HIDConnection.Target) -> Bool { link?.target == target }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            func input(_ use: HIDConnection.Expectation.Use, _ id: UInt8, _ length: Int?, _ fields: [UInt8?] = []) -> [HIDConnection.Expectation] {
                length.map { [.init(use: use, alternatives: [.fields(fields, id: id, length: $0, offset: 1)])] } ?? []
            }
            let (code, id) = (request[ifPresent: 1], request.id?.rawValue)
            let isClassic = layouts == [.classic] && isReceiver == (notice != nil)
            let isHighRate = !layouts.contains(.classic) && !layouts.contains(.unidentified)
            func read(relayed: Bool) -> [HIDConnection.Expectation]? {
                let control = HIDConnection.Expectation(use: .get(after: .zero), alternatives: [.fields([code], id: id, length: request.wireBytes.count, offset: 1)])
                let response = relayed ? input(.wait, 0x54, notice, [0xE4, 1]) : []
                return isClassic ? [control] + input(.observe(.interrupt), 0x54, notice, [0xE4, 0]) + response : nil
            }
            return switch (request.type, id, code, request.wireBytes.count) {
            case (.feature, 0x51, .some(0x03...0x04), 21), (.feature, 0x51, .some(0x06...0x07), 21): read(relayed: false)
            case (.feature, 0x52, .some(0x61...0x62), 65), (.feature, 0x52, 0x67, 65), (.feature, 0x51, 0x12, 21): read(relayed: true)
            case (.feature, 0x51, .some(0x22...0x23), 21), (.feature, 0x51, .some(0x27...0x28), 21), (.feature, 0x51, .some(0x40...0x43), 21), (.feature, 0x52, 0x52, 65), (.feature, 0x51, 0x0B, 64):
                isClassic ? input(.wait, 0x54, notice, [0xE4, 0]) : nil
            case (.output, 0xB3, 0x06, 64) where isHighRate && values != nil: input(.wait, 0xB4, values, [code])
            case (.output, 0xB5, 0x40, 21) where isHighRate: input(.observe(.interrupt), 0xB6, selection)
            default: nil
            }
        }

        private static func identity(_ report: HIDReport) -> (vendor: UInt16, product: UInt16) { (report.word(at: 3, .littleEndian), report.word(at: 5, .littleEndian)) }
        private static func linked(_ report: HIDReport) -> Bool { report[10] & 8 != 0 }

        fileprivate mutating func mouse(_ pairing: HIDReport, status: HIDReport, at endpoint: HIDConnection.Target) -> Mouse {
            let (vendor, product) = Self.identity(pairing)
            let linked = Self.linked(status)
            link = linked && vendor == vendorID && mice.contains(UInt32(product)) ? link ?? (HIDConnection.Target(endpoint: endpoint.connectionID), product) : nil
            return Mouse(vendorID: vendor, productID: product, target: link?.target, linked: linked, report: pairing)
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
    private static let pairing = request(0x51, [0x03])
    private static let linkStatus = request(0x51, [0x06])

    public let target: HIDConnection.Target
    public let layout: Layout
    public let productID: UInt32
    public let receiver: Bool
    let connection: HIDConnection

    private static let classic = HIDUsage(page: 0x008C, usage: 1)
    private static let highRate = HIDUsage(page: 0xFF0A, usage: nil)
    public static let collections: [HIDDiscovery.ReportCollection] = [classic, highRate].map { .init(vendorID: UInt32(vendorID), usage: $0) }

    fileprivate var selector: Int { receiver ? 4 : 3 }

    fileprivate func rate(_ turn: HIDConnection.Turn) async throws(DeviceError) -> Rate {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        return Rate(target: target, report: try await turn.query(Self.request(0x51, [0x07])), selector: selector)
    }

    fileprivate func presets(_ turn: HIDConnection.Turn) async throws(DeviceError) -> Presets {
        switch layout {
        case .classic:
            let subject = try await linkedMouse(turn).target
            return Presets(target: subject, report: try await turn.query(Self.request(0x52, [0x67])), selector: selector)
        case .m3HighRate:
            let report = try await turn.query(Self.request(0xB3, [0x06]))
            try DeviceError.require(report[2] == 0, .refused(report))
            return Presets(target: target, report: report, selector: nil)
        case .m5Battery, .m6Battery, .unidentified: throw .unsupportedRoute
        }
    }

    fileprivate func button(_ index: UInt8, _ turn: HIDConnection.Turn) async throws(DeviceError) -> Button {
        let mouse = try await linkedMouse(turn)
        try DeviceError.require(Self.supports(button: index, on: mouse.productID), .unsupportedReport)
        let profile = try await turn.query(Self.request(0x52, [0x67]))[2]
        let types = try await turn.query(Self.request(0x52, [0x61]))
        let type = types[2 + Int(index)]
        let detail = [0, 4].contains(type) ? nil : try await turn.query(Self.request(0x52, [0x62, index]))
        let isMatched = detail.map { $0[4] == type } ?? true
        try DeviceError.require(isMatched, .unexpectedReply(detail ?? types))
        return Button(target: mouse.target, index: index, profile: profile, types: types, detail: detail)
    }

    private func status(_ turn: HIDConnection.Turn) async throws(DeviceError) -> (mouse: Mouse, report: HIDReport) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let pairing = receiver ? try await turn.query(Self.pairing) : nil
        let report = try await turn.query(Self.linkStatus)
        let mouse = try pairing.map { pairing throws(DeviceError) in try turn.session(Session.self) { $0.mouse(pairing, status: report, at: target) } }
        return (mouse ?? Mouse(vendorID: Self.vendorID, productID: UInt16(productID), target: target, linked: true, report: report), report)
    }

    private func linkedMouse(_ turn: HIDConnection.Turn) async throws(DeviceError) -> (target: HIDConnection.Target, productID: UInt16) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let mouse = receiver ? try await status(turn).mouse : nil
        return try mouse.map { mouse throws(DeviceError) in (try DeviceError.require(mouse.target, or: .staleTarget), mouse.productID) } ?? (target, UInt16(productID))
    }

    private static func supports(button index: UInt8, on product: UInt16) -> Bool {
        switch (product, index) {
        case (_, 0...4), (_, 13...14), (0xD032, 7), (0xD033, 7), (0xD044, 7), (0xD035, 5...6), (0xD03F, 8...11): true
        default: false
        }
    }

    private static func request(_ id: UInt8, _ payload: [UInt8]) -> HIDReport {
        let length =
            switch id {
            case 0x52: 65
            case 0xB3: 64
            default: 21
            }
        return HIDReport(id < 0x80 ? .feature : .output, id: id, length: length, payload: payload)
    }
}

extension Keychron {

    // --- [STATUS]

    public func connectedMouse(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Mouse {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await status(turn).mouse }
    }

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            switch layout {
            case .m5Battery, .m6Battery:
                let report = try await turn.query(Self.request(0xB3, [0x06]))
                return Battery(target: target, report: report, linked: nil, rawPercentage: report[20], percentage: report[20] <= 100 ? report[20] : nil, charging: nil)
            case .classic:
                let (mouse, report) = try await status(turn)
                let (level, isAttributed) = (report[11], mouse.target != nil)
                return Battery(
                    target: mouse.target ?? target, report: report, linked: receiver ? mouse.linked : nil, rawPercentage: level, percentage: isAttributed && level <= 100 ? level : nil,
                    charging: isAttributed ? report[12] != 0 : nil)
            case .m3HighRate, .unidentified: throw .unsupportedRoute
            }
        }
    }

    public func firmware(of component: Component, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> String {
        try DeviceError.require(layout == .classic && (component == .mouse || receiver), .unsupportedRoute)
        return try await turn(until: deadline) { turn async throws(DeviceError) in
            _ = component == .mouse ? try await linkedMouse(turn) : nil
            let report = try await turn.query(Self.request(0x51, [0x04, component.rawValue]))
            let (count, text) = (Int(report[2]), report.wireBytes.dropFirst(3))
            return try DeviceError.require(text.count >= count ? String(bytes: text.prefix(count), encoding: .ascii) : nil, or: .malformed(report.wireBytes, offset: 2))
        }
    }

    // --- [SETTINGS]

    public func pollingRate(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Rate { try await turn(until: deadline) { turn async throws(DeviceError) in try await rate(turn) } }

    public func setPollingRate(_ rate: PollingRate, expecting expected: Rate, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Rate, PollingRate> {
        try await connection.edit(rate, of: target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let table = PollingRate.allCases.flatMap(\.frequency.bytesLE)
            try DeviceError.require(live.selections == expected.selections, .conflict)
            return live.value == rate ? [] : [.report(Self.request(0x51, [0x41] + Array(repeating: rate.rawValue, count: 3) + table), fields: [Field.pollingRate])]
        }
    }

    public func presets(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Presets { try await turn(until: deadline) { turn async throws(DeviceError) in try await presets(turn) } }

    public func selectPreset(_ stage: UInt8, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, UInt8> {
        try DeviceError.require(expected.layout == layout, .unsupportedRoute)
        return try await connection.edit(stage, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let table = live.table
            let isSame = live.selections == expected.selections && live.count == expected.count && live.enabledFlags == expected.enabledFlags && table == expected.table
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            try DeviceError.require(Int(live.count) * 2 <= table.count && max(stage, live.stage) < live.count, .unsupportedReport)
            try DeviceError.require(isSame, .conflict)
            let payload = [0x40] + Array(repeating: stage, count: 3) + Array(table.prefix(Int(live.count) * 2)) + [live.count]
            return stage == live.stage ? [] : [.report(Self.request(layout == .classic ? 0x51 : 0xB5, payload), fields: [Field.preset])]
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
                liftHeight: try merged(change.liftHeight, \.liftHeight), ripple: try merged(change.ripple, \.ripple), angleCorrection: try merged(change.angleCorrection, \.angleCorrection),
                motionSync: try merged(change.motionSync, \.motionSync), reversedScroll: try merged(change.reversedScroll, \.reversedScroll))
            try DeviceError.require((1...2).contains(next.liftHeight), .unsupportedReport)
            return next == sensor ? [] : [.report(Self.request(0x51, [0x42] + next.encoded), fields: [Field.sensor])]
        }
    }

    public func setDebounce(_ milliseconds: UInt8, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, UInt8> {
        try DeviceError.require(layout == .classic && milliseconds <= 20, .unsupportedReport)
        return try await connection.edit(milliseconds, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            return try live.difference(milliseconds, expecting: expected) { $0.debounce }.map { [.report(Self.request(0x51, [0x43, $0]), fields: [Field.debounce])] } ?? []
        }
    }

    // --- [BUTTONS]

    public func button(at index: UInt8, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Button {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await button(index, turn) }
    }

    public func setButton(_ action: Button.Action, expecting expected: Button, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Button, Button.Action> {
        let request = try Self.request(0x52, [0x52, expected.index, 0] + action.encoded())
        return try await connection.edit(action, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            return try live.difference(action, expecting: expected) { $0.action } == nil ? [] : [.report(request, fields: [Field.button(expected.index)])]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    public func keychron(layout requested: Keychron.Layout? = nil) throws(DeviceError) -> Keychron {
        let (target, session, descriptor) = try recognized(Keychron.Session.self)
        let (layout, product) = (try DeviceError.require(session.layout(requested, in: descriptor), or: .unsupportedRoute), try DeviceError.require(descriptor.productID, or: .unsupportedRoute))
        return Keychron(target: target, layout: layout, productID: product, receiver: session.isReceiver, connection: self)
    }
}
