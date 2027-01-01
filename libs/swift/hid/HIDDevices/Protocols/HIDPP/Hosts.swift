private import AsyncAlgorithms
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Hosts: Sendable {
        static let featureID: UInt16 = 0x1814
        static let switchFunction: UInt8 = 1

        public struct Information: Sendable {
            static let featureID: UInt16 = 0x1815

            public let reading: Reading

            public var flags: UInt8 { reading[0] }
            public var descriptors: UInt8 { reading[1] }
            public var count: UInt8 { reading[2] }
            public var current: UInt8 { reading[3] }
        }

        public let reading: Reading
        public let software: Result<Data, DeviceError>
        public let announcements: Result<UInt8, DeviceError>?
        public let information: Result<Information, DeviceError>
        public let hosts: [Host]

        public var count: UInt8 { reading[0] }
        public var current: UInt8 { reading[1] }
        public var flags: UInt8 { reading[2] }
    }

    public struct Host: HIDConnection.Observation {
        public struct Details: Sendable {
            public let reading: Reading

            public var status: UInt8 { reading[1] }
            public var bus: UInt8 { reading[2] }
            public var pageCount: UInt8 { reading[3] }
            public var nameLength: UInt8 { reading[4] }
            public var maximum: UInt8 { reading[5] }
            public var paired: Bool? { status > 1 ? nil : status == 1 }
        }

        public struct Page: Sendable {
            public let reading: Reading

            public var index: UInt8 { reading[1] & 15 }
            public var bus: UInt8 { reading[1] >> 4 }
            public var body: Data { reading.bytes(2..<Frame.long.capacity) }
        }

        public struct OS: Sendable {
            public let reading: Reading

            public var kind: UInt8 { reading[1] }
            public var major: UInt8 { reading[2] }
            public var minor: UInt16 { reading.word(3) }
            public var patch: UInt16 { reading.word(5) }
        }

        public let target: HIDConnection.Target
        public let index: UInt8
        public let details: Result<Details, DeviceError>
        public let pages: [Result<Page, DeviceError>]
        public let os: Result<OS, DeviceError>?
        public let name: Result<String, DeviceError>?
        let selection: Reading
        let information: Result<Hosts.Information, DeviceError>

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self {
            let info = try await turn.hostInformation()
            try DeviceError.require(info.flags & 3 == 3 && index < info.count, .unsupportedRoute)
            return await turn.host(at: index, selection: selection, information: .success(info))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func hosts(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Hosts {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let selection = try await turn.query(HIDPP.Hosts.featureID)
            let (feature, count) = (selection.feature, selection[0])
            let information = await Result(catching: turn.hostInformation)
            let software = await Result { () async throws(DeviceError) in
                let reply = try await turn.query(feature, 2)
                try DeviceError.require(reply.width >= HIDPP.Frame.headerLength + Int(count), .malformed(reply.report.wireBytes, offset: reply.width))
                return reply.bytes(0..<Int(count))
            }
            let announcements = await turn.outcome(when: feature.revision >= 2) { () async throws(DeviceError) in try await turn.query(feature, 4)[0] }
            let slots = max(count, information.success?.count ?? 0)
            let hosts = await Array((0..<slots).async.map { index in await turn.host(at: index, selection: selection, information: information) })
            try turn.with { _ in () }
            return HIDPP.Hosts(reading: selection, software: software, announcements: announcements, information: information, hosts: hosts)
        }
    }

    public func switchHost(to host: HIDPP.Host, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Submission {
        let known = host.details.success
        try DeviceError.require(host.target == target, .staleTarget)
        try DeviceError.require(host.index < host.selection[0] && known?.paired != false, .unsupportedRoute)
        return try await turn(until: deadline) { turn async throws(DeviceError) in
            try DeviceError.require(try turn.with { !$0.claims.hasClaims(on: target) }, .busy)
            let selection = try await turn.query(HIDPP.Hosts.featureID)
            let (live, isListed): (HIDPP.Host.Details?, Bool) =
                switch await Result(catching: turn.hostInformation) {
                case .success(let info): (try await turn.hostDetails(host.index, information: info), info.count == host.selection[0] && info.current == host.selection[1])
                case .failure(.missingFeature(let feature)) where feature == HIDPP.Hosts.Information.featureID: (nil, host.information.failure == .missingFeature(feature))
                case .failure(let error): throw error
                }
            try DeviceError.require(selection.bytes(0..<2) == host.selection.bytes(0..<2) && isListed, .conflict)
            try DeviceError.require(live?.paired != false && (known?.paired == nil || live?.paired == known?.paired), .conflict)
            try await turn.verifyOccupant(target)
            let command = HIDPP.Command(feature: selection.feature, function: HIDPP.Hosts.switchFunction, arguments: [host.index])
            return try await turn.issue(command, for: .init(operation: .send, fields: [HIDPP.Field.host])).submission
        }
    }

    public func setHostName(_ name: String, expecting host: HIDPP.Host, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Host, String> {
        try DeviceError.require(!name.utf8.contains(0), .unsupportedReport)
        return try await connection.edit(name, of: target, expecting: host, until: deadline) { live, _ throws(DeviceError) in
            let (info, details) = (try live.information.get(), try live.details.get())
            let original = try DeviceError.require(try host.name?.get(), or: .unsupportedReport)
            let current = try DeviceError.require(try live.name?.get(), or: .unsupportedReport)
            try DeviceError.require(current == original, .conflict)
            try DeviceError.require(try host.details.get().status == details.status, .conflict)
            try DeviceError.require(name.utf8.count <= Int(details.maximum), .unsupportedReport)
            return current == name ? [] : info.reading.feature.chunks(of: name, function: 4, prefix: [host.index], padding: Int(details.maximum), field: .hostName(host.index))
        }
    }
}

extension HIDConnection.Turn {
    fileprivate func hostInformation() async throws(DeviceError) -> HIDPP.Hosts.Information { .init(reading: try await query(HIDPP.Hosts.Information.featureID, minimum: .long)) }

    fileprivate func hostDetails(_ index: UInt8, information: HIDPP.Hosts.Information) async throws(DeviceError) -> HIDPP.Host.Details {
        try DeviceError.require(index < information.count || index == 0xFF, .unsupportedRoute)
        return .init(reading: try await query(information.reading.feature, 1, [index], minimum: .long))
    }

    fileprivate func host(at index: UInt8, selection: HIDPP.Reading, information: Result<HIDPP.Hosts.Information, DeviceError>) async -> HIDPP.Host {
        @Sendable func ask(_ function: UInt8, _ arguments: [UInt8]) async throws(DeviceError) -> HIDPP.Reading {
            try await self.query(information.get().reading.feature, function, arguments, minimum: .long)
        }
        let details = await Result { () async throws(DeviceError) in try await hostDetails(index, information: information.get()) }
        let info = information.success.flatMap { index < $0.count ? $0 : nil }
        let hasPages = info.map { $0.reading.feature.revision >= 2 } == true
        let pages = await rows(count: hasPages ? details.success?.pageCount ?? 0 : 0) { number async throws(DeviceError) in
            let page = HIDPP.Host.Page(reading: try await ask(2, [index, number, 0]))
            try DeviceError.require(page.index == number, .unexpectedReply(page.reading.report))
            return page
        }
        let os = await outcome(when: hasPages) { () async throws(DeviceError) in HIDPP.Host.OS(reading: try await ask(7, [index])) }
        let name = await outcome(when: info.map { $0.flags & 1 != 0 } == true) { () async throws(DeviceError) in
            try await text(length: details.get().nameLength) { offset async throws(DeviceError) in try await ask(3, [index, offset]).parameters.dropFirst(2) }
        }
        return HIDPP.Host(target: target, index: index, details: details, pages: pages, os: os, name: name, selection: selection, information: information)
    }
}
