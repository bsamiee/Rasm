internal import Algorithms
internal import CoreGraphics
public import Desktop
internal import Foundation
internal import MacOSSPI
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Backlight: Hashable, Sendable {
    case display(Display.ID)
    case keyboard(UInt64)

    private static let keyboardClient = Mutex(isKeyboardBrightnessAvailable() ? KeyboardBrightnessClient() : nil)

    public static var keyboards: [Self] {
        keyboardClient.withLock { client in
            let ids = client?.keyboards()?.map(\.uint64Value) ?? []
            let (external, builtIn) = ids.partitioned { id in client?.isBuiltIn(id) == true }
            return (builtIn + external).map(Self.keyboard)
        }
    }

    public var level: Float? {
        switch self {
        case .display(let id):
            var level: Float = 0
            let status = unsafe DisplayServicesCanChangeBrightness?(id.rawValue) == true ? DisplayServicesGetBrightness?(id.rawValue, &level) : nil
            return status == .success ? level : nil
        case .keyboard(let id): return Self.keyboardClient.withLock { client in client?.brightness(of: id) }
        }
    }

    public func setLevel(_ level: Float) throws(WindowServerError) {
        let status: CGError =
            switch self {
            case .display(let id): DisplayServicesSetBrightness?(id.rawValue, level) ?? .notImplemented
            case .keyboard(let id): Self.keyboardClient.withLock { client in client.map { client in client.setBrightness(level, of: id) ? .success : .cannotComplete } ?? .notImplemented }
            }
        try WindowServerError.check(status)
    }
}

public actor BacklightDimmer {
    private static let interval = Duration.seconds(1) / 60

    private let clock: any Clock<Duration>
    private let read: @Sendable () -> Float?
    private let write: @Sendable (Float) throws(WindowServerError) -> Void
    private var goal: Float?
    private var latest = 0

    public init(_ backlight: Backlight, clock: any Clock<Duration> = ContinuousClock()) {
        self.init(clock: clock, read: { backlight.level }, write: { level throws(WindowServerError) in try backlight.setLevel(level) })
    }

    init(clock: any Clock<Duration>, read: @escaping @Sendable () -> Float?, write: @escaping @Sendable (Float) throws(WindowServerError) -> Void) {
        (self.clock, self.read, self.write) = (clock, read, write)
    }

    @discardableResult public func step(by change: Float) async throws(WindowServerError) -> Float? {
        switch goal ?? read() {
        case let start?: try await move(to: start + change)
        case nil: nil
        }
    }

    @discardableResult public func move(to level: Float) async throws(WindowServerError) -> Float? {
        switch read() {
        case let start?:
            let end = min(max(level, 0), 1)
            latest += 1
            let request = latest
            goal = end
            defer { goal = request == latest ? nil : goal }
            try await follow(Self.levels(from: start, to: end)[...], for: request)
            return end
        case nil: return nil
        }
    }

    private func follow(_ levels: ArraySlice<Float>, for request: Int) async throws(WindowServerError) {
        switch (levels.first, request == latest) {
        case (let level?, true):
            try write(level)
            do { try await clock.sleep(for: Self.interval) } catch {}
            try await follow(levels.dropFirst(), for: request)
        case (nil, _), (_, false): ()
        }
    }

    static func levels(from start: Float, to end: Float) -> [Float] {
        let duration = Duration.milliseconds(80) + .milliseconds(220) * Double(min(1, abs(end - start)))
        let count = max(1, Int((duration / interval).rounded()))
        return (1...count).map { index in
            let left = 1 - Float(index) / Float(count)
            return end + (start - end) * left * left
        }
    }
}
