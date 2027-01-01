private import AsyncAlgorithms
private import Encoding
public import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Receiver: HIDConnection.Peripheral {
        public enum Kind: Sendable {
            case unifying
            case bolt
            case lightspeed

            enum Row: CaseIterable {
                case pairing
                case extended
                case name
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

            func link(_ index: UInt8, _ function: UInt8, payload: some Collection<UInt8>) -> Slot.Link? {
                switch (self, index, function) {
                case (_, 0x40, 2) where payload.prefix(Frame.short.capacity).allSatisfy({ $0 == 0 }): .unknown
                case (.unifying, 0x41, 4), (.bolt, 0x41, 0x10): (payload.first ?? 0) & 0x40 == 0 ? .online : .offline
                default: nil
                }
            }

            func admits(_ request: HIDReport, to target: HIDConnection.Target, isExplicit: Bool) -> Bool {
                let position = Receiver.positions.first { position in Row.allCases.contains { register($0, at: position) == request[4] } }
                return switch (request[2], request[3], request[4]) {
                case (0x83, 0xB5, 3) where self != .bolt: target.position == nil
                case (0x83, 0xB5, _): !target.isOccupant && (position.map { $0 == target.position } ?? isExplicit)
                case (0x80, 0xB2, 3), (0x82, 0xC1, 3): target.isOccupant && target.position == request[5] && (self == .bolt) == (request[2] == 0x82)
                default: isExplicit || target.position == nil
                }
            }
        }

        static let positions: ClosedRange<UInt8> = 1...6

        public let target: HIDConnection.Target
        public let kind: Kind
        public let capacity: UInt8
        public let serial: Data
        public let receivedAt: ContinuousClock.Instant
        let connection: HIDConnection

        public func slots(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Slot] {
            try await turn(until: deadline) { turn async throws(DeviceError) in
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
            return try await connection.turn(to: slot.target, until: deadline) { turn async throws(DeviceError) in try await turn.device(expecting: pairing) }
        }
    }

    public struct Pairing: Codable, Equatable, Sendable {
        public let productID: UInt16
        public let kind: UInt8
        public let destination: UInt8?
        public let interval: UInt8?
        public let serial: Data?
        public let reportTypes: Data?
        public let switchPosition: UInt8?

        func matches(_ observed: Self, includingSerial: Bool = true) -> Bool {
            productID == observed.productID && kind == observed.kind && destination == observed.destination && (!includingSerial || serial == observed.serial)
        }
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

        var eventFrames: [Frame] { [.short] }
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
        let info = try await query(information, isBolt ? 0xFB : 0xB5, isBolt ? [] : [3], minimum: .long)
        let (serial, capacity) = (info.bytes(isBolt ? 0..<4 : 1..<5), isBolt ? HIDPP.Receiver.positions.upperBound : info[6])
        try DeviceError.require(HIDPP.Receiver.positions.contains(capacity), .unsupportedRoute)
        let receiver = HIDPP.Receiver(target: target, kind: kind, capacity: capacity, serial: serial, receivedAt: info.receivedAt, connection: connection)
        do throws(DeviceError) { try session(HIDPP.Session.self) { session throws(DeviceError) in try session.open(receiver) } } catch .conflict { throw retire(target, with: .conflict) }
        return receiver
    }

    // --- [SLOTS]

    fileprivate func slot(_ index: UInt8, target subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async -> HIDPP.Slot {
        let pair = await Result { () async throws(DeviceError) in try await pairing(subject, kind: kind) }.mapError(\.stage)
        let paired = pair.success
        let ping = await outcome(when: paired == nil && kind == .unifying) { () async throws(DeviceError) in try await self.ping(subject) }
        var slot = HIDPP.Slot(receiver: target, target: subject, position: index, receivedAt: connection.watch.now(), pairing: pair.map(\.value), extended: paired?.extended, ping: ping)
        let evidence: (occupancy: HIDPP.Slot.Occupancy, link: HIDPP.Slot.Link) =
            switch (paired, ping, ping?.failure?.pingRefusal?.code) {
            case (.some, _, _): (.paired, .unknown)
            case (nil, .success?, _): (.unknown, .online)
            case (nil, _, .unknownDevice?): (.unpaired, .unknown)
            case (nil, _, .resourceError?): (.unknown, .offline)
            default: (.unknown, .unknown)
            }
        do throws(DeviceError) {
            let (position, expired) = try session(HIDPP.Session.self, for: subject) { session in
                let observed: HIDPP.Pairing? = paired.flatMap { row in
                    row.extended?.failure != nil && session.positions[index]?.pairing?.matches(row.value, includingSerial: false) == true ? nil : row.value
                }
                let expired = session.record(index, pairing: observed, occupancy: evidence.occupancy, link: evidence.link)
                return (session.positions[index], expired)
            }
            connection.state.withLock { $0.revoke(expired) }
            connection.interrupt(expired)
            let current = try DeviceError.require(position, or: .staleTarget)
            (slot.target, slot.link, slot.occupancy) = (current.target, current.link, evidence.occupancy)
            slot.name = await outcome(when: paired != nil) { () async throws(DeviceError) in try await slotName(current.target, kind: kind) }?.mapError(\.stage)
            try with(on: current.target) { _ in () }
            return slot
        } catch where error == .deadline || error == .cancelled { return slot } catch {
            return HIDPP.Slot(receiver: target, target: slot.target, position: index, receivedAt: slot.receivedAt, pairing: .failure(error))
        }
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
            let details = extended.success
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
        return try DeviceError.require(text, or: .malformed(reply.report.wireBytes, offset: HIDPP.Frame.headerLength + start))
    }

    private func row(_ row: HIDPP.Receiver.Kind.Row, of subject: HIDConnection.Target, kind: HIDPP.Receiver.Kind) async throws(DeviceError) -> HIDPP.Reading {
        let number = try DeviceError.require(subject.position.flatMap { kind.register(row, at: $0) }, or: .unsupportedRoute)
        return try await query(.register(0x83, on: subject), 0xB5, [number] + (kind == .bolt && row == .name ? [1] : []), minimum: .long)
    }

    // --- [OCCUPANTS]

    func verifyOccupant(_ subject: HIDConnection.Target) async throws(DeviceError) {
        switch (subject.isOccupant, subject.position) {
        case (true, let index?) where try !observesLinks():
            let (slot, receiver, unit) = try session(HIDPP.Session.self, for: subject) { session throws(DeviceError) in
                (try DeviceError.require(session.positions[index], or: .staleTarget), try DeviceError.require(session.receiver, or: .staleTarget), session.devices[subject]?.unit)
            }
            let expected = try DeviceError.require(slot.pairing, or: .staleTarget)
            let (current, extended) = try await pairing(slot.target, kind: receiver)
            try DeviceError.require(expected.matches(current, includingSerial: extended?.failure == nil), retire(subject))
            switch (unit, extended?.failure) {
            case (_, let error?) where expected.serial != nil || unit == nil: throw error.stage
            case (.some, _): _ = try await self.unit(subject)
            case (nil, _): try DeviceError.require(expected.serial?.isIdentifying == true, .staleTarget)
            }
        default: return
        }
    }

    func retire(_ subject: HIDConnection.Target, with error: DeviceError = .staleTarget) -> DeviceError {
        let expired = connection.state.withLock { state -> Set<HIDConnection.Target> in
            var session = state.session as? HIDPP.Session
            let expired = session?.expire(subject, endpoint: state.endpoint) ?? []
            state.session = session ?? state.session
            state.revoke(expired)
            return expired
        }
        connection.interrupt(expired)
        return error
    }
}
