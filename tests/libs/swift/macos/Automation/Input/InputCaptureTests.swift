internal import Automation
internal import Compression
internal import Files
internal import Foundation
internal import Pointer
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct InputCaptureTests {
    @Test func pairingRequiresOneCandidateInBothDirections() throws {
        let reports = [0, 2, 6, 10, 16, 16, 24].map { Duration.microseconds($0) }
        let arrivals = [1, 5, 9, 11, 16].map { Duration.microseconds($0) }
        let pairs = try InputCapture.Pairing(reports: reports, arrivals: arrivals.enumerated().map { ($0.offset, $0.element) }, tolerance: .microseconds(1))
        #expect(pairs.indices == [.microseconds(6): 1])
        #expect(pairs.ambiguous == 5)
        #expect(pairs.missing == 1)
        #expect(pairs.total == reports.count)
    }

    @Test func exactPairingKeepsOriginalOutputIndices() throws {
        let pairs = try InputCapture.Pairing(reports: [.zero, .seconds(1)], arrivals: [(7, .seconds(1)), (5, .nanoseconds(1))], tolerance: .zero)
        #expect(pairs.indices == [.seconds(1): 7])
        #expect(pairs.missing == 1)
    }

    @Test func replayRetainsSimultaneousEventsAndRejectsReversals() throws {
        let events = [Duration.seconds(2), .seconds(2), .seconds(3)]
        let recording = try InputRecording(events, time: { $0 })
        #expect(recording.duration == .seconds(1))
        #expect(recording.samples.map(\.offset) == [.zero, .zero, .seconds(1)])
        #expect(throws: InputCapture.Failure.unordered) { try InputRecording(events.reversed(), time: { $0 }) }
    }

    @Test func aKnownLinearTransferSeparatesMatchedTravelFromDrift() throws {
        let id = UUID()
        let transfer = try PointerTransfer(.parametric(.init(linear: 1)), resolution: 96, scale: .init(pointsPerInch: 96, frameRate: 1))
        let device = InputCapture.Device(
            id: id, name: "Mouse", model: nil, isConnected: true, batteries: [], sensor: nil, fineStepsPerNotch: nil, defaultDPI: nil, pointsPerLine: 10, minimumLines: 0.1, filters: [],
            tracking: transfer, scrolling: [:], failures: [])
        let source = InputCapture.Input.Source(connection: id, channel: .relative)
        let samples = [0, 1].map { seconds in InputCapture.Input(device: id, source: source, time: .seconds(seconds), counts: SIMD2(1, 0), wheel: .zero, report: nil) }
        let bounds = InputCapture.Tolerance(minimumCounts: 2, pointResolution: 0.01, relativeError: 0, wheelResolution: 0, reversedAxes: [], history: .init())
        func summary(_ displacement: Double) throws -> InputCapture.Summary {
            let outputs = samples.map { sample in
                InputCapture.Output(stage: .hid, time: sample.time, sender: nil, device: id, location: SIMD2(sample.time == .zero ? 0 : displacement, 0), delta: .zero, scroll: nil)
            }
            let capture = InputCapture(id: id, date: .now, displays: [], devices: [device], reports: .init(samples: samples), outputs: outputs, interruptions: [:], isClean: true)
            return try capture.summarize(stages: [.hid], matching: .zero, verifying: bounds)
        }
        #expect(try summary(1).isVerified)
        #expect(try !summary(2).isVerified)
        #expect(try summary(2).comparisons.first?.residual?.maximumError == 1)
    }

    @Test(.temporaryFolder) func aRejectedIndexLeavesNoOrphanedRecording() async throws {
        let folder = try TemporaryFolder.current.url
        let index = folder.appending(component: UUID().uuidString)
        let invalid = Data([.max])
        try invalid.write(to: index)
        let store = try InputArchive(index: index, format: .compressed(.json(), using: COMPRESSION_LZFSE), quantiles: [], tolerance: .zero)
        let capture = InputCapture(id: UUID(), date: .now, displays: [], devices: [], reports: .init(samples: [], unsupported: 1), outputs: [], interruptions: [:], isClean: true)
        await #expect(throws: MeasurementError.self) { try await store.record(capture) }
        #expect(try Data(contentsOf: index) == invalid)
        #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent) == [index.lastPathComponent])
    }

    @Test(.temporaryFolder) func compressedRunKeepsItsOwnInterruptions() async throws {
        let index = try TemporaryFolder.current.url.appending(component: UUID().uuidString)
        let store = try InputArchive(index: index, format: .compressed(.json(), using: COMPRESSION_LZFSE), quantiles: [], tolerance: .zero)
        let record = InputCapture(id: UUID(), date: .now, displays: [], devices: [], reports: .init(samples: []), outputs: [], interruptions: [.session: 2], isClean: true)
        let saved = try await store.record(record)
        #expect(!saved.isComplete)
        #expect(try store.runs() == [record.id])
        let restored = try store.read(record.id)
        #expect(restored.interruptions == [.session: 2])
        #expect(throws: InputCapture.Failure.interrupted(.session)) { try restored.recording(at: .session) }
    }
}
