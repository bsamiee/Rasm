internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Processes
internal import Subprocess
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback {
    @MemberwiseInit(.public) public struct Adapter: Sendable {
        public let script: URL
        public let framework: URL
        public var interpreter: FilePath = "/usr/bin/perl"
        public var includesArtwork: Bool = true
        public var messageByteLimit: Int = 64 << 20
        public var maximumSampleAge: Duration = .seconds(2)
        public var seekSettlingTime: Duration = .seconds(1)
        private let seeks = Broadcast<(event: Report.Event, date: Date)>()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Playback.Adapter {
    private static let decoder = JSONDecoder()

    public func states() -> some AsyncSequence<Playback?, ProcessError> & Sendable {
        ThrowingStream<Playback?, ProcessError>(bufferingPolicy: .bufferingNewest(1)) { [self] states async throws(ProcessError) in
            let held = Mutex(Playback.Report(maximumSampleAge: maximumSampleAge, seekSettlingTime: seekSettlingTime))
            let requested = seeks.stream()
            let apply = { @Sendable (event: Playback.Report.Event, now: Date) in
                held.withLock { report in
                    report = report.applying(event, at: now)
                    states.yield(report.playback)
                }
            }
            try await command(["stream", "--micros"] + (includesArtwork ? [] : ["--no-artwork"])).lines(maxLineBytes: messageByteLimit) { lines async throws(ProcessError) in
                async let _ = requested.forEach { event, date in apply(event, date) }
                try await lines.forEach { line throws(ProcessError) in
                    let message = try ProcessError.catching { try Self.decoder.decode(Playback.Report.Message.self, from: Data(line.utf8)) }
                    apply(.message(message), .now)
                }
            }
        }.removeDuplicates()
    }

    public func seek(to seconds: TimeInterval, within timeout: Duration = .seconds(5)) async throws(ProcessError) {
        let (target, date) = (max(0, seconds), Date.now)
        seeks.yield((.seek(to: target), date))
        do throws(ProcessError) { try await command(["seek", unsafe String(format: "%.0f", target * 1_000_000)]).output(within: timeout) } catch {
            seeks.yield((.seekRefused(at: date), date))
            throw error
        }
    }

    private func command(_ arguments: [String]) -> Configuration {
        Configuration(executable: .path(interpreter), arguments: Arguments([script, framework].map { file in file.path(percentEncoded: false) } + arguments))
    }
}
