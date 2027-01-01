private import Algorithms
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

        let input: [Frame]
        let receiver: Receiver.Kind?
        var devices: [HIDConnection.Target: Directory] = [:]
        private(set) var positions: [UInt8: Position] = [:]
        private let output: [Frame]
        private let isBluetooth: Bool
        private var serial: Data?
        private var directDevice: HIDConnection.Target?
        private var pairedBeforeObservation: Set<HIDConnection.Target>?

        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            func reports(_ type: HIDReportType) -> [Frame] { Frame.allCases.filter { descriptor.wireLength(type, id: HIDReportID(rawValue: $0.rawValue)) == $0.length } }
            let (input, output) = (reports(.input), reports(.output))
            let usages = HIDPP.collections.filter { $0.matches(descriptor) }
            return input.isEmpty || output.isEmpty || usages.isEmpty
                ? nil : Self(input: input, receiver: Receiver.Kind(descriptor.productID), output: output, isBluetooth: usages.contains { $0.usage?.page == 0xFF43 })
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

        mutating func record(_ flags: Notifications) { pairedBeforeObservation = Notifications.switches.allSatisfy { flags.value($0.field) == true } ? pairedBeforeObservation : nil }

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
            case .some: break
            }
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
            case (nil, _): break
            }
            let occupant = (receiver == nil ? directDevice : positions[address]?.device).flatMap { $0.address == address ? $0 : nil }
            switch (occupant, occupant.flatMap({ devices[$0] })) {
            case (let target?, let directory?) where directory.isNotification(report):
                let event = directory.decode(report).map { Event(target: target, address: address, kind: $0) }
                let expired: Set<HIDConnection.Target> =
                    switch event?.kind {
                    case .wireless(let status, let request, _)? where status == 1 || request == 1: expire(target, endpoint: endpoint)
                    default: []
                    }
                return .init(target: target, notification: event, channel: channel, expired: expired)
            default: return .init(target: occupant, channel: channel, isReply: true)
            }
        }

        // --- [REQUESTS]

        func request(_ command: Command, tag: UInt8) throws(DeviceError) -> HIDReport {
            let frame = try DeviceError.require(output.first { $0.capacity >= command.arguments.count }, or: .unsupportedReport)
            let feature = command.feature
            let function = feature.isRegister ? command.function : command.function << 4 | tag
            let address: UInt8 = feature.isRegister ? 0xFF : feature.target.address ?? 0xFF
            return HIDReport(.output, id: frame.rawValue, length: frame.length, payload: [address, feature.index, function] + command.arguments)
        }

        func authorize(_ request: HIDReport, isExplicit: Bool, on turn: HIDConnection.Turn) async throws(DeviceError) {
            try DeviceError.require(!HIDPP.isMessage(request) || admits(request, to: turn.target, isExplicit: isExplicit), .staleTarget)
            try await turn.verifyOccupant(turn.target)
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
            let addresses: [UInt8] = isPing && receiver == nil && isBluetooth ? [0xFF, 0] : [address]
            let alternatives = product(addresses, input).flatMap { destination, frame -> [HIDReport.Reply] in
                func reply(_ fields: [UInt8?], isRefusal: Bool) -> HIDReport.Reply { .fields([destination] + fields, id: frame.rawValue, length: frame.length, offset: 1, isRefusal: isRefusal) }
                let fits = echo.count <= frame.capacity && (frame == .long || !isRegister || index != 0x83)
                let answers = fits ? [reply([index, function] + echo, isRefusal: false)] : []
                let legacy = frame == .short && (isRegister || isPing) ? [reply([0x8F, index, function], isRefusal: true)] : []
                let refusals = isRegister ? [] : [reply([0xFF, index, function], isRefusal: true)]
                return answers + legacy + refusals
            }
            try DeviceError.require(isNotice || alternatives.contains { !$0.isRefusal }, .unsupportedReport)
            return isNotice ? nil : .init(use: .wait, alternatives: alternatives)
        }

        private func admits(_ request: HIDReport, to target: HIDConnection.Target, isExplicit: Bool) -> Bool {
            let (address, isTagged) = (request[1], request[3] & 15 != 0)
            return switch receiver {
            case let kind? where isRegister(request): kind.admits(request, to: target, isExplicit: isExplicit)
            case .some: isTagged && target.isOccupant && address == target.address
            case nil: isTagged && target.position == nil && (address == 0xFF || address == target.address || isBluetooth && address == 0)
            }
        }

        private func isRegister(_ request: HIDReport) -> Bool { receiver != nil && request[1] == 0xFF && (0x80...0x83).contains(request[2]) }

        // --- [CLAIMS]

        fileprivate func command(_ request: HIDReport, to target: HIDConnection.Target, at endpoint: HIDConnection.Target) -> (index: UInt8, function: UInt8, device: HIDConnection.Target) {
            isRegister(request) ? (request[2], request[3], endpoint) : (request[2], request[3] >> 4, occupant(of: target))
        }
    }
}

extension HIDPP.Directory {
    fileprivate func isNotification(_ report: HIDReport) -> Bool {
        let (index, function) = (report[2], report[3])
        let feature = byIndex[index]
        let supported =
            switch (index, feature?.id, function >> 4) {
            case (0, _, _), (0x8F, _, _), (0xFF, _, _): false
            case (0x40..., nil, _): false
            case (_, HIDPP.Control.featureID, 0...2), (_, HIDPP.Thumbwheel.featureID, 0): report.wireBytes.count == HIDPP.Frame.long.length
            default: true
            }
        return !version.isLegacy && version.protocolNumber >= 2 && function & 0x0F == 0 && supported
    }
}

extension HIDConnection.State {
    mutating func admit(_ request: HIDReport, for purpose: HIDConnection.Purpose, to target: HIDConnection.Target, restoring: Bool) throws(DeviceError) {
        switch session {
        case var owner as HIDPP.Session where purpose.operation != .query && HIDPP.isMessage(request):
            let command = owner.command(request, to: target, at: endpoint)
            let fields = purpose.operation == .edit ? purpose.fields as? [HIDPP.Field] : nil
            try claims.admit(command, request: request, claim: purpose.claim, restoring: restoring, fields: fields ?? [])
            let directory = owner.devices[command.device]
            switch (directory?.byIndex[command.index]?.id, command.function) {
            case (HIDPP.Hosts.featureID, HIDPP.Hosts.switchFunction), (HIDPP.Control.featureID, HIDPP.Control.resetFunction): try DeviceError.require(!claims.hasClaims(on: command.device), .busy)
            case (nil, HIDPP.Hosts.switchFunction) where directory != nil && command.index != 0 && directory?.indices[HIDPP.Hosts.featureID] == nil:
                try DeviceError.require(!claims.hasClaims(on: command.device), .busy)
            case (0x8100, 1), (0x8100, 3), (0x8100, 6...8), (0x8100, 0x0C):
                owner.devices[command.device]?.profileRevision += 1
                session = owner
            default: ()
            }
        default: ()
        }
    }
}
