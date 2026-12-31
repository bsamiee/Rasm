internal import Algorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Backlight: Hashable, Sendable {
    case display(Display.ID)
    case keyboard(UInt64)

    private static let keyboardClient = Mutex(isKeyboardBrightnessAvailable() ? KeyboardBrightnessClient() : nil)

    public static var keyboards: [Self] {
        keyboardClient.withLock { client in
            let ids = client?.keyboards()?.compactMap { number in JSONValue(number).integer.flatMap { UInt64(exactly: $0) } } ?? []
            let (external, builtIn) = ids.partitioned { id in client?.isBuiltIn(id) == true }
            return (builtIn + external).map(Self.keyboard)
        }
    }

    public var level: Float? {
        let reading: Float?
        switch self {
        case .display(let id):
            var level = Float.nan
            let status = unsafe DisplayServicesCanChangeBrightness?(id.rawValue) == true ? DisplayServicesGetBrightness?(id.rawValue, &level) : nil
            reading = status == .success ? level : nil
        case .keyboard(let id): reading = Self.keyboardClient.withLock { client in client?.brightness(of: id) }
        }
        return reading.flatMap { (0...1).contains($0) ? $0 : nil }
    }

    public func setLevel(_ level: Float) throws(WindowServerError) {
        try WindowServerError.require((0...1).contains(level), .init(CGError.illegalArgument))
        let status: CGError =
            switch self {
            case .display(let id): DisplayServicesSetBrightness?(id.rawValue, level) ?? .notImplemented
            case .keyboard(let id): Self.keyboardClient.withLock { client in client.map { client in client.setBrightness(level, of: id) ? .success : .cannotComplete } ?? .notImplemented }
            }
        try WindowServerError.check(status)
    }
}

public actor BacklightDimmer {
    public struct Transition: Hashable, Sendable {
        public let duration: ClosedRange<Duration>
        public let interval: Duration

        public init(over duration: ClosedRange<Duration> = .milliseconds(80) ... .milliseconds(300), every interval: Duration? = nil) {
            self.duration = duration
            self.interval = max(.zero, interval ?? .seconds(1) / 60)
        }

        func levels(from start: Float, to end: Float) -> some RandomAccessCollection<Float> {
            let span = duration.lowerBound + (duration.upperBound - duration.lowerBound) * Double(min(1, abs(end - start)))
            let count = interval > .zero && start != end ? max(1, Int(exactly: (span / interval).rounded()) ?? 1) : 1
            return (1...count).lazy.map { index in
                let left = 1 - Float(index) / Float(count)
                return end + (start - end) * left * left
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
            try changes.first.map(write)
            do throws(any Error) {
                for (previous, level) in changes.adjacentPairs() where previous != level {
                    try await clock.sleep(for: transition.interval)
                    try WindowServerError.checkCancellation()
                    switch request {
                    case latest: try write(level)
                    default: return end
                    }
                }
            } catch { throw WindowServerError(error) }
            return end
        default: return nil
        }
    }
}
