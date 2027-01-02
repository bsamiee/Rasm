private import AsyncAlgorithms
private import CasePathsCore
private import Concurrency
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Hosts: Sendable {
        static let switchFunction: UInt8 = 1

        public struct Information: Sendable {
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
        public enum Availability: Equatable, Sendable {
            case current
            case paired
            case empty
            case unknown
            case unavailable(DeviceError)
        }

        public enum Bus: UInt8, Sendable {
            case undefined
            case eQuad
            case usb
            case bluetooth
            case bluetoothLowEnergy
            case boltLowEnergy
        }

        public struct Details: Sendable {
            public enum Status: UInt8, Sendable {
                case empty
                case paired
            }

            public let reading: Reading

            public var status: OpenEnum<Status> { OpenEnum(rawValue: reading[1]) }
            public var bus: OpenEnum<Bus> { OpenEnum(rawValue: reading[2]) }
            public var pageCount: UInt8 { reading[3] }
            public var nameLength: UInt8 { reading[4] }
            public var maximum: UInt8 { reading[5] }
            public var paired: Bool? { status.known.map { $0 == .paired } }
        }

        public struct Page: Sendable {
            public let reading: Reading

            public var index: UInt8 { reading[1] & 15 }
            public var bus: OpenEnum<Bus> { OpenEnum(rawValue: reading[1] >> 4) }
            public var body: Data { reading.bytes(2..<Frame.long.capacity) }
        }

        public struct OS: Sendable {
            public enum Kind: UInt8, Sendable {
                case unknown
                case windows
                case windowsEmbedded
                case linux
                case chrome
                case android
                case macOS
                case iOS
            }

            public let reading: Reading

            public var kind: OpenEnum<Kind> { OpenEnum(rawValue: reading[1]) }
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

        public var availability: Availability {
            switch details {
            case _ where index >= selection[0]: .unavailable(.unsupportedRoute)
            case _ where index == selection[1]: .current
            case .failure(.missingFeature(HIDPP.Feature.ID.hostsInfo.rawValue)): .unknown
            case .failure(let error): .unavailable(error)
            case .success(let entry): entry.status.known.map { $0 == .paired ? .paired : .empty } ?? .unknown
            }
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self {
            let info = try await transaction.hostInformation()
            try DeviceError.require(info.flags & 3 == 3 && index < info.count, .unsupportedRoute)
            return await transaction.host(at: index, selection: selection, information: .success(info))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP {
    public static let hosts = Query<Hosts> { transaction async throws(DeviceError) in
        let selection = try await transaction.query(.changeHost)
        let (feature, count) = (selection.feature, selection[0])
        let information = await Result(catching: transaction.hostInformation)
        let software = await Result { () async throws(DeviceError) in
            let reply = try await transaction.query(feature, 2)
            try DeviceError.require(reply.width >= Frame.headerLength + Int(count), .malformed(reply.report.wireBytes, offset: reply.width))
            return reply.bytes(0..<Int(count))
        }
        let announcements = await transaction.outcome(when: feature.revision >= 2) { () async throws(DeviceError) in try await transaction.query(feature, 4)[0] }
        let slots = max(count, information.success?.count ?? 0)
        let hosts = await Array((0..<slots).async.map { index in await transaction.host(at: index, selection: selection, information: information) })
        try transaction.with { _ in () }
        return Hosts(reading: selection, software: software, announcements: announcements, information: information, hosts: hosts)
    }

    public static let hostName = Setting<Host, String> { host, name throws(DeviceError) in
        try DeviceError.require(!name.utf8.contains(0), .unsupportedReport)
        return { live, _ throws(DeviceError) in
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

extension HIDPP.Device {
    public func switchHost(to host: HIDPP.Host, timeout: Duration) async throws(DeviceError) -> HIDPP.Hosts? {
        let notices = connection.notices.stream()
        let watch = connection.watch
        let sent = await Result { () async throws(DeviceError) in try await switchHost(to: host, until: watch.now() + timeout) }
        let submission =
            switch sent {
            case .failure(.transaction(let write, .closed)), .failure(.transaction(let write, .staleTarget)): try write.submission.get()
            case .failure(let failure): throw failure
            case .success(let value): value
            }
        let expired = await Task.race(
            {
                let transition = await notices.first { event in event.expiredTargets.contains(target) || event.notification?.target == target && event.notification?.kind.hostRequest?.to == host.index
                }
                return transition?.expiredTargets.contains(target) ?? true
            },
            against: {
                do { try await watch.sleep(submission.completedAt + timeout) } catch { return nil }
                return .success(false)
            })
        try DeviceError.checkCancellation()
        do throws(DeviceError) { return expired ? nil : try await read(HIDPP.hosts, until: watch.now() + timeout) } catch .closed, .staleTarget { return nil }
    }

    public func switchHost(to host: HIDPP.Host, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Submission {
        try DeviceError.require(host.target == target, .staleTarget)
        let known: HIDPP.Host.Details? =
            switch host.availability {
            case .current: throw .conflict
            case .empty: throw .unsupportedRoute
            case .unavailable(let failure): throw failure
            case .unknown, .paired: host.details.success
            }
        return try await transaction(until: deadline) { transaction async throws(DeviceError) in
            try DeviceError.require(try transaction.session(HIDPP.Session.self) { !$0.claims.hasClaims(on: target) }, .busy)
            let selection = try await transaction.query(.changeHost)
            let (live, isListed): (HIDPP.Host.Details?, Bool) =
                switch await Result(catching: transaction.hostInformation) {
                case .success(let info): (try await transaction.hostDetails(host.index, information: info), info.count == host.selection[0] && info.current == host.selection[1])
                case .failure(.missingFeature(let feature)) where feature == HIDPP.Feature.ID.hostsInfo.rawValue: (nil, host.information.failure == .missingFeature(feature))
                case .failure(let error): throw error
                }
            try DeviceError.require(selection.bytes(0..<2) == host.selection.bytes(0..<2) && isListed, .conflict)
            try DeviceError.require(live?.paired != false && (known?.paired == nil || live?.paired == known?.paired), .conflict)
            try await transaction.verifyOccupant(target)
            let command = HIDPP.Command(feature: selection.feature, function: HIDPP.Hosts.switchFunction, arguments: [host.index])
            return try await transaction.issue(command, for: .init(operation: .send, fields: [HIDPP.Field.host])).submission
        }
    }
}

extension HIDConnection.Transaction {
    fileprivate func hostInformation() async throws(DeviceError) -> HIDPP.Hosts.Information { .init(reading: try await query(.hostsInfo, minimum: .long)) }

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
