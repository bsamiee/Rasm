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

        mutating func next(isolation actor: isolated (any Actor)?) async throws(ProcessError) -> Playback?? {
            switch exchange(&self, with: .finished) {
            case .finished: return nil
            case .idle(let adapter):
                let departure = Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>()
                let (answer, cursor) = await adapter.subscribe(departure: departure) { await $0.wait() }
                return accept(try answer.get(), from: cursor, departure: departure)
            case .live(var updates, let departure, let cancel):
                let value = try await withTaskCancellationHandler(
                    operation: { () async throws(ProcessError) in try await withTaskCancellationShield { () async throws(ProcessError) in try await updates.next(isolation: actor) } }, onCancel: cancel
                )
                return accept(value, from: .live(updates, departure, cancel), departure: departure)
            }
        }

        private mutating func accept(_ value: Playback??, from cursor: Self, departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never>) -> Playback?? {
            let reading = departure.result?.get() == .cancelled ? nil : value
            self = reading == nil ? .finished : cursor
            return reading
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
            let opening = first.take()
            opening?.resolve(with: error.map(Result.failure) ?? .success(nil))
            updates.finish(throwing: opening == nil ? error : nil)
        }
    }

    private actor Writer {
        private let turns = AsyncLock()
        private var current: [Observer] = []
        private var waiting: [Observer] = []
        private var reader: (task: Task<Void, Never>, ended: Deferred<Void, Never>)?
        private var report: Playback.Report?
        private var lastSeek: UInt64 = 0

        private func receive(_ message: Playback.Report.Message, from source: Deferred<Void, Never>, options: Options) throws(ProcessError) {
            prune()
            try ProcessError.require(reader?.ended === source && !source.isResolved, .cancelled)
            apply(.message(message), opening: options)
        }

        @discardableResult private func apply(_ event: Playback.Report.Event, at now: Playback.Report.Moment = .init(), opening: Options? = nil) -> Bool {
            let previous = report?.playback
            report = report ?? opening.map(Playback.Report.init(options:))
            switch report?.apply(event, at: now) {
            case nil: return false
            case let accepted?:
                let value = report?.playback
                let changed = value != previous
                current.lazy.filter { changed || $0.first != nil }.forEach { $0.send(value) }
                return accepted
            }
        }

        func subscribe(_ observer: sending Observer, to adapter: Playback.Adapter) {
            prune()
            switch reader {
            case _ where observer.departure.isResolved: observer.finish()
            case let active? where active.ended.isResolved: waiting.append(observer)
            default:
                current.append(observer)
                switch report {
                case let report?: observer.send(report.playback)
                case nil: reader = reader ?? read(adapter.command(["stream", "--micros"] + (adapter.options.includesArtwork ? [] : ["--no-artwork"])), options: adapter.options)
                }
            }
        }

        nonisolated func withdraw() { Task { await prune() } }

        private func prune() {
            func removeDepartures(from members: inout [Observer]) {
                let departed = members.indices(where: \.departure.isResolved)
                members[departed].forEach { $0.finish() }
                members.removeSubranges(departed)
            }
            let observed = !current.isEmpty
            removeDepartures(from: &current)
            removeDepartures(from: &waiting)
            let retiring = observed && current.isEmpty ? reader : nil
            retiring?.ended.resolve()
            report = reader?.ended.isResolved == true ? nil : report
            retiring?.task.cancel()
        }

        private func read(_ command: Configuration, options: Options) -> (task: Task<Void, Never>, ended: Deferred<Void, Never>) {
            let ended = Deferred<Void, Never>()
            let task = Task {
                prune()
                let failure = await ProcessError.failure { () async throws(ProcessError) in
                    try ProcessError.require(reader?.ended === ended && !current.isEmpty, .cancelled)
                    try await Self.read(command, options: options, into: self, ending: ended)
                }
                prune()
                let finished = exchange(&current, with: exchange(&waiting, with: []))
                report = nil
                reader = current.isEmpty ? nil : read(command, options: options)
                finished.forEach { $0.finish(failure) }
            }
            return (task, ended)
        }

        @concurrent private static func read(_ command: Configuration, options: Options, into writer: Writer, ending ended: Deferred<Void, Never>) async throws(ProcessError) {
            defer { ended.resolve() }
            try ProcessError.checkCancellation()
            let decoder = JSONDecoder()
            try await command.lines(maxLineBytes: options.messageByteLimit) { lines async throws(ProcessError) in
                defer { ended.resolve() }
                try await lines.forEach { line async throws(ProcessError) in
                    try ProcessError.checkCancellation()
                    let message = try ProcessError.catching { try decoder.decode(Playback.Report.Message.self, from: Data(line.utf8)) }
                    try await writer.receive(message, from: ended, options: options)
                }
            }
        }

        func seek(within timeout: Duration, through adapter: Playback.Adapter, to destination: @Sendable (Playback?, Date) throws(ProcessError) -> TimeInterval?) async throws(ProcessError) -> Bool {
            try ProcessError.checkCancellation()
            try ProcessError.require(timeout > .zero, .timedOut(timeout))
            prune()
            let now = Playback.Report.Moment()
            let playback = report?.playback
            switch try destination(playback, now.date) {
            case nil: return false
            case let target?:
                let micros = try ProcessError.require(Int64(exactly: (target * Double(USEC_PER_SEC)).rounded(.toNearestOrEven)), or: .system(.invalidArgument))
                let command = adapter.command(["seek", String(micros)])
                func submit() async throws(ProcessError) -> Bool {
                    try await command.output(.discarded, within: timeout)
                    return true
                }
                switch playback {
                case nil: return try await turns.withLock(submit)
                case .some:
                    lastSeek += 1
                    let id = lastSeek
                    let queued = apply(.seek(id: id, to: Double(micros) / Double(USEC_PER_SEC)), at: now)
                    return queued ? try await dispatch(id, submit: submit).get() : false
                }
            }
        }

        private func dispatch(_ id: UInt64, submit: () async throws(ProcessError) -> Bool) async -> Result<Bool, ProcessError> {
            do throws(CancellationError) {
                return try await turns.withLock {
                    prune()
                    let result = apply(.sent(id: id)) ? await Result(catching: submit) : .success(false)
                    prune()
                    apply(result.success == true ? .seekSucceeded(id: id) : .seekRefused(id: id))
                    return result
                }
            } catch {
                prune()
                apply(.seekRefused(id: id))
                return .failure(.cancelled)
            }
        }
    }
}

