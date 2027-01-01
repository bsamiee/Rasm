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
            case coreHID(SuspendingClock.Instant)
            case ioKit(UInt64)

            static let timebase = mach_timebase_info_data_t.current.map { (numerator: $0.numer, denominator: $0.denom) }

            public func uptime() -> Duration? { uptime(timebase: Self.timebase) }

            public func uptime(timebase: (numerator: UInt32, denominator: UInt32)?) -> Duration? {
                switch (self, timebase) {
                case (.coreHID(let instant), _): SuspendingClock().systemEpoch.duration(to: instant)
                case (.ioKit(let ticks), let ratio?) where ticks != 0: mach_timebase_info_data_t(numer: ratio.numerator, denom: ratio.denominator).duration(to: ticks)
                default: nil
                }
            }

            public func duration(to end: Self) -> Duration? { duration(to: end, timebase: Self.timebase) }

            public func duration(to end: Self, timebase: (numerator: UInt32, denominator: UInt32)?) -> Duration? {
                switch (self, end, timebase) {
                case (.coreHID(let start), .coreHID(let finish), _): start.duration(to: finish)
                case (.ioKit(let start), .ioKit(let finish), let ratio?) where start != 0 && finish != 0:
                    mach_timebase_info_data_t(numer: ratio.numerator, denom: ratio.denominator).duration(from: start, to: finish)
                default: nil
                }
            }
        }

        public enum Input: Sendable {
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
            let timebase: (numerator: UInt32, denominator: UInt32)?
            let series: UInt64
            let reversed: UInt64?

            init(_ source: Source, _ stamp: Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, ordinal: UInt64, after previous: Self?) {
                let isComparable = previous?.timebase?.numerator == timebase?.numerator && previous?.timebase?.denominator == timebase?.denominator
                let elapsed = isComparable ? previous?.stamp.duration(to: stamp, timebase: timebase) : nil
                (self.source, self.stamp, self.ordinal, self.timebase) = (source, stamp, ordinal, timebase)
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
        public let timebase: (numerator: UInt32, denominator: UInt32)?
        let timing: Timing?

        public func duration(to end: Self) -> Duration? {
            switch (timing, end.timing) {
            case (let start?, let finish?)
            where connectionID == end.connectionID && ordinal < end.ordinal && start.source == finish.source && (start.series == finish.series || finish.reversed == ordinal):
                start.stamp.duration(to: finish.stamp, timebase: timebase)
            default: nil
            }
        }
    }

    struct Receipt: Sendable {
        let ordinal: UInt64
        fileprivate let position: Int?
        let receivedAt: ContinuousClock.Instant
        fileprivate let origin: Origin
        fileprivate let replies: [Route: [UUID: Reservation]]
    }

    struct Capture: Sendable {
        enum Arrival: Sendable {
            case report(HIDReport, HIDReportID?, Event.Timestamp, (numerator: UInt32, denominator: UInt32)?)
            case elements([Value])
        }

        var selection: Selection?
        var buffer = Deque<Event>()
        var claimed = false
        var signal: Deferred<Void, Never>?
        var lastAccessChange: Event?
        private(set) var ordinal: UInt64 = 0
        var timing: [Event.Source: Event.Timing] = [:]
        var arrivals = SerialQueue<(Receipt, Result<Arrival, DeviceError>)>()
        fileprivate var pending = 0
        var waiting: Deferred<Void, DeviceError>?

        mutating func discardReceipts() { (arrivals, pending, waiting, timing) = (SerialQueue(), 0, nil, [:]) }

        mutating func next() -> UInt64 {
            ordinal += 1
            return ordinal
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.State {
    fileprivate func current(_ receipt: HIDConnection.Receipt) -> HIDConnection.Receipt? {
        transport != nil && suspended == nil && receipt.position != nil && receipt.ordinal > (capture.lastAccessChange?.ordinal ?? 0) ? receipt : nil
    }

    mutating func revoke(_ targets: Set<HIDConnection.Target>) {
        switch targets.first {
        case nil: return
        case .some:
            endpoint = targets.contains(endpoint) ? HIDConnection.Target(endpoint: endpoint.connectionID) : endpoint
            capture.timing = capture.timing.filter { !targets.contains($0.key.target) }
            claims.revoke(.staleTarget, where: targets.contains)
        }
    }
}

extension HIDConnection {

    // --- [CAPTURE]

    public func events() throws(DeviceError) -> some AsyncSequence<Event, DeviceError> & Sendable {
        try state.withLock { state throws(DeviceError) in
            try DeviceError.require(state.stopped == nil || state.interruption != nil, .closed)
            try DeviceError.require(state.capture.selection != nil, .unsupportedRoute)
            try DeviceError.require(!state.capture.claimed, .busy)
            state.capture.claimed = true
        }
        return Reader<Event, DeviceError>(busy: .busy, read: read) { cancelled in self.stop(cancelled ? .cancelled : nil) }
    }

    private func read() -> Reader<Event, DeviceError>.Read { state.withLock { .init(&$0.capture.buffer, ended: $0.stopped != nil, failure: &$0.interruption, signal: &$0.capture.signal) } }

    func beginReceipt() -> Receipt {
        let (receipt, overflow) = watch.registry.state.withLock { registry in
            state.withLock { state -> (Receipt, (@Sendable () -> Void)?) in
                let now = watch.now()
                let blocked = state.capture.selection.map { state.capture.pending > $0.capacity } == true
                let position = blocked || state.suspended != nil || state.transport == nil ? nil : state.capture.arrivals.reserve()
                state.capture.pending += position == nil ? 0 : 1
                let receipt = Receipt(ordinal: state.capture.next(), position: position, receivedAt: now, origin: Origin(self, state.descriptor), replies: registry.replies)
                return (receipt, blocked ? stop(&state, .inputLost, at: now) : nil)
            }
        }
        overflow?()
        return receipt
    }

    func receive(bytes: Data, id: HIDReportID?, timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)? = nil, receipt: Receipt? = nil) {
        receive(timestamp: timestamp, timebase: timebase, receipt: receipt) { () throws(DeviceError) in
            let descriptor = self.descriptor
            let isStated = id != nil || attachment.key.isCollection || descriptor.wireLength(.input, id: nil) != nil
            let report = try HIDReport(type: .input, id: isStated ? id : bytes.first.flatMap(HIDReportID.init(rawValue:)), wireBytes: bytes)
            try descriptor.require(report)
            return (report, id)
        }
    }

    func receive(timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, receipt: Receipt? = nil, _ decode: () throws(DeviceError) -> (HIDReport, HIDReportID?)) {
        publish(at: receipt ?? beginReceipt()) { () throws(DeviceError) in
            let (report, id) = try decode()
            return .report(report, id, timestamp, timebase)
        }
    }

    func receive(values: [Value]) { publish(at: beginReceipt()) { .elements(values) } }

    private func publish(at first: Receipt, _ decode: () throws(DeviceError) -> Capture.Arrival) {
        var arrival = first.position.map { ($0, (first, Result(catching: decode))) }
        var owns = false
        var waiting: Deferred<Void, DeviceError>?
        while let (receipt, input) = state.withLock({ state -> (Receipt, Result<Capture.Arrival, DeviceError>)? in
            let next = state.current(first) == nil ? nil : state.capture.arrivals.next(&owns, completing: arrival.take())
            state.capture.pending -= next == nil ? 0 : 1
            waiting = state.capture.arrivals.isIdle ? state.capture.waiting.take() : nil
            return next
        }) {
            switch input {
            case .success(.report(let report, let id, let timestamp, let timebase)): commit(report, receivedID: id, timestamp: timestamp, timebase: timebase, receipt: receipt)
            case .success(.elements(let values)):
                let event = Event(connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, input: .elements(values))
                deliver(event) { _ in !values.isEmpty }
            case .failure(let error): state.withLock { state in state.current(receipt).flatMap { stop(&state, error, at: $0.receivedAt) } }?()
            }
        }
        waiting?.resolve()
    }

    private func commit(_ report: HIDReport, receivedID: HIDReportID?, timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, receipt: Receipt) {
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
                    let directory = found.isReply && unreserved ? found.target.flatMap { (state.session as? HIDPP.Session)?.devices[$0] } : nil
                    let source =
                        state.stopped != nil || found.isReply || settled != nil
                        ? nil : found.target.flatMap { target in state.descriptor.application(of: report).map { Event.Source(target: target, application: $0, id: report.id, channel: found.channel) } }
                    let timing = source.map { source in
                        let value = Event.Timing(source, timestamp, timebase: timebase, ordinal: receipt.ordinal, after: state.capture.timing[source])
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
        switch delivery {
        case nil: break
        case (let found, let directory, let timing, let answer)?:
            let unmatched = receipt.replies.unmatchedReply(report, from: receipt.origin, target: found.target, directory: directory)
            let event = Event(
                connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, receivedID: receivedID, target: found.target, expiredTargets: found.expired,
                input: .report(report, timestamp: timestamp, decoded: found.notification), unmatchedReply: unmatched, timebase: timebase, timing: timing)
            answer?.receive(report, in: event)
            interrupt(event.expiredTargets)
            deliver(event) { $0.contains(report.id) }
        }
    }

    private func deliver(_ event: Event, when isSelected: (Selection) -> Bool) {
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
            let event = Event(connectionID: id, ordinal: state.capture.next(), receivedAt: watch.now(), expiredTargets: expired, input: input)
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

    func interrupt(_ targets: Set<Target>) {
        switch targets.first {
        case nil: ()
        case .some: queue.interrupt(.staleTarget) { wait in wait.target.map(targets.contains) == true || wait.subject.map(targets.contains) == true }()
        }
    }
}
