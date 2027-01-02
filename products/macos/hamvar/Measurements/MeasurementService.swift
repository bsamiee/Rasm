internal import Automation
private import Concurrency
private import Desktop
private import Encoding
private import Files
private import Foundation
private import HamvarCommand
private import Hosting
private import IdentifiedCollections
private import JSONRPC
private import Pointer
private import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    @concurrent nonisolated func serveMeasurements() async {
        do {
            let state = AppIdentity.current.state
            try state.createDirectory()
            let archive = try Experiment.archive(in: state)
            try await Experiment.method.serve(on: Experiment.transport(in: state), configuration: Experiment.configuration, clock: ContinuousClock()) { operation async throws(MeasurementError) in
                try await Task.withDeadline(in: Experiment.budget, clock: ContinuousClock(), or: MeasurementError.input(.timeLimit)) { () async throws(MeasurementError) in
                    try await operation.perform(in: self, archive: archive)
                }
            }
        } catch { await report(error) }
    }
}

extension Experiment {
    fileprivate func perform(in session: Session, archive: InputArchive) async throws(MeasurementError) -> Report {
        try await MeasurementError.catching {
            let id = UUID()
            let motion = session.motion
            switch self {
            case .read(let query):
                let devices = session.devices.all.map { $0.measurement(motion.readings[$0.id]) }
                return try await .read(archive.inventory(query, devices: devices, displays: Display.screens().map(\.configuration), pointsPerLine: Motion.pointsPerLine))
            case .capture(let duration):
                try InputCapture.Failure.require(duration > .zero && duration < Self.budget, .timeLimit)
                let capture = try await motion.withSuspendedWrites { try await InputCapture.measure(in: session, id: id, duration: duration) }
                return try await .capture(archive.record(capture))
            case .drive(let plan): return try await motion.withSuspendedWrites { try await plan.drive(id: id) }
            case .replay(let stream):
                let (source, recording) = try await stream.load(from: archive)
                let result = try await motion.withSuspendedWrites {
                    try await ScrollMeasurement.measure(
                        recording, mirroring: [[], [.horizontal, .vertical]], tag: Motion.tag, pointsPerLine: Motion.pointsPerLine, within: Self.budget, clock: SuspendingClock())
                }
                return .replay(id: id, source: source, result: result)
            case .probe(let subject, let axis, let device, let index, let curve):
                let key = try InputCapture.Failure.require(device.map { Device.ID(rawValue: $0) } ?? motion.active, or: .missingDevice)
                return try await motion.withSuspendedWrites {
                    let filter = try InputCapture.Failure.require(motion.readings[key]?.response.live(subject), or: .missingTransfer(subject))
                    return try await .probe(archive.probe(id: id, device: key.rawValue, filter: filter, axis: axis, index: index, curve: curve))
                }
            }
        }
    }
}

extension Device {
    func measurement(_ reading: Motion.Reading?) -> InputCapture.Device {
        InputCapture.Device(id: id.rawValue, name: name, model: entry.model, isConnected: entry.isConnected, batteries: batteries, response: reading?.response, pointsPerLine: Motion.pointsPerLine)
    }
}
