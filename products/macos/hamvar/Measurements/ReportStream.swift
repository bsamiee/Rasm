private import AsyncAlgorithms
internal import Automation
private import Desktop
private import Encoding
internal import Foundation
private import HIDDevices
private import IdentifiedCollections
private import Pointer
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct ReportStream: Sendable {
    enum Packet: Sendable {
        case input(Device.ID, HIDConnection.Event)
        case interrupted(HIDConnection.ID, DeviceError)
    }

    private let devices: Set<Device.ID>
    private var decoders: [HIDConnection.ID: MotionDecoder]
    private var samples: [InputCapture.Input] = []
    private var failures: [UUID: [InputCapture.Issue]] = [:]
    private var unsupported = 0

    init(from pointing: IdentifiedArrayOf<Device>, decoding decoders: [HIDConnection.ID: MotionDecoder]) {
        let connections = Set(pointing.lazy.flatMap { $0.descriptors.keys })
        devices = Set(pointing.lazy.map(\.id))
        self.decoders = decoders.filter { id, _ in connections.contains(id) }
        failures = Dictionary(uniqueKeysWithValues: connections.map { ($0.rawValue, []) })
    }

    @concurrent func listening(
        to reports: AsyncStream<(id: Device.ID, event: HIDConnection.Event)>, _ interruptions: AsyncStream<(connectionID: HIDConnection.ID, error: DeviceError)>, for duration: Duration
    ) async throws(any Error) -> InputCapture.Reports {
        let inputs = reports.filter { @Sendable [devices] packet in devices.contains(packet.id) }.map { @Sendable packet in Packet.input(packet.id, packet.event) }
        let errors = interruptions.map { @Sendable failure in Packet.interrupted(failure.connectionID, failure.error) }
        let result = try await withThrowingTaskGroup(of: Self.self) { group in
            group.addTask { await merge(inputs, errors).reduce(into: self) { records, packet in records.receive(packet) } }
            try await Task.sleep(for: duration, clock: .continuous)
            group.cancelAll()
            return try await InputCapture.Failure.require(group.next(), or: .missingReports)
        }
        try Task.checkCancellation()
        return .init(samples: result.samples, failures: result.failures.filter { !$0.value.isEmpty }, unsupported: result.unsupported)
    }

    private mutating func receive(_ packet: Packet) {
        switch packet {
        case .input(let id, let event): do throws(DeviceError) { samples += try inputs(in: event, from: id) } catch { unsupported += 1 }
        case .interrupted(let id, let error): failures[id.rawValue]?.append(.init(error))
        }
    }

    private mutating func inputs(in event: HIDConnection.Event, from id: Device.ID) throws(DeviceError) -> [InputCapture.Input] {
        let channel: InputCapture.Input.Source.Channel =
            switch (event.input, event.notification?.kind) {
            case (.elements, _): .elements
            case (_, .xy): .xy
            case (_, .rawWheel): .rawWheel
            case (_, .thumbwheel): .thumbwheel
            case (_, .wheel): .wheel
            default: .relative
            }
        return try decoders[event.connectionID]?.decode(event.input).map { sample in
            let source = InputCapture.Input.Source(
                connection: event.connectionID.rawValue, channel: channel, reportID: event.receivedID?.rawValue ?? sample.report?.id?.rawValue, address: event.notification?.address)
            return InputCapture.Input(device: id.rawValue, source: source, time: sample.timestamp, counts: sample.pointer, wheel: SIMD3(sample.wheel, 0), report: sample.report?.wireBytes)
        } ?? []
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputCapture {
    @MainActor static func measure(in session: Session, id: UUID, duration: Duration) async throws(any Error) -> Self {
        let devices = session.devices
        let readings = session.motion.readings
        let pointing = devices.all.filter { $0.isPointing && $0.isConnected }
        let owners = devices.serviceOwners.mapValues(\.rawValue)
        let source = ReportStream(from: pointing, decoding: devices.decoders)
        let reports = devices.events.stream()
        let failures = devices.failures.stream()
        return try await record(id: id, displays: Display.screens().map(\.configuration), devices: pointing.map { $0.measurement(readings[$0.id]) }, owners: owners, capacity: devices.timing.capacity)
        { try await source.listening(to: reports, failures, for: duration) }
    }
}
