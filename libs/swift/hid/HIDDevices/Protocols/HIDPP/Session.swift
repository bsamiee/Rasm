private import Algorithms
internal import CoreHID
public import Encoding
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Reply: Equatable, Sendable {
        public enum ErrorCode: UInt8, Sendable {
            case noError
            case unknown
            case invalidArgument
            case outOfRange
            case hardwareError
            case internalError
            case invalidFeatureIndex
            case invalidFunction
            case busy
            case unsupported
        }

        public let feature: Feature
        public let function: UInt8
        public let softwareID: UInt8
        public let errorCode: OpenEnum<ErrorCode>?
    }
}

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

        let input: [Frame]
        let receiver: Receiver.Kind?
        var devices: [HIDConnection.Target: Directory] = [:]
        var claims = Claims()
        private(set) var positions: [UInt8: Position] = [:]
        private let output: [Frame]
        private let isBluetooth: Bool
        private var serial: Data?
        private var directDevice: HIDConnection.Target?
        private var pairedBeforeObservation: Set<HIDConnection.Target>?

        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            func reports(_ type: HIDReportType) -> [Frame] { Frame.allCases.filter { descriptor.wireLength(type, id: $0.id) == $0.length } }
            let (input, output) = (reports(.input), reports(.output))
            let usages = HIDPP.collections.filter { $0.matches(descriptor) }
            return input.isEmpty || output.isEmpty || usages.isEmpty
                ? nil : Self(input: input, receiver: Receiver.Kind(descriptor.productID), output: output, isBluetooth: usages.contains { $0.usage?.page == bluetoothPage })
        }

        var targets: Set<HIDConnection.Target> { Set(positions.values.map(\.target)).union(devices.keys) }

        func accepts(_ target: HIDConnection.Target) -> Bool { target == directDevice || target.position.flatMap { positions[$0] }.map { $0.target == target || $0.device == target } == true }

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

        private func vacancy(_ index: UInt8, on id: Tagged<HIDConnection, UUID>) -> Position { Position(target: HIDConnection.Target(endpoint: id, address: index, position: index)) }

        mutating func beginLinkObservation() { pairedBeforeObservation = Set(positions.values.lazy.filter { $0.pairing != nil }.map(\.target)) }

        mutating func record(_ flags: Notifications) { pairedBeforeObservation = Notifications.flags.allSatisfy { flags.value($0.field) == true } ? pairedBeforeObservation : nil }

        func tracks(_ target: HIDConnection.Target) -> Bool {
            target.position.flatMap { positions[$0] }.map { ($0.target == target || $0.device == target) && pairedBeforeObservation?.contains($0.target) == false } == true
        }

        // --- [EXPIRY]

        mutating func record(_ index: UInt8, pairing: Pairing?, occupancy: Slot.Occupancy, link: Slot.Link) -> Set<HIDConnection.Target> {
            let previous = positions[index]
            let changed =
                switch (previous?.pairing, pairing) {
                case (let old?, let new?): !old.matches(new)
                case (nil, let new?): previous?.occupancy == .unpaired || previous?.productID.map { $0 != new.productID } == true
                case (_, nil): occupancy == .unpaired && previous?.occupancy != .unpaired
                }
            let transitioned = link != .unknown && link != previous?.link && (link == .offline || previous?.link == .offline)
            let expired = changed || transitioned ? expire(index) : []
            positions[index] = positions[index].map { slot in
                Position(
                    target: slot.target, pairing: pairing ?? slot.pairing, occupancy: occupancy == .unknown ? slot.occupancy : occupancy, link: link == .unknown ? slot.link : link,
                    productID: pairing?.productID ?? slot.productID, device: slot.device)
            }
            return expired
        }

        mutating func expire(_ target: HIDConnection.Target, endpoint: HIDConnection.Target) -> Set<HIDConnection.Target> {
            let isDirect = target == directDevice
            switch target {
            case endpoint:
                let expired = targets.union([endpoint])
                (positions, devices, directDevice, serial, pairedBeforeObservation) = ([:], [:], nil, nil, nil)
                return expired
            case _ where isDirect:
                directDevice = nil
                devices[target] = nil
                return [target, endpoint]
            default: return target.position.map { accepts(target) ? expire($0) : [] } ?? []
            }
        }

        private mutating func expire(_ index: UInt8) -> Set<HIDConnection.Target> {
            let old = positions[index]
            let expired = Set([old?.target, old?.device].compactMap(\.self))
            positions[index] = old.map { vacancy(index, on: $0.target.connectionID) }
            pairedBeforeObservation?.subtract(expired)
            expired.forEach { devices[$0] = nil }
            return expired
        }

        // --- [INPUT]

        mutating func receive(_ report: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification {
            let frame = report.id.flatMap { Frame(rawValue: $0.rawValue) }
            switch frame {
            case nil: return .init(target: endpoint)
            case let frame? where report.type != .input || report.wireBytes.count != frame.length || !input.contains(frame): return .init()
            case let frame?: return classify(report, frame: frame, at: endpoint)
            }
        }

        private mutating func classify(_ report: HIDReport, frame: Frame, at endpoint: HIDConnection.Target) -> HIDConnection.Classification {
            let (address, index, function) = (report[1], report[2], report[3])
            let channel = report.word(at: 2)
            let link = frame == .short ? receiver?.link(index, function, payload: report.wireBytes.dropFirst(Frame.headerLength)) : nil
            switch (link, positions[address]) {
            case (let link?, let position?):
                let productID = link == .unknown ? nil : report.word(at: Frame.headerLength + 1, .littleEndian)
                let expired = link == .unknown || link != position.link || productID != position.productID ? expire(address) : []
                positions[address]?.link = link
                positions[address]?.productID = productID
                let event = Event(target: endpoint, address: address, kind: .link(position: address, state: link, productID: productID))
                return .init(target: positions[address]?.target, notification: event, channel: channel, expired: expired)
            case (.some, nil): return .init()
            case (nil, _):
                let occupant = (receiver == nil ? directDevice : positions[address]?.device).flatMap { $0.address == address ? $0 : nil }
                var result = occupant.flatMap { target in devices[target]?.notification(report, on: target, channel: channel) } ?? .init(target: occupant, channel: channel, isReply: true)
                result.expired =
                    switch (occupant, result.notification?.kind) {
                    case (let target?, .wireless(let status, let request, _)?) where status == 1 || request == 1: expire(target, endpoint: endpoint)
                    default: []
                    }
                return result
            }
        }

        // --- [REQUESTS]

        func request(_ command: Command, tag: UInt8) throws(DeviceError) -> HIDReport {
            let frame = try DeviceError.require(output.first { $0.capacity >= command.arguments.count }, or: .unsupportedReport)
            let feature = command.feature
            let function = feature.isRegister ? command.function : command.function << 4 | tag
            let address: UInt8 = feature.isRegister ? Frame.defaultAddress : feature.target.address ?? Frame.defaultAddress
            return HIDReport(.output, id: frame.id, length: frame.length, payload: [address, feature.index, function] + command.arguments)
        }

        func authorize(_ request: HIDReport, isExplicit: Bool, on transaction: HIDConnection.Transaction) async throws(DeviceError) {
            try DeviceError.require(!HIDPP.isMessage(request) || admits(request, to: transaction.target, isExplicit: isExplicit), .staleTarget)
            try await transaction.verifyOccupant(transaction.target)
        }

        func replies(to request: HIDReport, at target: HIDConnection.Target) throws(DeviceError) -> [HIDConnection.Expectation]? {
            try HIDPP.isMessage(request) ? [DeviceError.require(expectation(for: request, at: target), or: .ambiguousReply)] : nil
        }

        func expectation(for request: HIDReport, at target: HIDConnection.Target) throws(DeviceError) -> HIDConnection.Expectation? {
            let (address, index, function, arguments) = (request[1], request[2], request[3], request.wireBytes.dropFirst(Frame.headerLength))
            let (isRegister, isPing) = (self.isRegister(request), index == 0 && function >> 4 == 1)
            let feature = index == 0 ? Feature.root(target) : devices[occupant(of: target)]?.byIndex[index]
            let selector: [UInt8?] = index == 0x83 && function == 0xB5 ? arguments.prefix(1).map(Optional.some) : []
            let echo = isRegister ? selector : feature?.echo(of: function >> 4, arguments) ?? []
            let isNotice = input.contains(.short) && Receiver.positions.contains(address) && receiver?.link(index, function, payload: echo.lazy.map { $0 ?? 0 }) != nil
            let addresses: [UInt8] = isPing && receiver == nil && isBluetooth ? [Frame.defaultAddress, 0] : [address]
            let alternatives = product(addresses, input).flatMap { destination, frame -> [HIDReport.Reply] in
                func reply(_ role: HIDReport.Reply.Role, _ fields: [UInt8?]) -> HIDReport.Reply { .init(role, fields: [destination] + fields, id: frame.id, length: frame.length, offset: 1) }
                let fits = echo.count <= frame.capacity && (frame == .long || !isRegister || index != 0x83)
                let responses = fits ? [reply(.response, [index, function] + echo)] : []
                let legacy = frame == .short && (isRegister || isPing) ? [reply(.error, [Frame.registerError, index, function])] : []
                let errors = isRegister ? [] : [reply(.error, [Frame.featureError, index, function])]
                return responses + legacy + errors
            }
            try DeviceError.require(isNotice || alternatives.contains { $0.role == .response }, .unsupportedReport)
            return isNotice ? nil : .init(use: .wait, alternatives: alternatives)
        }

        private func admits(_ request: HIDReport, to target: HIDConnection.Target, isExplicit: Bool) -> Bool {
            let (address, isTagged) = (request[1], request[3] & Frame.softwareMask != 0)
            return switch receiver {
            case let kind? where isRegister(request): kind.admits(request, to: target, isExplicit: isExplicit)
            case .some: isTagged && target.isOccupant && address == target.address
            case nil: isTagged && target.position == nil && (address == Frame.defaultAddress || address == target.address || isBluetooth && address == 0)
            }
        }

        private func isRegister(_ request: HIDReport) -> Bool { receiver != nil && request[1] == Frame.defaultAddress && Frame.registers.contains(request[2]) }

        // --- [CLAIMS]

        fileprivate func command(_ request: HIDReport, to target: HIDConnection.Target, at endpoint: HIDConnection.Target) -> (index: UInt8, function: UInt8, device: HIDConnection.Target) {
            isRegister(request) ? (request[2], request[3], endpoint) : (request[2], request[3] >> 4, occupant(of: target))
        }
    }
}

