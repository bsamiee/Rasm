internal import Concurrency
public import CoreHID
internal import Darwin
private import Encoding
public import Foundation
private import MemberwiseInit
private import Synchronization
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
            case report(HIDReport, timestamp: Timestamp, decoded: (any Notification)?)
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
            let series: UInt64
            let reversed: UInt64?

            init(_ source: Source, _ stamp: Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, ordinal: UInt64, after previous: Event?) {
                let isComparable = previous?.timebase?.numerator == timebase?.numerator && previous?.timebase?.denominator == timebase?.denominator
                let elapsed = isComparable ? previous?.timing?.stamp.duration(to: stamp, timebase: timebase) : nil
                (self.source, self.stamp) = (source, stamp)
                series = elapsed.flatMap { $0 < .zero ? nil : previous?.timing?.series } ?? ordinal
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
        fileprivate let replies: [Reservation]
        fileprivate let committed = Deferred<Void, DeviceError>()
    }

    struct Capture: Sendable {
        var selection: Selection?
        var stream: AsyncStream<Event>?
        var sink: AsyncStream<Event>.Continuation?
        var lastAccessChange: Event?
        private(set) var ordinal: UInt64 = 0
        var timing: [Event.Source: Event] = [:]
        var arrivals: [UInt64: Deferred<Void, DeviceError>] = [:]

        init() {}

        init(_ selection: Selection) {
            let (stream, sink) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingOldest(selection.capacity))
            (self.selection, self.stream, self.sink) = (selection, stream, sink)
        }

        func observes(_ id: UInt8) -> Bool { stream == nil && HIDReportID(rawValue: id).map { selection?.contains($0) == true } == true }

        mutating func next() -> UInt64 {
            ordinal += 1
            return ordinal
        }

        mutating func record(_ event: Event, from source: Event.Source?) { timing.merge(source.map { [$0: event] } ?? [:], uniquingKeysWith: { _, newer in newer }) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    public func events() throws(DeviceError) -> some AsyncSequence<Event, DeviceError> & Sendable {
        let events = try state.withLock { state throws(DeviceError) in
            try DeviceError.require(state.stopped == nil || state.interruption != nil, .closed)
            try DeviceError.require(state.capture.selection != nil, .unsupportedRoute)
            return try DeviceError.require(state.capture.stream.take(), or: .busy)
        }
        return Reader(events, busy: DeviceError.busy) { _ in
            let (interruption, isStopped) = self.state.withLock { ($0.interruption.take(), $0.stopped != nil) }
            return interruption.map(Result.failure) ?? (Task.isCancelled ? .failure(.cancelled) : isStopped ? .success(()) : nil)
        }
    }

    func beginReceipt() -> Receipt {
        let receivedAt = watch.now()
        return watch.registry.state.withLock { registry in
            state.withLock { state in
                let receipt = Receipt(ordinal: state.capture.next(), receivedAt: receivedAt, replies: registry.replies)
                state.capture.arrivals[receipt.ordinal] = receipt.committed
                return receipt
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

    func receive(
        timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, receipt: Receipt? = nil, _ decode: () throws(DeviceError) -> (HIDReport, HIDReportID?)
    ) {
        let receipt = receipt ?? beginReceipt()
        do throws(DeviceError) {
            let (report, receivedID) = try decode()
            commit(report, receivedID: receivedID, timestamp: timestamp, timebase: timebase, receipt: receipt)
        } catch { stop(error) }
        state.withLock { $0.capture.arrivals[receipt.ordinal] = nil }
        receipt.committed.resolve()
    }

    private func commit(_ report: HIDReport, receivedID: HIDReportID?, timestamp: Event.Timestamp, timebase: (numerator: UInt32, denominator: UInt32)?, receipt: Receipt) {
        let descriptor = self.descriptor
        let origin = Origin(self, descriptor)
        let (event, expired, answered) = watch.registry.state.withLock { registry in
            state.withLock { state -> (Event, Set<Target>, Reservation?) in
                let found = state.session?.receive(report, at: state.endpoint) ?? Classification(target: state.endpoint)
                let settled = found.notification == nil ? registry.settle(report, on: .interrupt, from: origin, among: receipt.replies) : nil
                let sample = receipt.replies.first { $0.expectation.isSample && $0.exchange.origin.connection == id && $0.expectation.accepts(report) }
                let target = settled?.exchange.target ?? found.target
                let source = found.isReply ? nil : target.flatMap { target in
                    descriptor.application(of: report).map { Event.Source(target: target, application: $0, id: report.id, channel: found.channel) }
                }
                let timing = source.map { Event.Timing($0, timestamp, timebase: timebase, ordinal: receipt.ordinal, after: state.capture.timing[$0]) }
                let event = Event(
                    connectionID: id, ordinal: receipt.ordinal, receivedAt: receipt.receivedAt, receivedID: receivedID, target: target,
                    input: .report(report, timestamp: timestamp, decoded: found.notification), timebase: timebase, timing: timing)
                state.capture.record(event, from: source)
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
        return state.withLock { state in
            Event(connectionID: id, ordinal: state.capture.next(), receivedAt: receivedAt, input: input)
        }
    }

    private func deliver(_ event: Event, when isSelected: (Selection) -> Bool) {
        let sink = state.withLock { $0.capture.selection.map(isSelected) == true ? $0.capture.sink : nil }
        switch sink?.yield(event) {
        case .dropped?: stop(.inputLost)
        default: ()
        }
    }

    // --- [ACCESS]

    func seized() { changeAccess(.seized, replacement: nil) }

    func unseized(descriptor: Descriptor, elements: [Element], transport: Transport) { changeAccess(.unseized, replacement: (descriptor, elements, transport)) }

    private func changeAccess(_ input: Event.Input, replacement: (descriptor: Descriptor, elements: [Element], transport: Transport)?) {
        let event = occurrence(input)
        let selection = state.withLock { state in
            state.capture.lastAccessChange = state.stopped == nil ? event : state.capture.lastAccessChange
            state.capture.timing = [:]
            state.suspended = replacement == nil ? .accessChanged(event) : nil
            (state.descriptor, state.transport) = (replacement?.descriptor ?? state.descriptor, replacement?.transport ?? state.transport)
            (state.elements, state.endpoint, state.session) = (replacement?.elements ?? [], Target(endpoint: id), Self.session(for: state.descriptor))
            return state.capture.selection
        }
        queue.fail(.accessChanged(event)) { _ in true }
        switch selection {
        case .some: stop(.accessChanged(event))
        case nil: ()
        }
    }

    func revoke(_ targets: Set<Target>) {
        let now = watch.now()
        let restorations = state.withLock { state in
            state.endpoint = targets.contains(state.endpoint) ? Target(endpoint: id) : state.endpoint
            state.capture.timing = state.capture.timing.filter { !targets.contains($0.key.target) }
            return targets.compactMap { state.session?.end($0, error: .staleTarget, closing: false, at: now) }
        }
        queue.fail(.staleTarget) { wait in wait.target.map(targets.contains) == true }
        restore(restorations)
    }
}
