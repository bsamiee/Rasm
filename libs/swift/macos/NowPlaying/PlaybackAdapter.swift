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
    private struct States: AsyncSequence, Sendable {
        let adapter: Playback.Adapter

        func makeAsyncIterator() -> Iterator { .idle(adapter) }
    }

    enum Iterator: AsyncIteratorProtocol, ~Sendable {
        case idle(Playback.Adapter)
        case live(ThrowingStream<Playback?, ProcessError>.AsyncIterator, Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>, @Sendable () -> Void)
        case finished

        mutating func next() async throws(ProcessError) -> Playback?? { try await next(isolation: #isolation) }

        mutating func next(isolation actor: isolated (any Actor)?) async throws(ProcessError) -> Playback?? {
            switch exchange(&self, with: .finished) {
            case .finished: return nil
            case .idle(let adapter):
                let departure = Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>()
                let (answer, cursor) = await withTaskCancellationHandler(
                    operation: {
                        let (first, updates) = await adapter.subscribe(departure: departure)
                        return (await first.wait(), updates)
                    }, onCancel: adapter.withdrawal(for: departure))
                return accept(try answer.get(), from: cursor, departure: departure)
            case .live(var updates, let departure, let cancel):
                let value = try await withTaskCancellationHandler(
                    operation: { () async throws(ProcessError) in try await withTaskCancellationShield { () async throws(ProcessError) in try await updates.next(isolation: actor) } }, onCancel: cancel
                )
                return accept(value, from: .live(updates, departure, cancel), departure: departure)
            }
        }

        private mutating func accept(_ value: Playback??, from cursor: Self, departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>) -> Playback?? {
            switch (value, departure.result) {
            case (_, .success(.cancelled)?), (nil, _): return nil
            case (.some, _):
                self = cursor
                return value
            }
        }
    }

    @MemberwiseInit(.fileprivate) fileprivate final class Observer {
        var first: Deferred<Playback??, ProcessError>?
        let updates: ThrowingStream<Playback?, ProcessError>.Continuation
        let departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>

        func send(_ value: Playback?) {
            switch first.take() {
            case let opening?: opening.resolve(.some(value))
            case nil: updates.yield(value)
            }
        }

        func finish(_ failure: ProcessError? = nil) {
            let error = departure.resolve(.finished) ? failure : nil
            first?.resolve(with: error.map(Result.failure) ?? .success(nil))
            updates.finish(throwing: first == nil ? error : nil)
        }
    }

    private actor Writer {
        private let turns = AsyncLock()
        private var current: [ObjectIdentifier: Observer] = [:]
        private var waiting: [ObjectIdentifier: Observer] = [:]
        private var reader: (task: Task<ProcessError?, Never>, ended: Deferred<Void, Never>)?
        private var report: Playback.Report?
        private var lastSeek: UInt64 = 0

        @discardableResult private func apply(_ event: Playback.Report.Event?, from source: Deferred<Void, Never>?, opening: Playback.Report? = nil) -> Bool {
            prune()
            switch (event, source, report ?? opening) {
            case (nil, _, _): return true
            case (.sent(let id)?, _, let prior?) where !prior.canDispatch(id): return false
            case (let event?, let source?, let prior?) where reader?.ended === source && !source.isResolved:
                let next = prior.applying(event, at: .init())
                report = next
                let value = next.playback
                current.values.forEach { observer in observer.send(value) }
                return true
            default: return false
            }
        }

        // --- [OBSERVATION]

        func subscribe(_ observer: sending Observer, to adapter: Playback.Adapter) {
            prune()
            let id = ObjectIdentifier(observer.departure)
            switch reader {
            case _ where observer.departure.isResolved: observer.finish()
            case let active? where active.ended.isResolved: waiting[id] = observer
            default:
                current[id] = observer
                switch report {
                case let report?: observer.send(report.playback)
                case nil: reader = reader ?? read(adapter.command(["stream", "--micros"] + (adapter.options.includesArtwork ? [] : ["--no-artwork"])), options: adapter.options)
                }
            }
        }

        nonisolated func withdraw() { Task { await prune() } }

        private func prune() {
            func removeDepartures(from members: inout [ObjectIdentifier: Observer]) {
                members.compactMap { id, observer in observer.departure.isResolved ? id : nil }.forEach { id in members.removeValue(forKey: id)?.finish() }
            }
            removeDepartures(from: &current)
            removeDepartures(from: &waiting)
            let retiring = current.isEmpty ? reader : nil
            retiring?.ended.resolve()
            retiring?.task.cancel()
            report = reader?.ended.isResolved == true ? nil : report
        }

        private func read(_ command: Configuration, options: Options) -> (task: Task<ProcessError?, Never>, ended: Deferred<Void, Never>) {
            let ended = Deferred<Void, Never>()
            let task = Task {
                prune()
                return await ProcessError.failure { () async throws(ProcessError) in
                    try ProcessError.require(reader?.ended === ended && !current.isEmpty, .cancelled)
                    try await Self.read(command, options: options, into: self, ending: ended)
                }
            }
            Task {
                let failure = await task.value
                prune()
                let finished = exchange(&current, with: exchange(&waiting, with: [:]))
                report = nil
                reader = current.isEmpty ? nil : read(command, options: options)
                finished.values.forEach { observer in observer.finish(failure) }
            }
            return (task, ended)
        }

        @concurrent private static func read(_ command: Configuration, options: Options, into writer: Writer, ending ended: Deferred<Void, Never>) async throws(ProcessError) {
            defer { ended.resolve() }
            try ProcessError.checkCancellation()
            let (decoder, silence) = (JSONDecoder(), Playback.Report(options: options))
            try await command.lines(maxLineBytes: options.messageByteLimit) { lines async throws(ProcessError) in
                defer { ended.resolve() }
                try await lines.forEach { line async throws(ProcessError) in
                    try ProcessError.checkCancellation()
                    let message = try ProcessError.catching { try decoder.decode(Playback.Report.Message.self, from: Data(line.utf8)) }
                    try ProcessError.require(await writer.apply(.message(message), from: ended, opening: silence), .cancelled)
                }
            }
        }

        // --- [SEEKING]

        func seek(within timeout: Duration, through adapter: Playback.Adapter, to destination: @Sendable (Playback?) -> TimeInterval?) async throws(ProcessError) -> Bool {
            try ProcessError.checkCancellation()
            try ProcessError.require(timeout > .zero, .timedOut(timeout))
            prune()
            let source = reader?.ended
            let playback = report?.playback
            switch destination(playback) {
            case nil: return false
            case let target?:
                let micros = try ProcessError.require(Int64(exactly: (target * 1_000_000).rounded(.toNearestOrEven)), or: .system(.invalidArgument))
                let command = adapter.command(["seek", String(micros)])
                lastSeek += 1
                let id = playback == nil ? nil : lastSeek
                apply(id.map { .seek(id: $0, to: target) }, from: source)
                let reply = await Result { () async throws(CancellationError) in
                    try await turns.withLock {
                        let result = await Result { () async throws(ProcessError) in
                            try ProcessError.checkCancellation()
                            let sent = apply(id.map(Playback.Report.Event.sent), from: source)
                            _ = try await sent ? command.output(.discarded, within: timeout) : nil
                            return sent
                        }
                        apply(id.map { result.success == true ? .seekSucceeded(id: $0) : .seekRefused(id: $0) }, from: source)
                        return result
                    }
                }.mapError { error in
                    apply(id.map(Playback.Report.Event.seekRefused), from: source)
                    return ProcessError(classifying: error)
                }
                return try reply.get().get()
            }
        }
    }
}

extension Playback.Adapter {
    public func states() -> some AsyncSequence<Playback?, ProcessError> & Sendable { States(adapter: self).removeDuplicates() }

    func subscribe(departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never> = .init()) async -> (first: Deferred<Playback??, ProcessError>, updates: Iterator) {
        let first = Deferred<Playback??, ProcessError>()
        let (stream, updates) = ThrowingStream<Playback?, ProcessError>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancel = withdrawal(for: departure)
        updates.onTermination = { _ in cancel() }
        await withTaskCancellationHandler(operation: { await writer.subscribe(Observer(first: first, updates: updates, departure: departure), to: self) }, onCancel: cancel)
        return (first, .live(stream.makeAsyncIterator(), departure, cancel))
    }

    private func withdrawal(for departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>) -> @Sendable () -> Void {
        { [weak writer] in (departure.resolve(.cancelled) ? writer : nil)?.withdraw() }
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