extension Dictionary where Key == HIDConnection.Route, Value == [UUID: HIDConnection.Reservation] {
    func unmatchedReply(_ report: HIDReport, from origin: HIDConnection.Origin, target: HIDConnection.Target?, directory: HIDPP.Directory?) -> HIDPP.Reply? {
        switch (target, directory) {
        case (let target?, let directory?) where directory.version.supportsFeatures && HIDPP.isMessage(report):
            let isError = report[2] == HIDPP.Frame.featureError
            let prefix = HIDPP.Frame.headerLength + (isError ? 1 : 0)
            let (index, command) = (report[prefix - 2], report[prefix - 1])
            let softwareID = command & HIDPP.Frame.softwareMask
            switch index {
            case HIDPP.Frame.registers, HIDPP.Frame.registerError, HIDPP.Frame.featureError: return nil
            case _ where softwareID == 0 || self[.any(.interrupt)]?.values.contains(where: { $0.origin.overlaps(origin) }) == true: return nil
            default:
                let feature = index == 0 ? HIDPP.Feature.root(target) : directory.byIndex[index]
                let local = self[.frame(.interrupt, report.id, report.wireBytes.count)]?.values.contains { record in
                    record.origin.overlaps(origin) && record.expectation.alternatives.contains { $0.matches(report, prefix: prefix) }
                }
                return local == true ? nil : feature.map { HIDPP.Reply(feature: $0, function: command >> 4, softwareID: softwareID, errorCode: isError ? OpenEnum(rawValue: report[prefix]) : nil) }
            }
        case (.some, .some), (nil, _), (_, nil): return nil
        }
    }
}

