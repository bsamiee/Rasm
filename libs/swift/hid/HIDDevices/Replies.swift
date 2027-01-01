internal import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Reply: Equatable, Sendable {
        public let feature: Feature
        public let function: UInt8
        public let softwareID: UInt8
        public let refusal: UInt8?
    }
}

extension HIDConnection {
    struct Origin: Sendable {
        let connection: Tagged<HIDConnection, UUID>
        let vendor: UInt32?
        let product: UInt32?
        let serial: String?
        let registryID: UInt64?

        init(_ connection: HIDConnection, _ descriptor: Descriptor) {
            (self.connection, vendor, product) = (connection.id, descriptor.vendorID, descriptor.productID)
            serial = descriptor.serialNumber.flatMap { $0.isEmpty ? nil : $0 }
            registryID = descriptor.registryID
        }

        func overlaps(_ other: Self) -> Bool {
            connection == other.connection
                || (vendor == nil || other.vendor == nil || vendor == other.vendor) && (product == nil || other.product == nil || product == other.product)
                    && (serial == nil || other.serial == nil || serial == other.serial)
        }

        func identifies(_ other: Self) -> Bool {
            connection == other.connection || registryID != nil && registryID == other.registryID && overlaps(other)
                || vendor != nil && product != nil && serial != nil && vendor == other.vendor && product == other.product && serial == other.serial
        }
    }

    enum Route: Hashable, Sendable {
        case any(Expectation.Path)
        case frame(Expectation.Path, HIDReportID?, Int)
    }

    struct Expectation: Sendable {
        enum Path: Hashable, Sendable {
            case interrupt
            case control
        }

        enum Use: Sendable {
            case wait
            case get(after: Duration)
            case sample
            case observe(Path)
        }

        static let unknown = [Self(use: .observe(.control)), Self(use: .observe(.interrupt))]

        let use: Use
        var alternatives: [HIDReport.Reply] = []
        var selection: [HIDReport.Reply] = []
        var isComplete: @Sendable (HIDReport) -> Bool = { _ in true }

        var path: Path {
            switch use {
            case .get: .control
            case .observe(let path): path
            case .wait, .sample: .interrupt
            }
        }

        var delay: Duration? { if case .get(let delay) = use { delay } else { nil } }
        var isSample: Bool { if case .sample = use { true } else { false } }
        var awaitsInput: Bool { isSample || isRequired && path == .interrupt }

        var isRequired: Bool {
            switch use {
            case .wait, .get: true
            case .sample, .observe: false
            }
        }

        var isSingle: Bool { !alternatives.isEmpty && alternatives.allSatisfy(\.isFramed) }
        var routes: Set<Route> { alternatives.isEmpty ? [.any(path)] : Set(alternatives.lazy.map { Route.frame(path, $0.id, $0.length) }) }
        var firstRoute: Route { alternatives.first.map { .frame(path, $0.id, $0.length) } ?? .any(path) }
        var observation: Self { Self(use: .observe(path), alternatives: alternatives, isComplete: isComplete) }

        func accepts(_ report: HIDReport) -> Bool { alternatives.isEmpty || alternatives.contains { $0.matches(report) } && isComplete(report) }
        func repeats(_ other: Self) -> Bool { path == other.path && Set(alternatives) == Set(other.alternatives) }

        func overlaps(_ other: Self) -> Bool {
            path == other.path && (alternatives.isEmpty || other.alternatives.isEmpty || alternatives.contains { other.alternatives.contains(where: $0.intersects) })
        }

        func outcome(_ report: HIDReport) -> Result<HIDReport, DeviceError> {
            let isRefusal = alternatives.first { $0.matches(report) }?.isRefusal == true
            let isSelected = selection.isEmpty || selection.contains { !$0.isRefusal && $0.matches(report) }
            return isRefusal ? .failure(.refused(report)) : isSelected ? .success(report) : .failure(.unexpectedReply(report))
        }

        func selecting(_ replies: [HIDReport.Reply]) throws(DeviceError) -> Self {
            let isPermitted = replies.allSatisfy { reply in
                let matches = alternatives.lazy.filter { $0.intersects(reply) }
                return !matches.isEmpty && matches.allSatisfy { $0.isRefusal == reply.isRefusal }
            }
            try DeviceError.require(alternatives.isEmpty || isSingle && isPermitted, .ambiguousReply)
            return alternatives.isEmpty ? Self(use: .wait, alternatives: replies) : Self(use: .wait, alternatives: alternatives, selection: replies, isComplete: isComplete)
        }
    }

    struct Exchange: Sendable {
        let target: Target
        let deadline: ContinuousClock.Instant
        let answer = Deferred<(report: HIDReport, event: Event?), DeviceError>()
    }

    struct Reservation: Identifiable, Sendable {
        enum Delivery: Sendable {
            case active(Exchange)
            case unanswered
            case repeated
        }

        let id: UUID
        let origin: Origin
        let target: Target
        let expectation: Expectation
        let delivery: Delivery

        var exchange: Exchange? { if case .active(let exchange) = delivery { exchange } else { nil } }

