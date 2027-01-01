private import AppKit
public import Applications
internal import Concurrency
private import CoreServices.AE
private import CoreServices.CarbonCore
private import Encoding
public import Foundation
internal import Processes
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback {
    public enum Source: CaseIterable, Hashable, Sendable {
        case music
        case spotify

        public init?(bundleIdentifier: String) {
            switch Self.allCases.first(where: { $0.bundleIdentifier == bundleIdentifier }) {
            case let source?: self = source
            case nil: return nil
            }
        }

        public var bundleIdentifier: String {
            switch self {
            case .music: "com.apple.Music"
            case .spotify: "com.spotify.client"
            }
        }
    }

    public struct Player: Sendable {
        private static let commands = AsyncLock(keyedBy: ProcessInstance.self)
        static let changes = Broadcast<ProcessInstance>()

        public let application: RunningApplication
        public let source: Source

        public init?(_ application: RunningApplication) {
            switch application.bundleIdentifier.flatMap(Source.init(bundleIdentifier:)) {
            case let source?: self.source = source
            case nil: return nil
            }
            self.application = application
        }

        public func current(includingArtwork: Bool = true, within timeout: Duration = .seconds(5)) async throws(ApplicationError) -> Playback? {
            try await sample(includingArtwork: includingArtwork, reusing: nil, within: timeout)?.playback
        }

        @concurrent public func supports(_ action: Playback.Action, trackIdentifier: String? = nil, within timeout: Duration = .seconds(5)) async throws(ApplicationError) -> Bool {
            let session = try await Session(self, by: .now.advanced(by: timeout))
            return try await session.command(.perform(action), matching: trackIdentifier) { term, arguments async throws(ApplicationError) in
                _ = try session.dictionary.event(term, arguments, to: application.process.pid)
                return true
            }
        }

        @discardableResult public func perform(_ action: Playback.Action, trackIdentifier: String? = nil, within timeout: Duration = .seconds(5)) async throws(ApplicationError) -> Bool {
            try await execute(.perform(action), matching: trackIdentifier, within: timeout)
        }

        @discardableResult public func seek(to seconds: TimeInterval, trackIdentifier: String? = nil, within timeout: Duration = .seconds(5)) async throws(ApplicationError) -> Bool {
            try await execute(.seek(seconds), matching: trackIdentifier, within: timeout)
        }

        @concurrent func sample(includingArtwork: Bool, reusing previous: Playback?, within timeout: Duration) async throws(ApplicationError) -> Sample? {
            try await Session(self, by: .now.advanced(by: timeout)).sample(includingArtwork: includingArtwork, reusing: previous)
        }

        private func execute(_ command: Command, matching expected: String?, within timeout: Duration) async throws(ApplicationError) -> Bool {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            let queued = Atomic(true)
            return try await Task.race(
                { [self] () async throws(ApplicationError) in
                    try await Self.commands.withLock(for: application.process) { () async throws(ApplicationError) in
                        try ApplicationError.require(queued.exchange(false, ordering: .relaxed), .deadlineExpired)
                        let session = try await Session(self, by: deadline)
                        return try await session.command(command, matching: expected, session.write)
                    }
                },
                against: {
                    (try? await Task.sleep(until: deadline, clock: .continuous)).flatMap { _ in !Task.isCancelled && queued.exchange(false, ordering: .relaxed) ? .failure(.deadlineExpired) : nil }
                })
        }
    }
}

extension Playback.Player {
    private enum State: String, Sendable {
        case stopped
        case playing
        case paused
        case fastForwarding = "fast forwarding"
        case rewinding
    }

    private struct Selection: Equatable, Sendable {
        let state: State
        let id: String?
        let fallback: String?
    }

    private enum Command: Sendable {
        case perform(Playback.Action)
        case seek(TimeInterval)
    }

    private struct Session: Sendable {
        private static let direct = ScriptingDictionary.name(of: AEKeyword(keyDirectObject), in: [])
        private static let set = ScriptingDictionary.Command.Query.event(class: AEEventClass(kAECoreSuite), id: AEEventID(kAESetData))

        let dictionary: ScriptingDictionary
        private let player: Playback.Player
        private let deadline: ContinuousClock.Instant
        private let get: ScriptingDictionary.Command

        init(_ player: Playback.Player, by deadline: ContinuousClock.Instant) async throws(ApplicationError) {
            self.player = player
            self.deadline = deadline
            (dictionary, get) = try await ScriptingDictionaries.shared.command(
                .event(class: AEEventClass(kAECoreSuite), id: AEEventID(kAEGetData)), taking: [Self.direct], of: player.application, by: deadline)
        }

