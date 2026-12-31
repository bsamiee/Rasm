private import Algorithms
internal import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    struct Session: HIDConnection.Session {
        struct Position: Sendable {
            let target: HIDConnection.Target
            var pairing: Pairing?
            var occupancy = Slot.Occupancy.unknown
            var link = Slot.Link.unknown
            var productID: UInt16?
            var device: HIDConnection.Target?
        }

        let input: [UInt8]
        let receiver: Receiver.Kind?
        var devices: [HIDConnection.Target: Directory] = [:]
        var claims = Claims()
        private(set) var positions: [UInt8: Position] = [:]
        private let output: [UInt8]
        private let isBluetooth: Bool
        private var serial: Data?
        private var directDevice: HIDConnection.Target?

        var restorations: [Deferred<Void, Never>] { claims.restorations }

        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool {
            let isRouted = [HIDReportType.input, .output].allSatisfy { !reports($0, in: descriptor).isEmpty }
            return descriptor.vendorID == 0x046D && isRouted && HIDPP.usages.contains(where: descriptor.supports)
        }

        private static func reports(_ type: HIDReportType, in descriptor: HIDConnection.Descriptor) -> [UInt8] {
            [0x10, 0x11].filter { descriptor.wireLength(type, id: HIDReportID(rawValue: $0)) == HIDPP.length($0) }
        }

        init(_ descriptor: HIDConnection.Descriptor) {
            (input, output) = (Self.reports(.input, in: descriptor), Self.reports(.output, in: descriptor))
            receiver = Receiver.Kind(descriptor.productID)
            isBluetooth = HIDPP.usages.contains { $0.page == 0xFF43 && descriptor.supports($0) }
        }

        func accepts(_ target: HIDConnection.Target) -> Bool {
            target == directDevice || target.position.flatMap { positions[$0] }.map { $0.target == target || $0.device == target } == true
        }

        private func occupant(of target: HIDConnection.Target) -> HIDConnection.Target { target.position == nil ? directDevice ?? target : target }

        // --- [OPENING]

        mutating func open(_ version: Version, on id: Tagged<HIDConnection, UUID>) throws(DeviceError) -> HIDConnection.Target {
            let device = directDevice ?? HIDConnection.Target(endpoint: id, address: version.address, isOccupant: true)
            directDevice = device
            return try register(device, version)
        }

        mutating func open(_ receiver: Receiver) throws(DeviceError) {
            try DeviceError.require(serial == nil || serial == receiver.serial && positions.count == Int(receiver.capacity), .conflict)
            positions = serial == nil ? Dictionary(uniqueKeysWithValues: (1...receiver.capacity).map { ($0, vacancy($0, on: receiver.target.connectionID)) }) : positions
            serial = receiver.serial
        }

        mutating func open(_ slot: HIDConnection.Target, expecting pairing: Pairing, _ version: Version) throws(DeviceError) -> HIDConnection.Target {
            let index = try DeviceError.require(slot.position, or: .staleTarget)
            let position = try DeviceError.require(positions[index], or: .staleTarget)
            try DeviceError.require(position.target == slot && position.occupancy == .paired && position.pairing?.matches(pairing) == true, .staleTarget)
            let device = position.device ?? HIDConnection.Target(endpoint: slot.connectionID, address: slot.address, position: slot.position, isOccupant: true)
            positions[index]?.device = device
            positions[index]?.link = .online
            return try register(device, version)
        }

        private mutating func register(_ device: HIDConnection.Target, _ version: Version) throws(DeviceError) -> HIDConnection.Target {
            let directory = devices[device] ?? Directory(version: version)
            try DeviceError.require(directory.version == version, .conflict)
            devices[device] = directory
            return device
        }

        private func vacancy(_ index: UInt8, on id: Tagged<HIDConnection, UUID>) -> Position {
            Position(target: HIDConnection.Target(endpoint: id, address: index, position: index))
        }

        // --- [EXPIRY]

        mutating func record(_ index: UInt8, pairing: Pairing?, occupancy: Slot.Occupancy, link: Slot.Link) -> Set<HIDConnection.Target> {
            let previous = positions[index]
            let changed = switch (previous?.pairing, pairing) {
            case (let old?, let new?): !old.matches(new)
            case (nil, let new?): previous?.occupancy == .unpaired || previous?.productID.map { $0 != new.productID } == true
            case (_, nil): occupancy == .unpaired && previous?.occupancy != .unpaired
            }
            let transitioned = link != .unknown && link != previous?.link && (link == .offline || previous?.link == .offline)
            let expired = changed || transitioned ? expire(index) : []
            positions[index] = positions[index].map { position in
                var next = position
                next.pairing = pairing ?? position.pairing
                next.productID = pairing?.productID ?? position.productID
                next.occupancy = occupancy == .unknown ? position.occupancy : occupancy
                next.link = link == .unknown ? position.link : link
                return next
            }
            return expired
        }

        mutating func expire(_ target: HIDConnection.Target, endpoint: HIDConnection.Target) -> Set<HIDConnection.Target> {
            let isDirect = target == directDevice
            let expired = isDirect ? [target, endpoint] : target.position.map { accepts(target) ? expire($0) : [] } ?? []
            directDevice = isDirect ? nil : directDevice
            devices = devices.filter { !expired.contains($0.key) }
            return expired
        }

        private mutating func expire(_ index: UInt8) -> Set<HIDConnection.Target> {
            let old = positions[index]
            let expired = Set([old?.target, old?.device].compactMap(\.self))
            positions[index] = old.map { vacancy(index, on: $0.target.connectionID) }
            devices = devices.filter { !expired.contains($0.key) }
            return expired
        }

        // --- [INPUT]

        private func link(in report: HIDReport) -> Slot.Link? {
            let isShort = HIDPP.isMessage(report) && report.id?.rawValue == 0x10
            let notice = isShort ? receiver?.notice(report[2], report[3]) : nil
            return switch notice {
            case .disconnection? where report.bytes(4..<7).allSatisfy({ $0 == 0 }): .unknown
            case .connection?: report[4] & 0x40 == 0 ? .online : .offline
            default: nil
            }
        }

        mutating func receive(_ report: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification {
            let address = report.wireBytes.dropFirst().first ?? 0
            switch (HIDPP.isMessage(report), link(in: report), positions[address]) {
            case (false, _, _): return .init(target: endpoint)
            case (true, let link?, let position?):
                let productID = link == .unknown ? nil : report.word(at: 5, .littleEndian)
                let expired = link == .unknown || link != position.link || productID != position.productID ? expire(address) : []
                positions[address]?.link = link
                positions[address]?.productID = productID
                let event = Event(target: endpoint, address: address, kind: .link(position: address, state: link, productID: productID))
                return .init(target: endpoint, notification: event, channel: report.word(at: 2), expired: expired)
            case (true, _, let position):
                let occupant = (receiver == nil ? directDevice : position?.device).flatMap { $0.address == address ? $0 : nil }
                let event = occupant.flatMap { occupant in devices[occupant]?.decode(report).map { Event(target: occupant, address: address, kind: $0) } }
                let isRestarted = if case .wireless(let status, let request, _)? = event?.kind { status == 1 || request == 1 } else { false }
                let expired = isRestarted ? occupant.map { expire($0, endpoint: endpoint) } ?? [] : []
                return .init(target: occupant, notification: event, channel: report.word(at: 2), isReply: event == nil, expired: expired)
            }
        }

        // --- [REQUESTS]

        func request(_ feature: Feature, _ function: UInt8, _ arguments: [UInt8], tag: UInt8) throws(DeviceError) -> HIDReport {
            let id = try DeviceError.require(output.first { HIDPP.length($0) - 4 >= arguments.count }, or: .unsupportedReport)
            let header: [UInt8] = feature.isRegister ? [0xFF, feature.index, function] : [feature.target.address ?? 0xFF, feature.index, function << 4 | tag]
            return HIDReport(.output, id: id, length: HIDPP.length(id), payload: header + arguments)
        }

        func authorize(_ request: HIDReport, isExplicit: Bool, on turn: HIDConnection.Turn) async throws(DeviceError) {
            try DeviceError.require(!HIDPP.isMessage(request) || admits(request, to: turn.target, isExplicit: isExplicit), .staleTarget)
            try await turn.verifyOccupant(turn.target)
        }

        private func isRegister(_ request: HIDReport) -> Bool { receiver != nil && request[1] == 0xFF && (0x80...0x83).contains(request[2]) }

        private func admits(_ request: HIDReport, to target: HIDConnection.Target, isExplicit: Bool) -> Bool {
            let (address, isTagged) = (request[1], request[3] & 15 != 0)
            return switch receiver {
            case let kind? where isRegister(request): kind.admits(request, to: target, isExplicit: isExplicit)
            case .some: isTagged && target.isOccupant && address == target.address
            case nil: isTagged && target.position == nil && (address == 0xFF || address == target.address || isBluetooth && address == 0)
            }
        }

        func replies(to request: HIDReport, at target: HIDConnection.Target) throws(DeviceError) -> [HIDConnection.Expectation]? {
            try HIDPP.isMessage(request) ? [DeviceError.require(expectation(for: request, at: target), or: .ambiguousReply)] : nil
        }

        func expectation(for request: HIDReport, at target: HIDConnection.Target) throws(DeviceError) -> HIDConnection.Expectation? {
            let (address, index, function, arguments) = (request[1], request[2], request[3], request.wireBytes.dropFirst(4))
            let (isRegister, isPing) = (self.isRegister(request), index == 0 && function >> 4 == 1)
            let feature = index == 0 ? Feature.root(target) : devices[occupant(of: target)]?.byIndex[index]
            let selector: [UInt8?] = index == 0x83 && function == 0xB5 ? arguments.prefix(1).map(Optional.some) : []
            let echo = isRegister ? selector : feature?.echo(of: function >> 4, arguments) ?? []
            let resembled = input.contains(0x10) && (1...6).contains(address) ? receiver?.notice(index, function) : nil
            let isBlank = echo.prefix(3).allSatisfy { byte in (byte ?? 0) == 0 }
            let isNotice = resembled == .connection || resembled == .disconnection && isBlank
            let addresses: [UInt8] = isPing && receiver == nil && isBluetooth ? [0xFF, 0] : [address]
            let alternatives = product(addresses, input).flatMap { destination, id -> [HIDReport.Reply] in
                func reply(_ fields: [UInt8?], isRefusal: Bool) -> HIDReport.Reply { .fields([destination] + fields, id: id, length: HIDPP.length(id), offset: 1, isRefusal: isRefusal) }
                let fits = 4 + echo.count <= HIDPP.length(id) && (id == 0x11 || !isRegister || index != 0x83)
                let answers = fits ? [reply([index, function] + echo, isRefusal: false)] : []
                let legacy = id == 0x10 && (isRegister || isPing) ? [reply([0x8F, index, function], isRefusal: true)] : []
                let refusals = isRegister ? [] : [reply([0xFF, index, function], isRefusal: true)]
                return answers + legacy + refusals
            }
            try DeviceError.require(isNotice || alternatives.contains { !$0.isRefusal }, .unsupportedReport)
            return isNotice ? nil : .init(use: .wait, alternatives: alternatives)
        }

        // --- [CLAIMS]

        mutating func admit(_ request: HIDReport, for purpose: HIDConnection.Purpose, to target: HIDConnection.Target, restoring: Bool) throws(DeviceError) {
            let isMessage = HIDPP.isMessage(request)
            let command: (index: UInt8, function: UInt8)? = isMessage ? (request[2], receiver != nil && request[2] >= 0x80 ? request[3] : request[3] >> 4) : nil
            let device = occupant(of: target)
            let rewritesProfile = command.map { devices[device]?.byIndex[$0.index]?.id == 0x8100 && [1, 3, 6, 7, 8, 0x0C].contains($0.function) } == true
            devices[device]?.profileRevision += rewritesProfile ? 1 : 0
            try claims.admit(command, claim: purpose.claim, to: target, restoring: restoring)
        }

        mutating func end(_ target: HIDConnection.Target?, error: DeviceError?, closing: Bool, at now: ContinuousClock.Instant) -> (@Sendable (HIDConnection) async -> Void)? {
            claims.release(nil, target: target, error: error, closing: closing, now: now)?.restoration
        }

        mutating func failure() -> DeviceError? { claims.transfer() }
    }
}