        func receive(_ report: HIDReport, in event: Event) {
            switch exchange {
            case let exchange?: exchange.answer.resolve(with: event.receivedAt < exchange.deadline ? expectation.outcome(report).map { ($0, event) } : .failure(.deadline))
            case nil: ()
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == HIDConnection.Route, Value == [UUID: HIDConnection.Reservation] {
    func unmatchedReply(_ report: HIDReport, from origin: HIDConnection.Origin, target: HIDConnection.Target?, directory: HIDPP.Directory?) -> HIDPP.Reply? {
        switch (target, directory) {
        case (let target?, let directory?) where !directory.version.isLegacy && directory.version.protocolNumber >= 2 && HIDPP.isMessage(report):
            let refusal = report[2] == 0xFF
            let prefix = HIDPP.Frame.headerLength + (refusal ? 1 : 0)
            let (index, command) = (report[prefix - 2], report[prefix - 1])
            let softwareID = command & 0x0F
            switch index {
            case 0x80...0x83, 0x8F, 0xFF: return nil
            case _ where softwareID == 0 || self[.any(.interrupt)]?.values.contains(where: { $0.origin.overlaps(origin) }) == true: return nil
            default:
                let feature = index == 0 ? HIDPP.Feature.root(target) : directory.byIndex[index]
                let local = self[.frame(.interrupt, report.id, report.wireBytes.count)]?.values.contains { record in
                    record.origin.overlaps(origin) && record.expectation.alternatives.contains { $0.matches(report, prefix: prefix) }
                }
                return local == true ? nil : feature.map { HIDPP.Reply(feature: $0, function: command >> 4, softwareID: softwareID, refusal: refusal ? report[prefix] : nil) }
            }
        default: return nil
        }
    }

    func blocks(_ next: HIDConnection.Expectation, from origin: HIDConnection.Origin) -> Bool {
        let routes = next.alternatives.isEmpty ? Set(keys) : next.routes.union([.any(next.path)])
        return routes.contains { route in
            self[route]?.values.contains { prior in (next.isRequired || prior.expectation.isRequired) && prior.origin.overlaps(origin) && next.overlaps(prior.expectation) } == true
        }
    }

    func admission(for records: [HIDConnection.Reservation]) throws(DeviceError) -> @Sendable (Self) -> Bool {
        try DeviceError.require(!records.contains { blocks($0.expectation, from: $0.origin) }, .ambiguousReply)
        let all = records.contains { $0.expectation.alternatives.isEmpty }
        let routes = all ? Set(keys) : Set(records.flatMap { $0.expectation.routes.union([.any($0.expectation.path)]) })
        let snapshot = routes.map { ($0, self[$0]?.keys) }
        return { latest in (!all || snapshot.count == latest.count) && snapshot.allSatisfy { route, ids in ids == latest[route]?.keys } }
    }

    mutating func reserve(_ records: [HIDConnection.Reservation]) { records.forEach { record in record.expectation.routes.forEach { self[$0, default: [:]][record.id] = record } } }

    mutating func finish(_ records: [HIDConnection.Reservation], refused: Bool) {
        records.forEach { record in
            let next = record.expectation
            let bucket = self[next.firstRoute]
            switch bucket?[record.id] {
            case nil: ()
            case .some where refused || next.isSample: remove(record)
            case .some:
                let previous = bucket?.values.first { $0.exchange == nil && $0.origin.identifies(record.origin) && $0.expectation.repeats(next) }
                let id =
                    previous.map { previous in
                        remove(record)
                        remove(previous)
                        return UUID()
                    } ?? record.id
                reserve([.init(id: id, origin: record.origin, target: record.target, expectation: next.observation, delivery: previous == nil ? .unanswered : .repeated)])
            }
        }
    }

    func candidate(for report: HIDReport, on path: HIDConnection.Expectation.Path, from origin: HIDConnection.Origin) -> HIDConnection.Reservation? {
        switch self[.frame(path, report.id, report.wireBytes.count)] {
        case let frame? where self[.any(path)]?.values.contains(where: { $0.origin.overlaps(origin) }) != true:
            var iterator = frame.values.lazy.filter { $0.origin.overlaps(origin) && $0.expectation.accepts(report) }.makeIterator()
            switch iterator.next() {
            case let first? where first.origin.identifies(origin) && iterator.next() == nil: return first.exchange == nil || first.origin.connection == origin.connection ? first : nil
            default: return nil
            }
        default: return nil
        }
    }

    mutating func settle(_ candidate: HIDConnection.Reservation?) -> HIDConnection.Reservation? {
        let current = candidate.flatMap { self[$0.expectation.firstRoute]?[$0.id] }
        switch (current?.delivery, current) {
        case (.repeated?, _): return nil
        case (_, let record?) where record.expectation.isSingle:
            remove(record)
            return record
        default: return nil
        }
    }

    private mutating func remove(_ record: HIDConnection.Reservation) {
        record.expectation.routes.forEach { route in
            self[route]?[record.id] = nil
            self[route] = self[route]?.isEmpty == true ? nil : self[route]
        }
    }
}