        func sample(includingArtwork: Bool, reusing previous: Playback?) async throws(ApplicationError) -> Sample? {
            var pending: (item: Selection, value: Sample?)?
            while let item = try await selection() {
                switch pending.take() {
                case let reading? where reading.item == item: return reading.value
                default:
                    let duration = try await duration()
                    let name = item.fallback == nil ? try await title(streaming: duration == nil) : item.fallback
                    let value: Sample? =
                        switch name {
                        case nil: nil
                        case let title?: try await playback(for: item, title: title, duration: duration, includingArtwork: includingArtwork, reusing: previous)
                        }
                    let stream = player.source == .music && item.id != nil && duration == nil
                    let confirmed = stream ? try await title(streaming: true) : name
                    pending = confirmed == name ? (item, value) : nil
                }
            }
            return nil
        }

        private func playback(for item: Selection, title: String, duration: TimeInterval?, includingArtwork: Bool, reusing previous: Playback?) async throws(ApplicationError) -> Sample {
            let artist = try await text(.track("artist"))
            let album = try await text(.track("album"))
            let (artwork, url) = includingArtwork ? try await cover(for: item.id, title: title, reusing: previous) : (nil, nil)
            let start = ContinuousClock.now
            let seconds = try await position(duration: duration)
            let uncertainty = start.duration(to: .now) / .seconds(1) / 2
            let date = Date.now.addingTimeInterval(-uncertainty)
            let playback = Playback(
                application: player.source.bundleIdentifier, title: title, artist: artist, album: album, artwork: artwork, duration: duration,
                position: seconds.map { Playback.Position(seconds: $0, date: date, rate: item.state == .playing ? 1 : 0) }, isPlaying: item.state != .paused, trackIdentifier: item.id, artworkURL: url)
            return Sample(playback: playback, uncertainty: uncertainty)
        }

        private func cover(for id: String?, title: String, reusing previous: Playback?) async throws(ApplicationError) -> (data: Data?, url: URL?) {
            switch (player.source, id, previous) {
            case (.spotify, _, _):
                let url = try await text(.track("artwork url")).flatMap { URL(string: $0, encodingInvalidCharacters: false) }
                return (nil, url?.scheme?.lowercased() == "https" && url?.host()?.isEmpty == false ? url : nil)
            case (.music, let id?, let item?) where item.application == player.source.bundleIdentifier && item.trackIdentifier == id && item.title == title && item.artwork?.isEmpty == false:
                return (item.artwork, nil)
            case (.music, _, _): return (try await artwork(), nil)
            }
        }

        private func artwork() async throws(ApplicationError) -> Data? {
            let first = AppleEventValue.specifier(class: "artwork", form: .index, key: .text(AppleEventValue.Ordinal.first.rawValue), container: .currentTrack)
            do throws(ApplicationError) {
                return switch try await read(.property("raw data", of: first)) {
                case .opaque(_, let data, _): data.isEmpty ? nil : data
                case .null: nil
                default: throw .invalidReply
                }
            } catch where error.reports(OSStatus(errAEIllegalIndex)) { return nil }
        }

        func command(
            _ command: Command, matching expected: String?, _ apply: (ScriptingDictionary.Command, [String: AppleEventValue]) async throws(ApplicationError) -> Bool
        ) async throws(ApplicationError) -> Bool {
            let item = try await selection(matching: expected)
            func submit(_ query: ScriptingDictionary.Command.Query, _ arguments: [String: AppleEventValue] = [:]) async throws(ApplicationError) -> Bool {
                let term = try dictionary.command(query, taking: Set(arguments.keys))
                let current = try await selection(matching: expected)
                return current == item ? try await apply(term, arguments) : false
            }
            func seek(to target: (TimeInterval) -> TimeInterval) async throws(ApplicationError) -> Bool {
                let duration = item?.id == nil ? nil : try await self.duration()
                let current = duration == nil ? nil : try await position(duration: duration)
                switch current.flatMap({ Playback.bounded(target($0), duration: duration) }) {
                case let seconds? where seconds != current:
                    let data = ScriptingDictionary.name(of: AEKeyword(keyAEData), in: [])
                    return try await submit(Self.set, [Self.direct: .position, data: .number(seconds)])
                default: return false
                }
            }
            return switch (command, item?.state) {
            case (.perform(.pause), let state?) where state != .paused: try await submit(.name("pause"))
            case (.perform(.resume), .paused): try await submit(.name("play"))
            case (.perform(.resume), .fastForwarding), (.perform(.resume), .rewinding): player.source == .music ? try await submit(.name("resume")) : false
            case (.perform(.skip(let offset)), .some) where offset != .zero: try await seek { $0 + offset / .seconds(1) }
            case (.seek(let seconds), .some) where seconds.isFinite: try await seek { _ in seconds }
            default: false
            }
        }