extension HIDConnection.State {
    var hidpp: HIDPP.Session? {
        get { session as? HIDPP.Session }
        set { session = newValue ?? session }
    }

    mutating func admit(_ request: HIDReport, for purpose: HIDConnection.Purpose, to target: HIDConnection.Target, restoring: Bool) throws(DeviceError) {
        let destination = purpose.operation != .query && HIDPP.isMessage(request) ? hidpp : nil
        hidpp = try destination.map { session throws(DeviceError) in
            var owner = session
            let command = owner.command(request, to: target, at: endpoint)
            let fields = purpose.operation == .edit ? purpose.fields as? [HIDPP.Field] : nil
            try owner.claims.admit(command, request: request, claim: purpose.claim, restoring: restoring, fields: fields ?? [])
            let directory = owner.devices[command.device]
            let feature = directory?.byIndex[command.index]?.id
            let revises = feature == HIDPP.Feature.ID.onboardProfiles.rawValue && HIDPP.Onboard.revisingFunctions.contains(command.function)
            let unidentified = feature == nil && directory != nil && command.index != 0 && directory?.indices[HIDPP.Feature.ID.changeHost.rawValue] == nil
            let switches = command.function == HIDPP.Hosts.switchFunction && (unidentified || feature == HIDPP.Feature.ID.changeHost.rawValue)
            let resets = command.function == HIDPP.Control.resetFunction && feature == HIDPP.Feature.ID.reprogrammableControls.rawValue
            try DeviceError.require(!(switches || resets) || !owner.claims.hasClaims(on: command.device), .busy)
            owner.devices[command.device]?.profileRevision += revises ? 1 : 0
            return owner
        }
    }
}
