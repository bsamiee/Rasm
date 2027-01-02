internal import Automation
internal import Concurrency
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarCommand
private import JSONRPC
internal import Keyboard
private import Pointer

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Experiment.Drive {
    private var plan: (vendor: UInt32, times: [Double]) {
        switch self {
        case .motion(let vendor, let reports): (vendor, reports.map(\.seconds))
        case .keys(let vendor, _, let reports): (vendor, reports.map(\.seconds))
        }
    }

    @concurrent func drive(id: UUID) async throws(any Error) -> Experiment.Report {
        let (vendor, times) = plan
        try InputCapture.Failure.require(!times.isEmpty, .missingReports)
        try InputCapture.Failure.require(times.allSatisfy { $0 >= 0 && $0 < Experiment.budget / .seconds(1) }, .timeLimit)
        let recording = try InputRecording(times.indices, startingAt: .zero) { .seconds(times[$0]) }
        try Task.checkCancellation()
        let manager = HIDDeviceManager()
        defer { extendLifetime(manager) }
        let notifications = await manager.monitorNotifications(matchingCriteria: [.init(vendorID: vendor, transport: .virtual)]).compactMap { $0.presence }
        var played: UInt64?
        func play(_ id: UInt64, dispatch: (Int, SuspendingClock.Instant) async throws(DeviceError) -> Void) async throws(DeviceError) -> Duration {
            played = id
            return try await DeviceError.catching {
                let found = try await notifications.contains { $0.isPresent && $0.reference.deviceID == id }
                try DeviceError.checkCancellation()
                try DeviceError.require(found, .openFailed)
                return try await recording.play(clock: SuspendingClock()) { index, time in try await dispatch(index, time) }
            }
        }
        let sent = await Result { () async throws(DeviceError) in try await run(play) }
        let device = try DeviceError.require(played, or: sent.failure ?? .openFailed)
        let released = try await Task.withDeadline(in: Experiment.configuration.inputEndGrace, clock: ContinuousClock()) {
            try await notifications.contains { !$0.isPresent && $0.reference.deviceID == device }
        }
        try Task.checkCancellation()
        return .drive(id: id, device: device, planned: times.count, elapsed: sent.success, isReleased: released == true, failure: sent.failure.map(InputCapture.Issue.init))
    }

    private func run(_ play: (UInt64, (Int, SuspendingClock.Instant) async throws(DeviceError) -> Void) async throws(DeviceError) -> Duration) async throws(DeviceError) -> Duration {
        switch self {
        case .motion(let vendor, let reports):
            return try await VirtualPointer.withDevice(
                .init(buttonCount: 0), properties: { .init(descriptor: $0, vendorID: vendor, transport: .virtual, extraProperties: $1) },
                { pointer async throws(DeviceError) in
                    try await play(pointer.deviceID) { index, time async throws(DeviceError) in
                        let report = reports[index]
                        try await pointer.send(
                            .init(values: [
                                .genericDesktop(.x): Int32(report.x), .genericDesktop(.y): Int32(report.y), .genericDesktop(.wheel): Int32(report.wheel), .consumer(.acPan): Int32(report.pan)
                            ]), at: time)
                    }
                })
        case .keys(let vendor, let layout, let reports):
            let usages = reports.map { HIDUsage(page: $0.page, usage: $0.usage) }
            let keyboard = try await DeviceError.require(VirtualKeyboard(vendorID: vendor, standardType: layout, usages: Set(usages)), or: .openFailed)
            return try await DeviceError.withCleanup { () async throws(DeviceError) in
                try await play(keyboard.deviceID) { index, time async throws(DeviceError) in
                    let change = reports[index].isDown ? KeyboardReport.Change.pressed(usages[index]) : .released(usages[index])
                    try await keyboard.send([change], at: time).first?.result.get()
                }
            } cleanup: { () async throws(DeviceError) in
                try await keyboard.finish()
            }
        }
    }
}
