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

            public func duration(to end: Self) -> Duration? { duration(to: end, timebase: Self.timebase) }

            public func duration(to end: Self, timebase: (numerator: UInt32, denominator: UInt32)?) -> Duration? {
                switch (self, end, timebase) {
                case (.coreHID(let start), .coreHID(let finish), _): start.duration(to: finish)
                case (.ioKit(let start), .ioKit(let finish), let timebase?) where start != 0 && finish != 0:
                    mach_timebase_info_data_t(numer: timebase.numerator, denom: timebase.denominator).nonzero?.duration(forTicks: Int128(finish) - Int128(start))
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
        public let input: Input
        public let timebase: (numerator: UInt32, denominator: UInt32)?
        let timing: Timing?

        public func duration(to end: Self) -> Duration? {
            timing.flatMap { start in
                end.timing.flatMap { finish in
                    connectionID == end.connectionID && ordinal < end.ordinal && start.source == finish.source && (start.series == finish.series || finish.reversed == ordinal)
                        ? start.stamp.duration(to: finish.stamp, timebase: timebase) : nil
                }
            }
        }
    }

    struct Receipt: Sendable {
        let ordinal: UInt64
        let receivedAt: ContinuousClock.Instant
        fileprivate let replies: [Route: [UUID: Reservation]]
    }

    struct Capture: Sendable {
        var selection: Selection?
        final class Buffer: Sendable {
            let events: Mutex<RigidDeque<Event>>

            init(capacity: Int) { events = Mutex(RigidDeque(capacity: capacity)) }
        }

        var buffer: Buffer?
        var claimed = false
        var signal: Deferred<Void, Never>?
        var lastAccessChange: Event?
        private(set) var ordinal: UInt64 = 0
        var timing: [Event.Source: Event.Timing] = [:]
        var arrivals = Deque<UInt64>()
        var pending: [UInt64: @Sendable (HIDConnection) -> Void] = [:]
        var waiting: Deferred<Void, DeviceError>?

        init() {}

        init(_ selection: Selection) {
            self.selection = selection
            buffer = Buffer(capacity: selection.capacity)
        }

        func observes(_ id: UInt8) -> Bool { claimed && HIDReportID(rawValue: id).map { selection?.contains($0) == true } == true }

        mutating func next() -> UInt64 {
            ordinal += 1
            return ordinal
        }

    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    private func read() -> Reader<Event, DeviceError>.Read {
        state.withLock { state in
            switch (state.interruption.take(), state.stopped) {
            case (let error?, _): return .ready(.failure(error))
            case (nil, .some): return .ready(.success(nil))
            case (nil, nil):
                switch state.capture.buffer?.events.withLock({ $0.popFirst() }) {
                case let event?: return .ready(.success(event))
                case nil:
                    let signal = Deferred<Void, Never>()
                    state.capture.signal = signal
                    return .waiting(signal)
                }
            }
        }
    }

    func beginReceipt() -> Receipt {
        watch.registry.state.withLock { registry in
            state.withLock { state in
                let ordinal = state.capture.next()
                state.capture.arrivals.append(ordinal)
                return Receipt(ordinal: ordinal, receivedAt: watch.now(), replies: registry.replies)
            }
        }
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
        let receipt = receipt ?? beginReceipt()
        let result = Result<(HIDReport, HIDReportID?), DeviceError>(catching: decode)
        let commit: @Sendable (HIDConnection) -> Void = { connection in
            switch result {
            case .success(let pair): connection.commit(pair.0, receivedID: pair.1, timestamp: timestamp, timebase: timebase, receipt: receipt)
            case .failure(let error): connection.stop(error)
            }
        }
        let first = state.withLock { state -> UInt64? in
            state.capture.pending[receipt.ordinal] = commit
            return state.capture.arrivals.first == receipt.ordinal ? receipt.ordinal : nil
        }
        var next = first
        while let publish = state.withLock({ state in next.flatMap { state.capture.pending.removeValue(forKey: $0) } }) {
            publish(self)
            let (ready, waiting) = state.withLock { state in
                _ = state.capture.arrivals.popFirst()
                return (state.capture.arrivals.first, state.capture.arrivals.isEmpty ? state.capture.waiting.take() : nil)
            }
            waiting?.resolve()
            next = ready
        }
    }

    private func commit(_ report: HIDReport, receivedID: HIDReportID?, timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, receipt: Receipt) {
        let descriptor = self.descriptor
        let origin = Origin(self, descriptor)
        let candidate = receipt.replies.candidate(for: report, on: .interrupt, from: origin)
        let frame = Route.frame(.interrupt, report.id, report.wireBytes.count)
        let sample: Reservation? = receipt.replies[frame]?.values.first { record in
            record.expectation.isSample && record.origin.connection == id && record.expectation.accepts(report)
        }
        let (event, expired, answered): (Event, Set<Target>, Reservation?) = watch.registry.state.withLock { registry in
            state.withLock { state -> (Event, Set<Target>, Reservation?) in
                let found = state.session?.receive(report, at: state.endpoint) ?? Classification(target: state.endpoint)
                let settled = found.notification == nil ? registry.replies.settle(candidate) : nil
                let target = settled?.target ?? found.target
                let source =
                    state.stopped != nil || found.isReply || settled != nil
                    ? nil : target.flatMap { target in descriptor.application(of: report).map { Event.Source(target: target, application: $0, id: report.id, channel: found.channel) } }
                let timing = source.map { source in
                    let value = Event.Timing(source, timestamp, timebase: timebase, ordinal: receipt.ordinal, after: state.capture.timing[source])
                    state.capture.timing[source] = value
                    return value
                }
                let event = Event(
                    connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, receivedID: receivedID, target: target,
                    input: .report(report, timestamp: timestamp, decoded: found.notification), timebase: timebase, timing: timing)
                return (event, found.expired, settled?.expectation.isRequired == true ? settled : sample)
            }
        }
        answered?.receive(report, in: event)
        revoke(expired)
        deliver(event) { $0.contains(report.id) }
    }

    func receive(values: [Value]) {
        let event = occurrence(.elements(values))
        deliver(event) { _ in !values.isEmpty }
    }

    private func occurrence(_ input: Event.Input) -> Event {
        let receivedAt = watch.now()
        return state.withLock { state in Event(connectionID: id, ordinal: state.capture.next(), receivedAt: receivedAt, input: input) }
    }

    private func deliver(_ event: Event, when isSelected: (Selection) -> Bool) {
        let (end, signal) = state.withLock { state -> ((@Sendable () -> Void)?, Deferred<Void, Never>?) in
            let selected = state.capture.selection.map(isSelected) == true
            let overflow = selected && state.capture.buffer?.events.withLock { $0.pushLast(event) } != nil
            return overflow ? (stop(&state, .inputLost, at: event.receivedAt), nil) : (nil, selected ? state.capture.signal.take() : nil)
        }
        end?()
        signal?.resolve()
    }

    // --- [ACCESS]

    func seized() { changeAccess(.seized, replacement: nil) }
    func unseized(descriptor: Descriptor, elements: [Element], transport: Transport) { changeAccess(.unseized, replacement: (descriptor, elements, transport)) }

    private func changeAccess(_ input: Event.Input, replacement: (descriptor: Descriptor, elements: [Element], transport: Transport)?) {
        let event = occurrence(input)
        let reason = DeviceError.accessChanged(event)
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            switch (state.stopped, state.capture.selection) {
            case (.some, _): return nil
            case (nil, .some):
                state.capture.lastAccessChange = event
                state.suspended = reason
                return stop(&state, reason, at: event.receivedAt)
            case (nil, nil):
                state.capture.lastAccessChange = event
                state.capture.timing = [:]
                state.suspended = replacement == nil ? reason : nil
                (state.descriptor, state.transport) = (replacement?.descriptor ?? state.descriptor, replacement?.transport ?? state.transport)
                (state.elements, state.endpoint, state.session) = (replacement?.elements ?? [], Target(endpoint: id), Self.session(for: state.descriptor))
                return { [queue] in queue.fail(reason) { _ in true } }
            }
        }
        notify?()
    }

    func revoke(_ targets: Set<Target>) {
        switch targets.first {
        case nil: ()
        case .some:
            let now = watch.now()
            let restorations = state.withLock { state in
                state.endpoint = targets.contains(state.endpoint) ? Target(endpoint: id) : state.endpoint
                state.capture.timing = state.capture.timing.filter { !targets.contains($0.key.target) }
                return targets.map { state.claims.release(nil, target: $0, error: .staleTarget, now: now) }
            }
            queue.fail(.staleTarget) { wait in wait.target.map(targets.contains) == true }
            restore(restorations)
        }
    }
}
