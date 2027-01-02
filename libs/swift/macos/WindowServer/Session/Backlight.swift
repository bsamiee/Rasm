internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import MacOSSPI
public import SwiftUI
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Backlight: Hashable, Sendable {
    public final class Edit: Sendable {
        private let backlight: Backlight
        public let original: Float
        private let id = UUID()
        private let write: @Sendable (Float) throws(WindowServerError) -> Void

        init(of backlight: Backlight, from read: @autoclosure () throws(WindowServerError) -> Float, write: @escaping @Sendable (Float) throws(WindowServerError) -> Void) throws(WindowServerError) {
            (self.backlight, self.write) = (backlight, write)
            original = try Backlight.edits.withLock { [id] edits throws(WindowServerError) in
                let level = try read()
                edits[backlight] = id
                return level
            }
        }

        deinit { Backlight.edits.withLock { [backlight, id] edits in edits[backlight] = edits[backlight] == id ? nil : edits[backlight] } }

        public func apply(_ level: Float) throws(WindowServerError) { try update(level, keeping: true) }
        public func commit() throws(WindowServerError) { try update(nil) }
        public func restore() throws(WindowServerError) { try update(original) }

        private func update(_ level: Float?, keeping: Bool = false) throws(WindowServerError) {
            try Backlight.edits.withLock { edits throws(WindowServerError) in
                try WindowServerError.require(edits[backlight] == id, .notOpen)
                try level.map(write)
                edits[backlight] = keeping ? id : nil
            }
        }
    }

    case display(Display.ID)
    case keyboard(UInt64)

    private static let edits = Mutex<[Self: UUID]>([:])
    private static let keyboardClient = Mutex(KeyboardBrightnessClient.make())

    @concurrent public static func displayLevel(preferring displays: [Display.ID], step: Float? = nil) async throws(WindowServerError) -> (id: Display.ID, level: Float)? {
        let first = displays.firstNonNil { id in Self.display(id).level.map { (id, $0) } }
        return try first.flatMap { choice throws(WindowServerError) in
            let light = Self.display(choice.0)
            switch step {
            case nil: return choice
            case let delta?:
                try light.setLevel(min(1, max(0, choice.1 + delta)))
                return light.level.map { level in (choice.0, level) }
            }
        }
    }

    public static var keyboards: [Self] {
        keyboardClient.withLock { client in
            let ids = client?.keyboards()?.compactMap { number in JSONValue(number).integer.flatMap { UInt64(exactly: $0) } } ?? []
            let readings = ids.compactMap { id in client?.isBuiltIn(id).map { (id, $0.boolValue) } }
            let (external, builtIn) = readings.partitioned { $0.1 }
            return (builtIn + external).map { Self.keyboard($0.0) }
        }
    }

    public var level: Float? {
        let reading =
            switch self {
            case .display(let id): Self.brightness(of: id)
            case .keyboard(let id): Self.keyboardClient.withLock { client in client?.brightness(of: id)?.floatValue }
            }
        return reading.flatMap { (0...1).contains($0) ? $0 : nil }
    }

    private static func brightness(of display: Display.ID) -> Float? {
        var level = Float.nan
        return unsafe DisplayServicesCanChangeBrightness(display.rawValue) && DisplayServicesGetBrightness(display.rawValue, &level) == .success ? level : nil
    }

    public func setLevel(_ level: Float) throws(WindowServerError) {
        try Self.edits.withLock { edits throws(WindowServerError) in
            try write(level)
            edits[self] = nil
        }
    }

    private func write(_ level: Float) throws(WindowServerError) {
        try WindowServerError.require((0...1).contains(level), .init(CGError.illegalArgument))
        let status: CGError =
            switch self {
            case .display(let id): DisplayServicesSetBrightness(id.rawValue, level)
            case .keyboard(let id): Self.keyboardClient.withLock { client in client.map { client in client.setBrightness(level, of: id) ? .success : .cannotComplete } ?? .notImplemented }
            }
        try WindowServerError.check(status)
    }

    public func beginEdit() throws(WindowServerError) -> Edit { try Edit(of: self, from: try WindowServerError.require(level, or: .absent)) { level throws(WindowServerError) in try write(level) } }
}

public actor BacklightDimmer {
    public struct Transition: Hashable, Sendable {
        public let duration: ClosedRange<Duration>
        public let curve: UnitCurve
        public let interval: Duration

        public init(over duration: ClosedRange<Duration> = .milliseconds(80) ... .milliseconds(300), every interval: Duration? = nil, curve: UnitCurve = .easeOut) {
            self.curve = curve
            self.duration = duration
            self.interval = max(.zero, interval ?? Display.ID.main.mode?.refreshInterval ?? .zero)
        }

        func levels(from start: Float, to end: Float) -> some RandomAccessCollection<Float> {
            let span = duration.lowerBound + (duration.upperBound - duration.lowerBound) * Double(min(1, abs(end - start)))
            let count = interval > .zero && start != end ? max(1, Int(exactly: (span / interval).rounded()) ?? 1) : 1
            return (1...count).lazy.map { index in
                let progress = Float(curve.value(at: Double(index) / Double(count)))
                return index == count ? end : start + (end - start) * progress
            }
        }
    }

    private let clock: any Clock<Duration>
    private let transition: Transition
    private let read: @Sendable () -> Float?
    private let write: @Sendable (Float) throws(WindowServerError) -> Void
    private var goal: Float?
    private var latest = 0

    public init(_ backlight: Backlight, clock: any Clock<Duration> = ContinuousClock(), transition: Transition? = nil) {
        let timing: Transition =
            switch (transition, backlight) {
            case (let supplied?, _): supplied
            case (nil, .display(let id)): Transition(every: id.mode?.refreshInterval)
            case (nil, .keyboard): Transition()
            }
        self.init(clock: clock, transition: timing, read: { backlight.level }, write: { level throws(WindowServerError) in try backlight.setLevel(level) })
    }

    init(clock: any Clock<Duration>, transition: Transition = .init(), read: @escaping @Sendable () -> Float?, write: @escaping @Sendable (Float) throws(WindowServerError) -> Void) {
        (self.clock, self.transition, self.read, self.write) = (clock, transition, read, write)
    }

    @discardableResult public func step(by change: Float) async throws(WindowServerError) -> Float? { try await move { (goal ?? $0) + change } }
    @discardableResult public func move(to level: Float) async throws(WindowServerError) -> Float? { try await move { _ in level } }

    private func move(_ target: (Float) -> Float) async throws(WindowServerError) -> Float? {
        try WindowServerError.checkCancellation()
        latest &+= 1
        let request = latest
        defer { goal = request == latest ? nil : goal }
        switch read() {
        case let start? where (0...1).contains(start):
            let requested = target(start)
            try WindowServerError.require(requested.isFinite, .init(CGError.illegalArgument))
            let end = min(max(requested, 0), 1)
            goal = end
            let changes = transition.levels(from: start, to: end).drop(while: { $0 == start })
            try WindowServerError.checkCancellation()
            let distinct = changes.adjacentPairs().lazy.compactMap { previous, level in previous == level ? nil : level }
            try changes.prefix(1).forEach(write)
            let paced = distinct.async.map { [clock, transition] level in
                try await clock.sleep(for: transition.interval)
                return level
            }
            do throws(any Error) {
                try await paced.prefix { _ in await request == self.latest }.forEach { level in
                    try WindowServerError.checkCancellation()
                    try write(level)
                }
            } catch { throw WindowServerError(error) }
            return end
        case .some, nil: return nil
        }
    }
}