extension Playback.Adapter {
    public func states() -> some AsyncSequence<Playback?, ProcessError> & Sendable { States(adapter: self).removeDuplicates() }

    func subscribe<Opening>(
        departure: Deferred<AsyncStream<Playback?>.Continuation.Termination, Never> = .init(),
        opening: (Deferred<Playback??, ProcessError>) async -> Opening = { (first: Deferred<Playback??, ProcessError>) async in first }
    ) async -> (first: Opening, updates: Iterator) {
        let first = Deferred<Playback??, ProcessError>()
        let (stream, updates) = ThrowingStream<Playback?, ProcessError>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancel: @Sendable () -> Void = { [weak writer] in (departure.resolve(.cancelled) ? writer : nil)?.withdraw() }
        updates.onTermination = { _ in cancel() }
        return await withTaskCancellationHandler(
            operation: {
                await writer.subscribe(Observer(first: first, updates: updates, departure: departure), to: self)
                return (await opening(first), .live(stream.makeAsyncIterator(), departure, cancel))
            }, onCancel: cancel)
    }

    public func seek(to seconds: TimeInterval, within timeout: Duration = .seconds(5)) async throws(ProcessError) {
        let isAccepted = try await writer.seek(within: timeout, through: self) { _, _ throws(ProcessError) in
            try ProcessError.require(Playback.bounded(seconds, duration: nil), or: .system(.invalidArgument))
        }
        try ProcessError.require(isAccepted, .cancelled)
    }

    public func seek(by offset: Duration, within timeout: Duration = .seconds(5)) async throws(ProcessError) -> Bool {
        try await writer.seek(within: timeout, through: self) { playback, now in playback?.seek(by: offset, at: now).flatMap { $0.current == $0.target ? nil : $0.target } }
    }

    private func command(_ arguments: [String]) -> Configuration {
        Configuration(executable: .path(options.interpreter), arguments: Arguments([script, framework].map { file in file.path(percentEncoded: false) } + arguments))
    }
}
