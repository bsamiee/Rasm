internal import CoreHID
private import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct Keychron: Sendable {
    public enum Layout: Sendable {
        case classic
        case m3HighRate
        case m5Battery
        case m6Battery
        case unidentified
    }

    public enum Component: Sendable {
        case mouse
        case receiver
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

    // --- [READINGS]

    public struct Rate: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let report: HIDReport
        let device: Keychron
        public var selections: [UInt8] { Array(report.bytes(3..<6)) }
        public var value: PollingRate? { PollingRate(rawValue: report[device.selector] >> 4 & 7) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await device.rate(turn) }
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
        let device: Keychron
        private var isClassic: Bool { device.layout == .classic }

        public var profile: UInt8? { isClassic ? report[2] : nil }
        public var stage: UInt8 { isClassic ? report[device.selector] & 0x0F : report[4] }
        public var selections: [UInt8] { isClassic ? Array(report.bytes(3..<6)) : [report[4]] }
        public var count: UInt8 { isClassic ? report[16] : 5 }
        public var values: [UInt16] { stride(from: 6, to: 16, by: 2).map { offset in report.word(at: offset, .littleEndian) } }
        public var flags: UInt8? { isClassic ? report[17] : nil }
        public var debounce: UInt8? { isClassic ? report[18] : nil }
        public var enabledFlags: [UInt8]? { isClassic ? nil : Array(report.bytes(31..<37)) }
        public var sensor: Sensor? {
            flags.map { flags in
                func isSet(_ bit: UInt8) -> Bool { flags & bit != 0 }
                return Sensor(liftHeight: isSet(1) ? 1 : 2, ripple: isSet(4), angleCorrection: isSet(8), motionSync: isSet(16), reversedScroll: isSet(64))
            }
        }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await device.presets(turn) }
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
                let bytes: [UInt8]? =
                    switch self {
                    case .factory: [0]
                    case .mouse(let buttons, let vertical, let horizontal): [1, buttons, UInt8(bitPattern: vertical), UInt8(bitPattern: horizontal)]
                    case .keyboard(let modifiers, let key): [2, modifiers, key]
                    case .consumer(let usage): [3, usage]
                    case .dpi(let code) where (1...3).contains(code): [5, code]
                    case .lighting(let code): [6, code]
                    case .shortcut(let page, let value) where [7, 12].contains(page) && (1...5).contains(value.count): [8, page] + Array(value)
                    case .disabled: [9]
                    case .macro, .dpi, .shortcut, .unknown: nil
                    }
                return try DeviceError.require(bytes, or: .unsupportedReport).padded(to: 10)
            }
        }

        public let target: HIDConnection.Target
        public let index: UInt8
        public let profile: UInt8
        public let types: HIDReport
        public let detail: HIDReport?
        let device: Keychron
        public var action: Action { Action(type: types[2 + Int(index)], data: detail?.bytes(5..<11) ?? Data()) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await device.button(index, turn) }
    }

    // --- [SESSION]

    struct Session: HIDConnection.Session {
        private struct Link: Sendable {
            let target: HIDConnection.Target
            let identity: [UInt8]
        }

        private enum Exchange {
            case immediate
            case relayed
            case setter
            case values
            case selection

            init?(_ request: HIDReport) {
                switch (request.type, request.id?.rawValue ?? 0, request.payload.first ?? 0, request.wireBytes.count) {
                case (.feature, 0x51, 0x03...0x04, 21), (.feature, 0x51, 0x06...0x07, 21): self = .immediate
                case (.feature, 0x52, 0x61...0x62, 65), (.feature, 0x52, 0x67, 65), (.feature, 0x51, 0x12, 21): self = .relayed
                case (.feature, 0x51, 0x22...0x23, 21), (.feature, 0x51, 0x27...0x28, 21), (.feature, 0x51, 0x40...0x43, 21): self = .setter
                case (.feature, 0x52, 0x52, 65), (.feature, 0x51, 0x0B, 64): self = .setter
                case (.output, 0xB3, 0x06, 64): self = .values
                case (.output, 0xB5, 0x40, 21): self = .selection
                default: return nil
                }
            }
        }

        let layouts: [Layout]
        let isReceiver: Bool
        private let notice: Int?
        private let values: Int?
        private let selection: Int?
        private var link: Link?

        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool { descriptor.vendorID == 0x3434 && !Self(descriptor).layouts.isEmpty }

        init(_ descriptor: HIDConnection.Descriptor) {
            func length(_ id: UInt8, atLeast minimum: Int = 1) -> Int? { descriptor.wireLength(.input, id: HIDReportID(rawValue: id)).flatMap { $0 >= minimum ? $0 : nil } }
            (layouts, isReceiver) =
                switch descriptor.productID ?? 0 {
                case let product where mice.contains(product): ([.classic], false)
                case 0xD030, 0xD031: ([.classic], true)
                case 0xD050: ([.m3HighRate], false)
                case 0xD048: ([.m5Battery], false)
                case 0xD049: ([.m6Battery], false)
                case 0xD028: ([.m3HighRate, .m5Battery, .m6Battery], true)
                case 0xD038, 0xD043: ([.unidentified], true)
                default: ([], false)
                }
            (notice, values, selection) = (isReceiver ? length(0x54, atLeast: 3) : nil, length(0xB4, atLeast: 2), length(0xB6))
        }

        func layout(_ requested: Layout?, in descriptor: HIDConnection.Descriptor) -> Layout? {
            func holds(_ type: HIDReportType, _ id: UInt8, _ length: Int) -> Bool { descriptor.wireLength(type, id: HIDReportID(rawValue: id)) == length }
            let isHighRate = descriptor.supports(highRate) && holds(.output, 0xB3, 64)
            let choice = requested ?? (layouts.count == 1 ? layouts.first : nil)
            let isSupported =
                switch choice {
                case .classic?: descriptor.supports(classic) && holds(.feature, 0x51, 21) && holds(.feature, 0x52, 65) && isReceiver == (notice != nil)
                case .m3HighRate?: isHighRate && values ?? 0 >= 37
                case .m5Battery?, .m6Battery?: isHighRate && values ?? 0 >= 21 && descriptor.usbInterfaceNumber == 4
                case .unidentified?: descriptor.supports(highRate)
                case nil: false
                }
            return isSupported ? choice.flatMap { layouts.contains($0) ? $0 : nil } : nil
        }

        func accepts(_ target: HIDConnection.Target) -> Bool { link?.target == target }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            func input(_ use: HIDConnection.Expectation.Use, _ id: UInt8, _ length: Int?, _ fields: [UInt8?] = []) -> [HIDConnection.Expectation] {
                length.map { [.init(use: use, alternatives: [.fields(fields, id: id, length: $0, offset: 1)])] } ?? []
            }
            let (code, isClassic) = (request.payload.first, layouts == [.classic] && isReceiver == (notice != nil))
            let isHighRate = !layouts.contains(.classic) && !layouts.contains(.unidentified)
            let answer = HIDReport.Reply.fields([code], id: request.id?.rawValue, length: request.wireBytes.count, offset: 1)
            let control = [HIDConnection.Expectation(use: .get(after: .zero), alternatives: [answer])]
            return switch Exchange(request) {
            case .immediate? where isClassic: control + input(.observe(.interrupt), 0x54, notice, [0xE4, 0])
            case .relayed? where isClassic: control + input(.observe(.interrupt), 0x54, notice, [0xE4, 0]) + input(.wait, 0x54, notice, [0xE4, 1])
            case .setter? where isClassic: input(.wait, 0x54, notice, [0xE4, 0])
            case .values? where isHighRate && values != nil: input(.wait, 0xB4, values, [code])
            case .selection? where isHighRate: input(.observe(.interrupt), 0xB6, selection)
            default: nil
            }
        }

        // --- [LINK]

        mutating func follow(_ identity: [UInt8], isLinked: Bool, on endpoint: HIDConnection.Target) -> HIDConnection.Target? {
            let current = link.flatMap { $0.identity == identity ? $0 : nil } ?? Link(target: HIDConnection.Target(endpoint: endpoint.connectionID), identity: identity)
            link = isLinked ? current : link
            return isLinked ? current.target : nil
        }

        mutating func receive(_ report: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification {
            let ended = link.flatMap { link in
                switch Exchange(report).flatMap({ _ in report.payload.first }) {
                case 0x03: report.wireBytes.dropFirst(3).starts(with: link.identity) ? nil : link
                case 0x06: report.wireBytes.dropFirst(10).first.map { $0 & 8 } == 0 ? link : nil
                default: nil
                }
            }
            link = ended == nil ? link : nil
            return .init(target: endpoint, expired: Set([ended?.target].compactMap(\.self)))
        }
    }

    // --- [MODELS]

    private static let mice: Set<UInt32> = [0xD032, 0xD033, 0xD035, 0xD036, 0xD03B, 0xD03D, 0xD03E, 0xD03F, 0xD044]
    private static var classic: HIDUsage { HIDUsage(page: 0x008C, usage: 1) }
    private static var highRate: HIDUsage { HIDUsage(page: 0xFF0A, usage: nil) }

    public static var collections: [HIDDiscovery.ReportCollection] { [classic, highRate].map { .init(vendorID: 0x3434, usage: $0) } }

    public let target: HIDConnection.Target
    public let layout: Layout
    public let productID: UInt32
    public let receiver: Bool
    fileprivate let connection: HIDConnection
    fileprivate var selector: Int { receiver ? 4 : 3 }

    private static func supports(button index: UInt8, on product: UInt16) -> Bool {
        switch (product, index) {
        case (_, 0...4), (_, 13...14), (0xD032, 7), (0xD033, 7), (0xD044, 7), (0xD035, 5...6), (0xD03F, 8...11): true
        default: false
        }
    }

    // --- [EXCHANGES]

    private static func request(_ id: UInt8, _ payload: [UInt8]) -> HIDReport {
        let length =
            switch id {
            case 0x52: 65
            case 0xB3: 64
            default: 21
            }
        return HIDReport(id < 0x80 ? .feature : .output, id: id, length: length, payload: payload)
    }

    private func status(_ turn: HIDConnection.Turn) async throws(DeviceError) -> (mouse: Mouse, report: HIDReport) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let cached = receiver ? try await turn.query(Self.request(0x51, [0x03])) : nil
        let (vendor, product) = (cached?.word(at: 3, .littleEndian) ?? 0x3434, cached?.word(at: 5, .littleEndian) ?? UInt16(productID))
        let report = try await turn.query(Self.request(0x51, [0x06]))
        let linked = receiver ? report[10] & 8 != 0 : true
        let isKnown = linked && vendor == 0x3434 && Self.mice.contains(UInt32(product))
        let subject: HIDConnection.Target? = receiver ? try turn.session(Session.self) { $0.follow(vendor.bytesLE + product.bytesLE, isLinked: isKnown, on: target) } : target
        return (Mouse(vendorID: vendor, productID: product, target: subject, linked: linked, report: cached ?? report), report)
    }

    private func linkedMouse(_ turn: HIDConnection.Turn) async throws(DeviceError) -> (target: HIDConnection.Target, productID: UInt16) {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        let mouse = receiver ? try await status(turn).mouse : nil
        return (try DeviceError.require(receiver ? mouse?.target : target, or: .staleTarget), mouse?.productID ?? UInt16(productID))
    }

    fileprivate func rate(_ turn: HIDConnection.Turn) async throws(DeviceError) -> Rate {
        try DeviceError.require(layout == .classic, .unsupportedRoute)
        return Rate(target: target, report: try await turn.query(Self.request(0x51, [0x07])), device: self)
    }

    fileprivate func presets(_ turn: HIDConnection.Turn) async throws(DeviceError) -> Presets {
        switch layout {
        case .classic:
            let subject = try await linkedMouse(turn).target
            return Presets(target: subject, report: try await turn.query(Self.request(0x52, [0x67])), device: self)
        case .m3HighRate:
            let report = try await turn.query(Self.request(0xB3, [0x06]))
            try DeviceError.require(report[2] == 0, .refused(report))
            return Presets(target: target, report: report, device: self)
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
        return Button(target: mouse.target, index: index, profile: profile, types: types, detail: detail, device: self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Keychron {
    public func connectedMouse(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Mouse {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await status(turn).mouse }
    }

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in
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
        return try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in
            _ = component == .mouse ? try await linkedMouse(turn) : nil
            let report = try await turn.query(Self.request(0x51, [0x04, component == .mouse ? 0 : 0xAA]))
            let (count, text) = (Int(report[2]), report.wireBytes.dropFirst(3))
            return try DeviceError.require(text.count >= count ? String(bytes: text.prefix(count), encoding: .ascii) : nil, or: .malformed(report.wireBytes, offset: 2))
        }
    }

    // --- [SETTINGS]

    public func pollingRate(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Rate {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await rate(turn) }
    }

    public func setPollingRate(_ rate: PollingRate, expecting expected: Rate, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Rate, PollingRate> {
        try await connection.edit(rate, of: target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let table = PollingRate.allCases.flatMap(\.frequency.bytesLE)
            try DeviceError.require(live.selections == expected.selections, .conflict)
            return live.value == rate ? [] : [.report(Self.request(0x51, [0x41] + Array(repeating: rate.rawValue, count: 3) + table), fields: [Field.pollingRate])]
        }
    }

    public func presets(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Presets {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await presets(turn) }
    }

    public func selectPreset(_ stage: UInt8, expecting expected: Presets, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Presets, UInt8> {
        try await connection.edit(stage, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            let isSame = live.selections == expected.selections && live.count == expected.count && live.enabledFlags == expected.enabledFlags && live.values == expected.values
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            try DeviceError.require((1...5).contains(live.count) && max(stage, live.stage) < live.count, .unsupportedReport)
            try DeviceError.require(isSame, .conflict)
            let payload = [0x40] + Array(repeating: stage, count: 3) + live.values.prefix(Int(live.count)).flatMap(\.bytesLE) + [live.count]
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
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await button(index, turn) }
    }

    public func setButton(_ action: Button.Action, expecting expected: Button, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Button, Button.Action> {
        let request = try Self.request(0x52, [0x52, expected.index, 0] + action.encoded())
        return try await connection.edit(action, of: expected.target, expecting: expected, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.profile == expected.profile, .staleTarget)
            return try live.difference(action, expecting: expected) { $0.action } == nil ? [] : [.report(request, fields: [Field.button(expected.index)])]
        }
    }
}

extension HIDConnection {
    public func keychron(layout requested: Keychron.Layout? = nil) throws(DeviceError) -> Keychron {
        let (descriptor, session) = (self.descriptor, try recognized(Keychron.Session.self))
        let (layout, product) = (try DeviceError.require(session.layout(requested, in: descriptor), or: .unsupportedRoute), try DeviceError.require(descriptor.productID, or: .unsupportedRoute))
        return Keychron(target: target, layout: layout, productID: product, receiver: session.isReceiver, connection: self)
    }
}
