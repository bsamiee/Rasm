internal import Algorithms
private import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import CoreHID
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarMeasurements
internal import IdentifiedCollections
internal import Pointer
internal import Synchronization
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct Reports: Sendable {
    enum Packet: Sendable {
        case input(Device.ID, HIDConnection.Event)
        case interrupted(HIDConnection.ID, DeviceError)
    }

    var samples: [Capture.Input] = []
    var failures: [UUID: [String]] = [:]
    var unsupported = 0

    var inputs: [Capture.Input] {
        let raw = samples.lazy.filter { $0.source.channel != .elements }
        let packets = Dictionary(grouping: raw, by: \.time)
        return samples.filter { input -> Bool in
            let duplicate =
                input.source.channel == .elements
                && packets[input.time, default: []].contains { other in
                    other.source.connection == input.source.connection && other.device == input.device && other.counts == input.counts && other.wheel == input.wheel
                }
            return !duplicate
        }
    }

    @concurrent static func listen(
        _ reports: AsyncStream<(id: Device.ID, event: HIDConnection.Event)>, _ failures: AsyncStream<(connectionID: HIDConnection.ID, error: DeviceError)>, devices: IdentifiedArrayOf<Device>,
        for duration: Duration
    ) async throws(any Error) -> Self {
        let connections = Set(devices.lazy.flatMap { $0.interfaces.values.map(\.connectionID) })
        let inputs = reports.map { @Sendable packet in Packet.input(packet.id, packet.event) }
        let errors = failures.map { @Sendable failure in Packet.interrupted(failure.connectionID, failure.error) }
        let result = try await withThrowingTaskGroup(of: Self.self) { group in
            group.addTask {
                await merge(inputs, errors).reduce(into: Self()) { records, packet in
                    switch packet {
                    case .input(let id, let event):
                        switch devices[id: id].map({ $0.samples(event) }) {
                        case .some(let samples?): records.samples.append(contentsOf: samples)
                        case .some(nil): records.unsupported += 1
                        case nil: break
                        }
                    case .interrupted(let id, let error) where connections.contains(id):
                        let message = error == .inputLost ? "Input lost. The dropped report count is unknown." : error.localizedDescription
                        records.failures[id.rawValue, default: []].append(message)
                    default: break
                    }
                }
            }
            try await Task.sleep(for: duration, clock: .continuous)
            group.cancelAll()
            return try await Archive.MeasurementError.require(group.next(), or: .missing("report stream"))
        }
        try Task.checkCancellation()
        return Self(samples: result.inputs, failures: result.failures, unsupported: result.unsupported)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Capture {
    @MainActor static func measure(in session: Session, id: UUID, seconds: Double) async throws(any Error) -> Capture {
        try Archive.MeasurementError.require(seconds > 0 && seconds < Experiment.budget / .seconds(1), .limit)
        let devices = session.devices
        let readings = session.motion.readings
        let pointing = devices.all.filter { $0.isPointing && $0.isConnected }
        let instruments = pointing.map { $0.instrument(readings[$0.id]) }
        let displays = Display.screens().map(\.configuration)
        let senders = Set(devices.all.flatMap(\.serviceIDs))
        let owners = Dictionary(uniqueKeysWithValues: senders.compactMap { sender in devices.device(for: sender).map { (sender, $0.rawValue) } })
        let output = Mutex((events: [Output](), interruptions: [Experiment.Stage: Int]()))
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let taps = try Experiment.Stage.allCases.map { stage in
            let location: CGEventTapLocation =
                switch stage {
                case .hid: .cghidEventTap
                case .session: .cgSessionEventTap
                case .annotated: .cgAnnotatedSessionEventTap
                }
            return try EventTap(
                .location(location), eventsOfInterest: CGEventMask(events.rawValue), placement: stage == .annotated ? .tailAppendEventTap : .headInsertEventTap, options: .listenOnly, enabled: false
            ) { tap, type, event in
                switch type {
                case .tapDisabledByTimeout, .tapDisabledByUserInput:
                    output.withLock { $0.interruptions[stage, default: 0] += 1 }
                    tap.isEnabled = true
                default:
                    let sender = event.senderID
                    let position = event.location
                    let entry = Output(
                        stage: stage, time: event.uptime(), sender: sender, device: sender.flatMap { owners[$0] }, location: SIMD2(position.x, position.y),
                        delta: SIMD2(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY)), scroll: WheelEvent.Quartz(event))
                    output.withLock { $0.events.append(entry) }
                }
                return event
            }
        }
        let reports = devices.reports()
        let failures = devices.reportFailures()
        let date = Date.now
        func collect() async throws(any Error) -> Reports {
            defer { taps.forEach { $0.invalidate() } }
            taps.forEach { $0.isEnabled = true }
            try Archive.MeasurementError.require(taps.allSatisfy(\.isEnabled), .missing("active event taps"))
            return try await Reports.listen(reports, failures, devices: pointing, for: .seconds(seconds))
        }
        let records = try await collect()
        let recorded = output.withLock { $0 }
        try Archive.MeasurementError.require(!records.samples.isEmpty || !recorded.events.isEmpty || records.unsupported > 0 || !records.failures.isEmpty, .missing("pointing activity during capture"))
        return Capture(
            id: id, date: date, displays: displays, inputs: records.samples, outputs: recorded.events, devices: instruments, clean: taps.allSatisfy { !$0.isEnabled }, reportFailures: records.failures,
            unsupported: records.unsupported, interruptions: recorded.interruptions)
    }
}

nonisolated extension Device {
    var modelKey: String? { model.map { Instrument.model(vendor: $0.vendorID, product: $0.productID) } }

    fileprivate func instrument(_ reading: Motion.Reading?) -> Instrument {
        func transfer<Value>(_ load: () throws(PointerError) -> Value?) -> (value: Value?, issue: String?) {
            do throws(PointerError) { return (try load(), nil) } catch { return (nil, error.localizedDescription) }
        }
        let tracking = transfer { () throws(PointerError) in try reading?.tracking?.pointerTransfer() }
        let vertical = transfer { () throws(PointerError) in try reading?.scrolling?.wheelTransfer(along: .vertical) }
        let horizontal = transfer { () throws(PointerError) in try reading?.scrolling?.wheelTransfer(along: .horizontal) }
        let errors: [Experiment.Route: String?] = [.tracking: tracking.issue, .scrolling: vertical.issue ?? horizontal.issue]
        return Instrument(
            id: id.rawValue, name: name, model: modelKey, sensor: reading?.calibration, tracking: tracking.value, scrolling: vertical.value, horizontal: horizontal.value,
            pointsPerLine: Motion.pointsPerLine, minimumLines: Motion.minimumLines, unavailable: errors.compactMapValues(\.self), fineStepsPerNotch: reading?.fineStepsPerNotch,
            defaultDPI: reading?.defaultDPI)
    }

    fileprivate func samples(_ event: HIDConnection.Event) -> [Capture.Input]? {
        let axes: Set<HIDUsage> = [.genericDesktop(.x), .genericDesktop(.y), .genericDesktop(.wheel), .consumer(.acPan)]
        let connection = event.connectionID
        func sample(
            _ timestamp: HIDConnection.Event.Timestamp, _ channel: Capture.Input.Source.Channel, _ counts: SIMD2<Int64>, _ wheel: SIMD2<Int64>, packet: HIDReport? = nil, address: UInt8? = nil
        ) -> [Capture.Input]? {
            let time = timestamp.uptime(timebase: event.timebase) ?? timestamp.uptime()
            let source = Capture.Input.Source(connection: connection.rawValue, channel: channel, reportID: event.receivedID?.rawValue ?? packet?.id?.rawValue, address: address)
            return time.map { instant in
                counts == .zero && wheel == .zero ? [] : [Capture.Input(device: id.rawValue, source: source, time: instant, counts: counts, wheel: wheel, report: packet?.wireBytes)]
            }
        }
        func relative(_ stamp: HIDConnection.Event.Timestamp, _ values: [(HIDUsage, Int64)], channel: Capture.Input.Source.Channel, packet: HIDReport? = nil) -> [Capture.Input]? {
            let decoded = Dictionary(values, uniquingKeysWith: { first, _ in first })
            let counts = SIMD2(decoded[.genericDesktop(.x), default: 0], decoded[.genericDesktop(.y), default: 0])
            let wheel = SIMD2(decoded[.consumer(.acPan), default: 0], decoded[.genericDesktop(.wheel), default: 0])
            return values.count == decoded.count ? sample(stamp, channel, counts, wheel, packet: packet) : nil
        }
        let interface = interfaces.values.first { $0.connectionID == connection && (event.target?.position == nil || $0.position == event.target?.position) }
        switch (event.input, interface) {
        case (.report(let report, let stamp, let decoded), let interface?):
            switch decoded?.kind {
            case .xy(let x, let y): return sample(stamp, .xy, SIMD2(Int64(x), Int64(y)), .zero, packet: report, address: decoded?.address)
            case .wheel(let movement): return sample(stamp, .wheel, .zero, SIMD2(Int64(movement.horizontal ?? 0), Int64(movement.vertical)), packet: report, address: decoded?.address)
            case .rawWheel(let movement): return sample(stamp, .rawWheel, .zero, SIMD2(Int64(movement.horizontal ?? 0), Int64(movement.vertical)), packet: report, address: decoded?.address)
            case .thumbwheel(let movement): return sample(stamp, .thumbwheel, .zero, SIMD2(Int64(movement.rotation), 0), packet: report, address: decoded?.address)
            case .some: return []
            case nil:
                let fields = interface.descriptor.fields.filter { $0.type == .input && !$0.isConstant && $0.reportID == report.id }
                let values = fields.filter { $0.isVariable && $0.isRelative }.flatMap { field in
                    (0..<field.count).compactMap { index in field.usage(at: index).flatMap { usage in axes.contains(usage) ? field.value(at: index, in: report).map { (usage, $0) } : nil } }
                }
                let pointing = fields.allSatisfy { field in
                    field.isVariable
                        && (0..<field.count).allSatisfy { index in
                            switch field.usage(at: index) {
                            case .button?: true
                            case let usage?: field.isRelative && axes.contains(usage)
                            case nil: false
                            }
                        }
                }
                return fields.isEmpty ? nil : relative(stamp, values, channel: .relative, packet: pointing ? report : nil)
            }
        case (.elements(let values), let interface?):
            let packets: [[Capture.Input]?] = values.chunked(on: \.timestamp).map { timestamp, packet in
                let changes = packet.compactMap { element in
                    interface.usages[element.id].flatMap { usage in axes.contains(usage) ? element.integerValue.flatMap(Int64.init(exactly:)).map { (usage, $0) } : nil }
                }
                return relative(timestamp, changes, channel: .elements)
            }
            let samples = packets.compactMap(\.self)
            return samples.count == packets.count ? Array(samples.joined()) : nil
        case (.seized, _), (.unseized, _): return []
        default: return nil
        }
    }
}
