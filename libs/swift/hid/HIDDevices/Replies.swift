private import Algorithms
internal import CasePaths
internal import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    struct Origin: Sendable {
        let connection: Tagged<HIDConnection, UUID>
        let vendor: UInt32?
        let product: UInt32?
        let serial: String?
        let registryID: UInt64?

        init(_ connection: HIDConnection, _ descriptor: Descriptor) {
            (self.connection, vendor, product) = (connection.id, descriptor.identity.vendorID, descriptor.identity.productID)
            serial = descriptor.identity.serialNumber.flatMap { $0.isEmpty ? nil : $0 }
            registryID = descriptor.registryID
        }

        func overlaps(_ other: Self) -> Bool { connection == other.connection || agrees(with: other, whenUnknown: true) }

        func identifies(_ other: Self) -> Bool { connection == other.connection || registryID != nil && registryID == other.registryID && overlaps(other) || agrees(with: other, whenUnknown: false) }

        private func agrees(with other: Self, whenUnknown isAccepted: Bool) -> Bool {
            func match<Field: Equatable>(_ own: Field?, _ theirs: Field?) -> Bool { own == nil || theirs == nil ? isAccepted : own == theirs }
            return match(vendor, other.vendor) && match(product, other.product) && match(serial, other.serial)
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

        @CasePathable enum Use: Sendable {
            case wait
            case get(after: Duration)
            case sample
            case observe(Path)

            var routing: (path: Path, required: Bool) {
                switch self {
                case .get: (.control, true)
                case .wait: (.interrupt, true)
                case .sample: (.interrupt, false)
                case .observe(let path): (path, false)
                }
            }
        }

        static let unknown = [Self(use: .observe(.control)), Self(use: .observe(.interrupt))]

        let use: Use
        var alternatives: [HIDReport.Reply] = []
        var selection: [HIDReport.Reply] = []
        var isComplete: @Sendable (HIDReport) -> Bool = { _ in true }

        var path: Path { use.routing.path }

        var delay: Duration? { use[case: \.get] }
        var isSample: Bool { use.is(\.sample) }
        var awaitsInput: Bool { isSample || isRequired && path == .interrupt }

        var isRequired: Bool { use.routing.required }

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
            let isSelected = selection.isEmpty || selection.contains { $0.role == .response && $0.matches(report) }
            return switch alternatives.first(where: { $0.matches(report) })?.role {
            case .error?: .failure(.refused(report))
            case .response?, nil: isSelected ? .success(report) : .failure(.unexpectedReply(report))
            }
        }

        func selecting(_ replies: [HIDReport.Reply]) throws(DeviceError) -> Self {
            let isPermitted = replies.allSatisfy { reply in
                let matches = alternatives.lazy.filter { $0.intersects(reply) }
                return !matches.isEmpty && matches.allSatisfy { $0.role == reply.role }
            }
            try DeviceError.require(alternatives.isEmpty || isSingle && isPermitted, .ambiguousReply)
            return alternatives.isEmpty ? Self(use: .wait, alternatives: replies) : Self(use: .wait, alternatives: alternatives, selection: replies, isComplete: isComplete)
        }
    }

    struct Exchange: Sendable {
        let target: Target
        let deadline: ContinuousClock.Instant
        let answer = Deferred<(report: HIDReport, event: Event?), DeviceError>()

        fileprivate func settle(_ outcome: Result<HIDReport, DeviceError>, in event: Event) {
            answer.resolve(with: event.receivedAt < deadline ? outcome.map { report in (report, event) } : .failure(.deadline))
        }
    }

    struct Reservation: Identifiable, Sendable {
        @CasePathable enum Delivery: Sendable {
            case active(Exchange)
            case unanswered
            case repeated
        }

        let id: UUID
        let origin: Origin
        let target: Target
        let expectation: Expectation
        let delivery: Delivery
        var admission: UInt64 = 0

        var exchange: Exchange? { delivery[case: \.active] }

        func receive(_ report: HIDReport, in event: Event) { exchange?.settle(expectation.outcome(report), in: event) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == HIDConnection.Route, Value == [UUID: HIDConnection.Reservation] {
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

    mutating func reserve(_ records: [HIDConnection.Reservation], at admission: UInt64) {
        records.forEach { record in
            var admitted = record
            admitted.admission = admission
            record.expectation.routes.forEach { self[$0, default: [:]][record.id] = admitted }
        }
    }

    mutating func finish(_ records: [HIDConnection.Reservation], refused: Bool) {
        records.forEach { record in
            let next = record.expectation
            let bucket = self[next.firstRoute]
            let held = bucket?[record.id]
            let isObserved = held != nil && !refused && !next.isSample
            let previous = isObserved ? bucket?.values.first { $0.exchange == nil && $0.origin.identifies(record.origin) && $0.expectation.repeats(next) } : nil
            let (id, delivery): (UUID, HIDConnection.Reservation.Delivery) = previous == nil ? (record.id, .unanswered) : (UUID(), .repeated)
            [held, previous].compacted().forEach { entry in remove(entry) }
            reserve(isObserved ? [.init(id: id, origin: record.origin, target: record.target, expectation: next.observation, delivery: delivery)] : [], at: held?.admission ?? record.admission)
        }
    }

    func candidate(for report: HIDReport, on path: HIDConnection.Expectation.Path, from origin: HIDConnection.Origin) -> HIDConnection.Reservation? {
        let blocked = self[.any(path)]?.values.contains { $0.origin.overlaps(origin) } == true
        let frame = self[.frame(path, report.id, report.wireBytes.count)]
        var matches = frame?.values.lazy.filter { $0.origin.overlaps(origin) && $0.expectation.accepts(report) }.makeIterator()
        switch matches?.next() {
        case let entry? where !blocked && entry.origin.identifies(origin) && matches?.next() == nil && (entry.exchange == nil || entry.origin.connection == origin.connection): return entry
        case .some, nil: return nil
        }
    }

    mutating func settle(_ candidate: HIDConnection.Reservation?) -> HIDConnection.Reservation? {
        let current = candidate.flatMap { self[$0.expectation.firstRoute]?[$0.id] }
        switch current {
        case let record? where !record.delivery.is(\.repeated) && record.expectation.isSingle:
            remove(record)
            return record
        case .some, nil: return nil
        }
    }

    private mutating func remove(_ record: HIDConnection.Reservation) {
        record.expectation.routes.forEach { route in
            self[route]?[record.id] = nil
            self[route] = self[route]?.isEmpty == true ? nil : self[route]
        }
    }
}
