internal import Concurrency
private import Encoding
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    struct Origin: Sendable {
        let connection: Tagged<HIDConnection, UUID>
        let model: [UInt32?]
        let serial: String?

        init(_ connection: HIDConnection, _ descriptor: Descriptor) {
            (self.connection, model) = (connection.id, [descriptor.vendorID, descriptor.productID])
            serial = descriptor.serialNumber.flatMap { $0.isEmpty ? nil : $0 }
        }

        func overlaps(_ other: Self) -> Bool { model != other.model || serial == nil || other.serial == nil || serial == other.serial }
        func identifies(_ other: Self) -> Bool { connection == other.connection || serial != nil && serial == other.serial && model == other.model }
    }

    struct Expectation: Sendable {
        enum Path: Sendable {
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
        var isRequired: Bool {
            switch use {
            case .wait, .get: true
            case .sample, .observe: false
            }
        }
        var isSingle: Bool { !alternatives.isEmpty && alternatives.allSatisfy { !$0.mask.isEmpty } }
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
                let matches = alternatives.filter { $0.intersects(reply) }
                return !matches.isEmpty && matches.allSatisfy { $0.isRefusal == reply.isRefusal }
            }
            try DeviceError.require(alternatives.isEmpty || isSingle && isPermitted, .ambiguousReply)
            return alternatives.isEmpty ? Self(use: .wait, alternatives: replies) : Self(use: .wait, alternatives: alternatives, selection: replies, isComplete: isComplete)
        }
    }

    struct Exchange: Sendable {
        let id = UUID()
        let target: Target
        let origin: Origin
        let deadline: ContinuousClock.Instant
        let answer = Deferred<(report: HIDReport, event: Event?), DeviceError>()
    }

    struct Reservation: Identifiable, Sendable {
        let id = UUID()
        let exchange: Exchange
        let expectation: Expectation
        let isRepeated: Bool

        func receive(_ report: HIDReport, in event: Event) {
            exchange.answer.resolve(with: event.receivedAt < exchange.deadline ? expectation.outcome(report).map { ($0, event) } : .failure(.deadline))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDDiscovery.Registry.State {
    func blocks(_ expected: [HIDConnection.Expectation], from origin: HIDConnection.Origin) -> Bool {
        expected.contains { next in next.isRequired && replies.contains { $0.exchange.origin.overlaps(origin) && next.overlaps($0.expectation) } }
    }

    mutating func reserve(_ expected: [HIDConnection.Expectation], for exchange: HIDConnection.Exchange) {
        let earlier = replies.filter { $0.exchange.target == exchange.target }
        replies.removeAll { entry in entry.exchange.target == exchange.target && expected.contains(where: entry.expectation.repeats) }
        replies += expected.map { next in .init(exchange: exchange, expectation: next, isRepeated: earlier.contains { $0.expectation.repeats(next) }) }
    }

    mutating func settle(
        _ report: HIDReport, on path: HIDConnection.Expectation.Path, from origin: HIDConnection.Origin, among candidates: [HIDConnection.Reservation]
    ) -> HIDConnection.Reservation? {
        let matches = candidates.filter { $0.expectation.path == path && $0.exchange.origin.overlaps(origin) && $0.expectation.accepts(report) }
        let match = matches.count == 1 ? matches.first : nil
        let settled = replies.first { $0.id == match?.id && $0.exchange.origin.identifies(origin) && $0.expectation.isSingle && !$0.isRepeated }
        replies.removeAll { $0.id == settled?.id }
        return settled
    }
}
