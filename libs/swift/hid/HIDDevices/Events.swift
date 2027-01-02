public import CasePaths
internal import Concurrency
public import CoreHID
internal import Darwin
internal import DequeModule
private import Encoding
public import Foundation
private import MemberwiseInit
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    @MemberwiseInit(.internal, optionalsDefaultNil: true) public struct Event: Sendable {
        public enum Timestamp: Equatable, Sendable {
            @MemberwiseInit(.public) public struct Timebase: Hashable, Sendable {
                public static let current = mach_timebase_info_data_t.current.map { ratio in Self(numerator: ratio.numer, denominator: ratio.denom) }

                public let numerator: UInt32
                public let denominator: UInt32

                fileprivate func duration(from start: UInt64 = 0, to end: UInt64) -> Duration? {
                    end == 0 ? nil : mach_timebase_info_data_t(numer: numerator, denom: denominator).duration(from: start, to: end)
                }
            }

            case coreHID(SuspendingClock.Instant)
            case ioKit(UInt64, Timebase? = .current)

            public func uptime() -> Duration? {
                switch self {
                case .coreHID(let instant): SuspendingClock().systemEpoch.duration(to: instant)
                case .ioKit(let ticks, let timebase): timebase?.duration(to: ticks)
                }
            }

            public func duration(to end: Self) -> Duration? {
                switch (self, end) {
                case (.coreHID(let start), .coreHID(let finish)): start.duration(to: finish)
                case (.ioKit(let start, let timebase), .ioKit(let finish, let other)) where start != 0 && timebase == other: timebase?.duration(from: start, to: finish)
                case (.coreHID, .ioKit), (.ioKit, .coreHID), (.ioKit, .ioKit): nil
                }
            }
        }

        @CasePathable public enum Input: Sendable {
            case report(HIDReport, timestamp: Timestamp, decoded: HIDPP.Event?)
            case elements([Value])
            case seized
            case unseized
        }

        struct Source: Hashable, Sendable {
            let target: Target
            let application: Int?
            let id: HIDReportID?
            let channel: UInt16?
        }

        struct Timing: Sendable {
            let source: Source
            let stamp: Timestamp
            let ordinal: UInt64
            let series: UInt64
            let reversed: UInt64?

            init(_ source: Source, _ stamp: Timestamp, ordinal: UInt64, after previous: Self?) {
                let elapsed = previous?.stamp.duration(to: stamp)
                (self.source, self.stamp, self.ordinal) = (source, stamp, ordinal)
                series = elapsed.flatMap { $0 < .zero ? nil : previous?.series } ?? ordinal
                reversed = elapsed.flatMap { $0 < .zero ? previous?.ordinal : nil }
            }
        }

        public let connectionID: Tagged<HIDConnection, UUID>
        public let ordinal: UInt64
        public let receivedAt: ContinuousClock.Instant
        public let receivedID: HIDReportID?
        public let target: Target?
        @Init(default: []) public let expiredTargets: Set<Target>
        public let input: Input
        public let unmatchedReply: HIDPP.Reply?
        let timing: Timing?

        public var notification: HIDPP.Event? {
            switch input {
            case .report(_, _, let decoded): decoded
            case .elements, .seized, .unseized: nil
            }
        }

        public var uptime: Duration? {
            switch input {
            case .report(_, let timestamp, _): timestamp.uptime()
            case .elements(let values): values.last?.timestamp.uptime()
            case .seized, .unseized: nil
            }
        }

        public func duration(to end: Self) -> Duration? {
            switch (timing, end.timing) {
            case (let start?, let finish?)
            where connectionID == end.connectionID && ordinal < end.ordinal && start.source == finish.source && (start.series == finish.series || finish.reversed == ordinal):
                start.stamp.duration(to: finish.stamp)
            case (.some, .some), (nil, _), (_, nil): nil
            }
        }
    }

    struct BufferedReport: Sendable {
        let receivedAt: ContinuousClock.Instant
        let admission: UInt64
        let ordinal: UInt64
    }

    struct Receipt: Sendable {
        let ordinal: UInt64
        fileprivate let position: Int?
        let receivedAt: ContinuousClock.Instant
        fileprivate let origin: Origin
        fileprivate let replies: [Route: [UUID: Reservation]]
    }

    private struct Delivery: Sendable {
        let report: HIDReport
        let event: Event
        let answer: Reservation?
        let notices: Broadcast<Event>?

        func perform(on connection: HIDConnection) {
            answer?.receive(report, in: event)
            connection.interrupt(event.expiredTargets)
            connection.deliver(event) { selection in selection.contains(report.id) }
            notices?.yield(event)
        }
    }

    struct Capture: Sendable {
        enum Arrival: Sendable {
            case report(HIDReport, HIDReportID?, Event.Timestamp)
            case elements([Value])
        }

        var selection: Selection?
        var buffer = Deque<Event>()
        var isClaimed = false
        var signal: Deferred<Void, Never>?
        var lastAccessChange: Event?
        var timing: [Event.Source: Event.Timing] = [:]
        var arrivals = SerialQueue<(Receipt, Result<Arrival, DeviceError>)>()
        fileprivate var pending = 0
        var waiting: Deferred<Void, DeviceError>?

        func isIdle(on connection: HIDConnection) -> Bool { pending == 0 && arrivals.isIdle && connection.buffered.load(ordering: .sequentiallyConsistent) == 0 }

        mutating func discardReceipts() { (arrivals, pending, waiting, timing) = (SerialQueue(), 0, nil, [:]) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.State {
    fileprivate func current(_ receipt: HIDConnection.Receipt) -> HIDConnection.Receipt? {
        transport != nil && suspended == nil && receipt.position != nil && receipt.ordinal > (capture.lastAccessChange?.ordinal ?? 0) ? receipt : nil
    }

    mutating func revoke(_ targets: Set<HIDConnection.Target>) {
        targets.forEach { target in
            endpoint = endpoint == target ? HIDConnection.Target(endpoint: endpoint.connectionID) : endpoint
            capture.timing = capture.timing.filter { $0.key.target != target }
            hidpp?.claims.revoke(.staleTarget) { $0 == target }
        }
    }
}

extension HIDConnection {

    // --- [CAPTURE]

    public func events() throws(DeviceError) -> some AsyncSequence<Event, DeviceError> & Sendable {
        try state.withLock { state throws(DeviceError) in
            try DeviceError.require(state.stopped == nil || state.interruption != nil, .closed)
            try DeviceError.require(state.capture.selection != nil, .unsupportedRoute)
            try DeviceError.require(!state.capture.isClaimed, .busy)
            state.capture.isClaimed = true
        }
        return Reader<Event, DeviceError>(busy: .busy, read: read) { cancelled in self.stop(cancelled ? .cancelled : nil) }
    }

    private func read() -> Reader<Event, DeviceError>.Read { state.withLock { .init(&$0.capture.buffer, ended: $0.stopped != nil, failure: &$0.interruption, signal: &$0.capture.signal) } }

    func bufferReport(at instant: ContinuousClock.Instant) -> BufferedReport {
        buffered.wrappingAdd(1, ordering: .sequentiallyConsistent)
        return BufferedReport(receivedAt: instant, admission: watch.registry.admissions.load(ordering: .sequentiallyConsistent), ordinal: ordinal.wrappingAdd(1, ordering: .releasing).newValue)
    }

    func beginReceipt(_ queued: BufferedReport? = nil) -> Receipt {
        let (receipt, overflow) = watch.registry.state.withLock { registry in
            state.withLock { state -> (Receipt, (@Sendable () -> Void)?) in
                let now = queued?.receivedAt ?? watch.now()
                let blocked = state.capture.selection.map { state.capture.pending > $0.capacity } == true
                let position = state.suspended == nil && state.transport != nil && !blocked ? state.capture.arrivals.reserve() : nil
                state.capture.pending += position == nil ? 0 : 1
                let replies =
                    switch queued {
                    case let report? where report.admission != watch.registry.admissions.load(ordering: .acquiring):
                        registry.replies.mapValues { bucket in bucket.filter { $0.value.admission <= report.admission } }
                    default: registry.replies
                    }
                let order = queued?.ordinal ?? ordinal.wrappingAdd(1, ordering: .releasing).newValue
                buffered.wrappingSubtract(queued == nil ? 0 : 1, ordering: .sequentiallyConsistent)
                let receipt = Receipt(ordinal: order, position: position, receivedAt: now, origin: Origin(self, state.descriptor), replies: replies)
                return (receipt, blocked ? stop(&state, .inputLost, at: now) : nil)
            }
        }
        overflow?()
        return receipt
    }

    func receive(bytes: Data, id: HIDReportID?, timestamp: Event.Timestamp, receipt: Receipt? = nil) {
        receive(timestamp: timestamp, receipt: receipt) { () throws(DeviceError) in
            let descriptor = self.descriptor
            let isStated = id != nil || attachment.key.isCollection || descriptor.wireLength(.input, id: nil) != nil
            let report = try HIDReport(type: .input, id: isStated ? id : bytes.first.flatMap(HIDReportID.init(rawValue:)), wireBytes: bytes)
            try descriptor.require(report)
            return (report, id)
        }
    }

    func receive(timestamp: Event.Timestamp, receipt: Receipt? = nil, _ decode: () throws(DeviceError) -> (HIDReport, HIDReportID?)) {
        publish(at: receipt ?? beginReceipt()) { () throws(DeviceError) in
            let (report, id) = try decode()
            return .report(report, id, timestamp)
        }
    }

    func receive(values: [Value]) { receive { values } }

    func receive(_ decode: () throws(DeviceError) -> [Value]) { publish(at: beginReceipt()) { () throws(DeviceError) in .elements(try decode()) } }

    private func publish(at first: Receipt, _ decode: () throws(DeviceError) -> Capture.Arrival) {
        var arrival = first.position.map { ($0, (first, Result(catching: decode))) }
        var owns = false
        var waiting: Deferred<Void, DeviceError>?
        while let (receipt, input) = state.withLock({ state -> (Receipt, Result<Capture.Arrival, DeviceError>)? in
            let next = state.current(first) == nil ? nil : state.capture.arrivals.next(&owns, completing: arrival.take())
            state.capture.pending -= next == nil ? 0 : 1
            waiting = state.capture.isIdle(on: self) ? state.capture.waiting.take() : nil
            return next
        }) {
            switch input {
            case .success(.report(let report, let id, let timestamp)): commit(report, receivedID: id, timestamp: timestamp, receipt: receipt)
            case .success(.elements(let values)):
                let event = Event(connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, input: .elements(values))
                deliver(event) { _ in !values.isEmpty }
            case .failure(let error): state.withLock { state in state.current(receipt).flatMap { stop(&state, error, at: $0.receivedAt) } }?()
            }
        }
        waiting?.resolve()
    }

    private func commit(_ report: HIDReport, receivedID: HIDReportID?, timestamp: Event.Timestamp, receipt: Receipt) {
        let candidate = receipt.replies.candidate(for: report, on: .interrupt, from: receipt.origin)
        let frame = Route.frame(.interrupt, report.id, report.wireBytes.count)
        let sample: Reservation? = receipt.replies[frame]?.values.first { record in record.expectation.isSample && record.origin.connection == id && record.expectation.accepts(report) }
        let unreserved = candidate == nil && sample == nil
        func classify(_ settle: (Bool) -> (Reservation?, Reservation?)) -> (Classification, HIDPP.Directory?, Event.Timing?, Reservation?)? {
            state.withLock { state in
                state.current(receipt).map { receipt in
                    var found = state.session?.receive(report, at: state.endpoint) ?? Classification(target: state.endpoint)
                    let (settled, answer) = settle(found.channel == nil || found.isReply)
                    found.target = settled?.target ?? found.target
                    let directory = found.isReply && unreserved ? found.target.flatMap { state.hidpp?.devices[$0] } : nil
                    let source =
                        state.stopped != nil || found.isReply || settled != nil
                        ? nil : found.target.flatMap { target in state.descriptor.application(of: report).map { Event.Source(target: target, application: $0, id: report.id, channel: found.channel) } }
                    let timing = source.map { source in
                        let value = Event.Timing(source, timestamp, ordinal: receipt.ordinal, after: state.capture.timing[source])
                        state.capture.timing[source] = value
                        return value
                    }
                    state.revoke(found.expired)
                    return (found, directory, timing, answer)
                }
            }
        }
        let delivery =
            unreserved
            ? classify { _ in (nil, nil) }
            : watch.registry.state.withLock { registry in
                classify { acceptsReply in
                    let settled = acceptsReply ? registry.replies.settle(candidate) : nil
                    return (settled, settled?.expectation.isRequired == true ? settled : sample.flatMap { registry.replies[frame]?[$0.id] })
                }
            }
        delivery.map { found, directory, timing, answer -> Delivery in
            let unmatched = receipt.replies.unmatchedReply(report, from: receipt.origin, target: found.target, directory: directory)
            let event = Event(
                connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, receivedID: receivedID, target: found.target, expiredTargets: found.expired,
                input: .report(report, timestamp: timestamp, decoded: found.notification), unmatchedReply: unmatched, timing: timing)
            return Delivery(report: report, event: event, answer: answer, notices: found.notification.map { _ in notices })
        }?.perform(on: self)
    }

    fileprivate func deliver(_ event: Event, when isSelected: (Selection) -> Bool) {
        let (end, signal) = state.withLock { state -> ((@Sendable () -> Void)?, Deferred<Void, Never>?) in
            let capacity = state.capture.selection.flatMap { state.stopped == nil && isSelected($0) ? $0.capacity : nil }
            switch capacity {
            case nil: return (nil, nil)
            case let capacity? where state.capture.buffer.count == capacity: return (stop(&state, .inputLost, at: event.receivedAt), nil)
            case .some:
                state.capture.buffer.append(event)
                return (nil, state.capture.signal.take())
            }
        }
        end?()
        signal?.resolve()
    }

    // --- [ACCESS]

    func seized() { changeAccess(.seized, replacement: nil) }
    func unseized(descriptor: Descriptor, elements: [Element], transport: Transport) { changeAccess(.unseized, replacement: (descriptor, elements, transport)) }

    private func changeAccess(_ input: Event.Input, replacement: (descriptor: Descriptor, elements: [Element], transport: Transport)?) {
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            let expired: Set<Target> = state.suspended == nil ? state.session?.targets.union([state.endpoint]) ?? [state.endpoint] : []
            let event = Event(connectionID: id, ordinal: ordinal.wrappingAdd(1, ordering: .releasing).newValue, receivedAt: watch.now(), expiredTargets: expired, input: input)
            let reason = DeviceError.accessChanged(event)
            switch (state.stopped, state.capture.selection) {
            case (.some, _): return state.suspended == nil ? stop(&state, reason, at: event.receivedAt) : nil
            case (nil, .some):
                state.capture.lastAccessChange = event
                state.suspended = reason
                return stop(&state, reason, at: event.receivedAt)
            case (nil, nil):
                state.capture.lastAccessChange = event
                state.capture.discardReceipts()
                state.suspended = replacement == nil ? reason : nil
                (state.descriptor, state.transport) = (replacement?.descriptor ?? state.descriptor, replacement?.transport ?? state.transport)
                (state.elements, state.endpoint, state.session) = (replacement?.elements ?? [], Target(endpoint: id), Self.session(for: state.descriptor))
                return queue.interrupt(reason) { _ in true }
            }
        }
        notify?()
    }

    func interrupt(_ targets: Set<Target>) { queue.interrupt(.staleTarget, of: targets) }
}