        func write(_ term: ScriptingDictionary.Command, _ arguments: [String: AppleEventValue]) async throws(ApplicationError) -> Bool {
            let failure = await ApplicationError.failure { () async throws(ApplicationError) in _ = try await send(term, arguments) }
            switch failure {
            case nil, .unanswered?:
                Playback.Player.changes.yield(player.application.process)
                try failure?.raise()
                return true
            case let error? where error.reports(OSStatus(errAENoSuchObject)): return false
            case let error? where error.reports(OSStatus(errOSACantAssign), OSStatus(errAENotModifiable)) && Self.set == .event(class: term.eventClass, id: term.eventID): return false
            case let error?: throw error
            }
        }

        private func selection(matching expected: String? = nil) async throws(ApplicationError) -> Selection? {
            let state: State =
                switch try await read(.property("player state")) {
                case .enumerator(let name): try ApplicationError.require(State(rawValue: name), or: .invalidReply)
                case .null: .stopped
                default: throw .invalidReply
                }
            let id = state == .stopped ? nil : try await text(.track(player.source == .music ? "persistent ID" : "id"))
            try ApplicationError.require(expected == nil || id == expected, .itemNotFound)
            return switch (state, id) {
            case (.stopped, _): nil
            case (_, let id?): Selection(state: state, id: id, fallback: nil)
            case (_, nil): try await title(streaming: true).map { Selection(state: state, id: nil, fallback: $0) }
            }
        }

        private func title(streaming: Bool) async throws(ApplicationError) -> String? {
            let prefersStream = player.source == .music && streaming
            let initial = try await text(prefersStream ? .streamTitle : .track("name"))
            return initial == nil && player.source == .music ? try await text(prefersStream ? .track("name") : .streamTitle) : initial
        }

        private func duration() async throws(ApplicationError) -> TimeInterval? {
            try await number(.track("duration")).flatMap { value in
                let seconds = player.source == .spotify ? value / (Duration.seconds(1) / .milliseconds(1)) : value
                return seconds > 0 ? seconds : nil
            }
        }

        private func position(duration: TimeInterval?) async throws(ApplicationError) -> TimeInterval? { try await number(.position).flatMap { Playback.bounded($0, duration: duration) } }

        private func text(_ field: AppleEventValue) async throws(ApplicationError) -> String? {
            switch try await read(field) {
            case .text(let value): value.allSatisfy(\.isWhitespace) ? nil : value
            case .null: nil
            default: throw .invalidReply
            }
        }

        private func number(_ field: AppleEventValue) async throws(ApplicationError) -> Double? {
            switch try await read(field) {
            case .number(let value): value.isFinite ? value : nil
            case .null: nil
            default: throw .invalidReply
            }
        }

        private func read(_ field: AppleEventValue) async throws(ApplicationError) -> AppleEventValue {
            do throws(ApplicationError) { return try await send(get, [Self.direct: field]) } catch where error.reports(OSStatus(errAENoSuchObject)) { return .null }
        }

        private func send(_ term: ScriptingDictionary.Command, _ arguments: [String: AppleEventValue]) async throws(ApplicationError) -> AppleEventValue {
            try await ScriptingDictionaries.shared.send(term, arguments, using: dictionary, to: player.application, by: deadline)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationError {
    fileprivate func reports(_ codes: OSStatus...) -> Bool {
        switch self {
        case .osa(let status), .replied(let status, _, _): codes.contains(status.code)
        default: false
        }
    }
}

extension AppleEventValue {
    fileprivate static let currentTrack = Self.specifier(class: "track", form: .property, key: "current track", container: .null)
    fileprivate static let position = property("player position")
    fileprivate static let streamTitle = property("current stream title")

    fileprivate static func track(_ key: Self) -> Self { property(key, of: .currentTrack) }
    fileprivate static func property(_ key: Self, of container: Self = .null) -> Self { .specifier(class: KeyForm.property.rawValue, form: .property, key: key, container: container) }
}
