internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Processes
internal import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback {
    @MemberwiseInit(.public) public struct Adapter: Sendable {
        @MemberwiseInit(.public) public struct Options: Equatable, Sendable {
            public var interpreter: FilePath = "/usr/bin/perl"
            public var includesArtwork: Bool = true
            public var messageByteLimit: Int = 64 << 20
            public var maximumSampleAge: Duration = .seconds(2)
            public var seekSettlingTime: Duration = .seconds(1)
        }

        public let script: URL
        public let framework: URL
        public var options: Options = Options() { didSet { writer = options == oldValue ? writer : Writer() } }
        @Init(.ignore) private var writer = Writer()
    }
}

extension Playback.Adapter {
    public func states() -> some AsyncSequence<Playback?, ProcessError> & Sendable {
        [()].async.mapError(ProcessError.init(_:)).flatMap { [self] _ in await writer.subscribe(to: self) }.compactMap(\.self).removeDuplicates()
    }

    public func seek(to seconds: TimeInterval, within timeout: Duration = .seconds(5)) async throws(ProcessError) {
        let isAccepted = try await writer.seek(within: timeout, through: self) { _ in seconds.flooredAtZero }
        try ProcessError.require(isAccepted, .cancelled)
    }

    public func seek(by offset: Duration, within timeout: Duration = .seconds(5)) async throws(ProcessError) -> Bool {
        try await writer.seek(within: timeout, through: self) { playback in
            let now = Date.now
            let target = playback?.seekTarget(by: offset, at: now)
            return target == playback?.elapsed(at: now) ? nil : target
        }
    }

    private func command(_ arguments: [String]) -> Configuration {
        Configuration(executable: .path(options.interpreter), arguments: Arguments([script, framework].map { file in file.path(percentEncoded: false) } + arguments))
    }
}

extension Playback.Adapter {
    private actor Writer {
        private var states = ThrowingStream<Playback??, ProcessError>.Broadcast()
        private var reading: Task<Void, Never>?
        private var report: Playback.Report?
        private var lastSeek: UInt64 = 0
        private let turns = AsyncLock()

        // --- [OBSERVATION]

        func subscribe(to adapter: Playback.Adapter) -> ThrowingStream<Playback??, ProcessError> {
            let subscription = states.stream(bufferingPolicy: .bufferingNewest(1)) {
                let reading = read(adapter, after: self.reading)
                (self.reading, report) = (reading, nil)
                return { reading.cancel() }
            }
            states.yield(report.map(\.playback))
            return subscription
        }

        private func read(_ adapter: Playback.Adapter, after previous: Task<Void, Never>?) -> Task<Void, Never> {
            Task {
                await previous?.value
                let failure = await ProcessError.failure { () async throws(ProcessError) in try await Self.read(adapter, into: self) }
                let ended = Task.isCancelled ? nil : exchange(&states, with: .init())
                report = nil
                ended?.finish(throwing: failure)
            }
        }

        @concurrent private static func read(_ adapter: Playback.Adapter, into writer: Writer) async throws(ProcessError) {
            let (decoder, silence) = (JSONDecoder(), Playback.Report(options: adapter.options))
            let stream = adapter.command(["stream", "--micros"] + (adapter.options.includesArtwork ? [] : ["--no-artwork"]))
            try await stream.lines(maxLineBytes: adapter.options.messageByteLimit) { lines async throws(ProcessError) in
                try await lines.forEach { line async throws(ProcessError) in
                    let message = try ProcessError.catching { try decoder.decode(Playback.Report.Message.self, from: Data(line.utf8)) }
                    try await writer.receive(message, after: silence)
                }
            }
        }

        private func receive(_ message: Playback.Report.Message, after silence: Playback.Report) throws(ProcessError) {
            try ProcessError.checkCancellation()
            report = report ?? silence
            apply(.message(message))
        }

        private func apply(_ event: Playback.Report.Event) {
            report = report?.applying(event, at: Playback.Report.Moment())
            states.yield(report.map(\.playback))
        }

        // --- [SEEKING]

        func seek(within timeout: Duration, through adapter: Playback.Adapter, to destination: @Sendable (Playback?) -> TimeInterval?) async throws(ProcessError) -> Bool {
            try ProcessError.checkCancellation()
            try ProcessError.require(timeout > .zero, .timedOut(timeout))
            let playback = report?.playback
            switch destination(playback) {
            case nil: return false
            case let target?:
                let micros = try ProcessError.require(Int64(exactly: (target * 1_000_000).rounded(.toNearestOrEven)), or: .system(.invalidArgument))
                let command = adapter.command(["seek", String(micros)])
                lastSeek += 1
                let id = lastSeek
                apply(.seek(id: id, to: target))
                let reply = await Result { () async throws(ProcessError) in
                    try await turns.withLock { () async throws(ProcessError) in
                        try await playback == nil || report?.canDispatch(id) == true ? submit(command, as: id, within: timeout) : false
                    }
                }
                apply((try? reply.get()) == true ? .seekSucceeded(id: id) : .seekRefused(id: id))
                return try reply.get()
            }
        }

        private func submit(_ command: Configuration, as id: UInt64, within timeout: Duration) async throws(ProcessError) -> Bool {
            apply(.sent(id: id))
            try await command.output(.discarded, within: timeout)
            return true
        }
    }
}
