private import AsyncAlgorithms
internal import Concurrency
private import Encoding
public import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Receiver: Sendable {
        public enum Kind: Sendable {
            case unifying
            case bolt
            case lightspeed

            enum Row: CaseIterable {
                case pairing
                case extended
                case name
            }

            enum Notice {
                case connection
                case disconnection
            }

            init?(_ product: UInt32?) {
                switch product {
                case 0xC52B, 0xC532: self = .unifying
                case 0xC548: self = .bolt
                case 0xC539, 0xC53A, 0xC53D, 0xC53F, 0xC541, 0xC545, 0xC547, 0xC54D: self = .lightspeed
                default: return nil
                }
            }

            func register(_ row: Row, at position: UInt8) -> UInt8? {
                switch (self, row) {
                case (.bolt, .pairing): 0x50 + position
                case (.bolt, .extended): nil
                case (.bolt, .name): 0x60 + position
                case (_, .pairing): 0x1F + position
                case (_, .extended): 0x2F + position
                case (_, .name): 0x3F + position
                }
            }

            func notice(_ index: UInt8, _ function: UInt8) -> Notice? {
                switch (self, index, function) {
                case (_, 0x40, 2): .disconnection
                case (.unifying, 0x41, 4), (.bolt, 0x41, 0x10): .connection
                default: nil
                }
            }

            func admits(_ request: HIDReport, to target: HIDConnection.Target, isExplicit: Bool) -> Bool {
                let position = (1...6).first { position in Row.allCases.contains { register($0, at: position) == request[4] } }
                return switch (request[2], request[3], request[4]) {
                case (0x83, 0xB5, 3) where self != .bolt: target.position == nil
                case (0x83, 0xB5, _): !target.isOccupant && (position.map { $0 == target.position } ?? isExplicit)
                case (0x80, 0xB2, 3), (0x82, 0xC1, 3): target.isOccupant && target.position == request[5] && (self == .bolt) == (request[2] == 0x82)
                default: isExplicit || target.position == nil
                }
            }
        }

        public let target: HIDConnection.Target
        public let kind: Kind
        public let capacity: UInt8
        public let serial: Data
        public let receivedAt: ContinuousClock.Instant
        let connection: HIDConnection

        public func slots(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Slot] {
            try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in
                let subjects = try turn.session(Session.self) { session throws(DeviceError) in
                    try (1...capacity).map { index throws(DeviceError) in (index, try DeviceError.require(session.positions[index]?.target, or: .staleTarget)) }
                }
                let rows = await Array(subjects.async.map { index, subject in await turn.slot(index, target: subject, kind: kind) })
                return rows
                    + subjects.dropFirst(rows.count).map { index, subject in
                        Slot(receiver: target, target: subject, position: index, receivedAt: receivedAt, pairing: .failure(.cancelled), attempted: false)
                    }
            }
        }

        public func device(in slot: Slot, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Device {
            try DeviceError.require(slot.receiver == target && slot.occupancy == .paired, .staleTarget)
            let pairing = try slot.pairing.get()
            return try await connection.turn(to: slot.target, until: deadline) { turn async throws(DeviceError) in
                let version = try await turn.ping(slot.target)
                let subject = try turn.session(Session.self) { session throws(DeviceError) in try session.open(slot.target, expecting: pairing, version) }
                return try await turn.device(subject, version: version)
            }
        }
    }

    public struct Pairing: Equatable, Sendable {
        public let productID: UInt16
        public let kind: UInt8
        public let destination: UInt8?
        public let interval: UInt8?
        public let serial: Data?
        public let reportTypes: Data?
        public let switchPosition: UInt8?

        func matches(_ other: Self) -> Bool { productID == other.productID && kind == other.kind && destination == other.destination && serial == other.serial }
    }

    public struct Slot: Sendable {
        public enum Occupancy: Sendable {
            case unknown
            case unpaired
            case paired
        }

        public enum Link: Sendable {
            case unknown
            case offline
            case online
        }

        public let receiver: HIDConnection.Target
        public internal(set) var target: HIDConnection.Target
        public let position: UInt8
        public let receivedAt: ContinuousClock.Instant
        public internal(set) var occupancy = Occupancy.unknown
        public internal(set) var link = Link.unknown
        public internal(set) var pairing: Result<Pairing, DeviceError>
        public internal(set) var extended: Result<HIDReport, DeviceError>?
        public internal(set) var ping: Result<Version, DeviceError>?
        public internal(set) var name: Result<String, DeviceError>?
        public internal(set) var attempted = true
    }

    struct Notifications: ModeSwitchable {
        static let switches: [(field: Field, offset: Int, bit: UInt8)] = [(.receiverNotification(1), 1, 1), (.receiverNotification(8), 1, 8)]

        let reading: Reading
        var mode: Data { reading.bytes(0..<3) }
        var eventLengths: Set<Int> { [7] }
        var reads: [Command] { [Command(feature: reading.feature, function: 0)] }
        var setter: Command { Command(feature: .register(0x80, on: target), function: 0) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { Self(reading: try await turn.query(reading.feature, 0)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data { var isIdentifying: Bool { contains { $0 != 0 } && contains { $0 != 0xFF } } }

extension HIDConnection.Turn {
    func identify(_ kind: HIDPP.Receiver.Kind) async throws(DeviceError) -> HIDPP.Receiver {
        let (isBolt, information) = (kind == .bolt, HIDPP.Feature.register(0x83, on: target))
        let info = isBolt ? try await query(information, 0xFB) : try await query(information, 0xB5, [3])
        let (serial, capacity) = (info.bytes(isBolt ? 0..<4 : 1..<5), isBolt ? 6 : info[6])
        try DeviceError.require((1...6).contains(capacity), .unsupportedRoute)
        let receiver = HIDPP.Receiver(target: target, kind: kind, capacity: capacity, serial: serial, receivedAt: info.receivedAt, connection: connection)
        try session(HIDPP.Session.self) { session throws(DeviceError) in try session.open(receiver) }
        return receiver
    }

    // --- [SLOTS]

    private func row(_ row: HIDPP.Receiver.Kind.Row, of subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async throws(DeviceError) -> HIDPP.Reading {
        let number = try DeviceError.require(subject.position.flatMap { kind.register(row, at: $0) }, or: .unsupportedRoute)
        return try await query(.register(0x83, on: subject), 0xB5, [number] + (kind == .bolt && row == .name ? [1] : []))
    }

    private func pairing(_ subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async throws(DeviceError) -> (value: HIDPP.Pairing, extended: Result<HIDReport, DeviceError>?) {
        let reply = try await row(.pairing, of: subject, kind: kind)
        switch kind {
        case .bolt:
            let pairing = HIDPP.Pairing(
                productID: reply.word(2, .littleEndian), kind: reply[1] & 0x0F, destination: nil, interval: nil, serial: reply.bytes(4..<8), reportTypes: nil, switchPosition: nil)
            return (pairing, nil)
        case .unifying, .lightspeed:
            let extended = await Result { () async throws(DeviceError) in try await row(.extended, of: subject, kind: kind) }
            let details = try? extended.get()
            let pairing = HIDPP.Pairing(
                productID: reply.word(3), kind: reply[7] & 0x0F, destination: reply[1], interval: reply[2], serial: details?.bytes(1..<5), reportTypes: details?.bytes(5..<9),
                switchPosition: details.map { $0[9] & 0x0F })
            return (pairing, extended.map(\.report))
        }
    }

    private func slotName(_ subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async throws(DeviceError) -> String {
        let (reply, start) = (try await row(.name, of: subject, kind: kind), kind == .bolt ? 3 : 2)
        let (length, bytes) = (Int(reply[start - 1]), reply.parameters.dropFirst(start))
        let text = bytes.count >= length ? String(data: bytes.prefix(length), encoding: .utf8) : nil
        return try DeviceError.require(text, or: .malformed(reply.report.wireBytes, offset: 4 + start))
    }

    fileprivate func slot(_ index: UInt8, target subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async -> HIDPP.Slot {
        let pair = await Result { () async throws(DeviceError) in try await pairing(subject, kind: kind) }.mapError(\.stage)
        let paired = try? pair.get()
        let ping = await outcome(when: paired == nil && kind == .unifying) { () async throws(DeviceError) in try await self.ping(subject) }
        let name = await outcome(when: paired != nil) { () async throws(DeviceError) in try await slotName(subject, kind: kind) }?.mapError(\.stage)
        var slot = HIDPP.Slot(receiver: target, target: subject, position: index, receivedAt: connection.watch.now(), pairing: pair.map(\.value), extended: paired?.extended, ping: ping, name: name)
        (slot.occupancy, slot.link) =
            switch (paired, ping, ping?.failure?.legacyRefusal?.code) {
            case (.some, _, _): (.paired, .unknown)
            case (nil, .success?, _): (.unknown, .online)
            case (nil, _, 8?): (.unpaired, .unknown)
            case (nil, _, 9?): (.unknown, .offline)
            default: (.unknown, .unknown)
            }
        do throws(DeviceError) {
            let (position, expired) = try session(HIDPP.Session.self, for: subject) { session throws(DeviceError) in
                let expired = session.record(index, pairing: paired?.value, occupancy: slot.occupancy, link: slot.link)
                return (session.positions[index], expired)
            }
            connection.revoke(expired)
            (slot.target, slot.link) = (position?.target ?? subject, position?.link ?? slot.link)
            return slot
        } catch { return HIDPP.Slot(receiver: target, target: subject, position: index, receivedAt: slot.receivedAt, pairing: .failure(error)) }
    }

    // --- [OCCUPANTS]

    func verifyOccupant(_ subject: HIDConnection.Target) async throws(DeviceError) {
        let isTrusted = try subject.isOccupant ? observesLinks() : true
        switch (isTrusted, subject.position) {
        case (false, let position?): try await compareOccupant(subject, at: position)
        default: ()
        }
    }

    private func compareOccupant(_ subject: HIDConnection.Target, at position: UInt8) async throws(DeviceError) {
        let (position, kind, unit) = try session(HIDPP.Session.self) { session in (session.positions[position], session.receiver, session.devices[subject]?.unit) }
        let (slot, receiver) = (try DeviceError.require(position, or: .staleTarget), try DeviceError.require(kind, or: .staleTarget))
        let observed = try await pairing(slot.target, kind: receiver).value
        switch unit {
        case _ where slot.pairing?.matches(observed) != true: throw retire(subject)
        case .some: _ = try await self.unit(subject)
        case nil: try DeviceError.require(observed.serial?.isIdentifying == true, .staleTarget)
        }
        try directory(subject) { _ in () }
    }

    func retire(_ subject: HIDConnection.Target) -> DeviceError {
        let expired = connection.state.withLock { state -> Set<HIDConnection.Target> in
            var session = state.session as? HIDPP.Session
            defer { state.session = session ?? state.session }
            return session?.expire(subject, endpoint: state.endpoint) ?? []
        }
        connection.revoke(expired)
        return .staleTarget
    }
}
