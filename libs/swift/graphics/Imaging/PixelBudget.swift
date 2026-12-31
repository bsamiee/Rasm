internal import Algorithms
internal import Concurrency
internal import CoreGraphics
internal import DequeModule
internal import Encoding
public import Foundation
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class PixelBudget: Sendable {
    private struct State: Sendable {
        var held = 0
        var pending: Deque<(share: Int, turn: Deferred<Reservation, Never>)> = []

        mutating func granted(within bytes: Int) -> [(share: Int, turn: Deferred<Reservation, Never>)] {
            let totals = pending.lazy.map { entry in Int128(entry.share) }.reductions(Int128(held)) { total, share in total + share }
            let granted = Array(pending.prefix(totals.dropFirst().prefix { total in total <= Int128(bytes) }.count))
            held += granted.lazy.map(\.share).reduce(0, +)
            pending.removeFirst(granted.count)
            return granted
        }
    }

    public static let memory = PixelBudget(bytes: Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))

    public let bytes: Int
    private let state = Mutex(State())

    public init(bytes: Int) { self.bytes = max(bytes, 0) }

    public convenience init(ofVolumeHolding url: URL, share: Double = 0.5) throws(RenderingError) {
        try RenderingError.require(share.isFinite, .parameters)
        let capacity = try RenderingError.bridging(as: RenderingError.unwritten) { try url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity }
        let free = try RenderingError.require(capacity, or: .unwritten(nil))
        self.init(bytes: share >= 1 ? free : Int(Double(free) * max(share, 0)))
    }

    // --- [ADMISSION]

    @discardableResult public func admit(width: Int, height: Int, bytesPerPixel: Int) throws(RenderingError) -> Int {
        try RenderingError.require(width > 0 && height > 0 && bytesPerPixel > 0, .parameters)
        let (pixels, limit) = (Int128(width) * Int128(height), bytes / bytesPerPixel)
        try RenderingError.require(pixels <= Int128(limit), .capacity(Int(clamping: pixels), limit: limit))
        return Int(pixels) * bytesPerPixel
    }

    func admit(_ image: CGImage) throws(RenderingError) -> Int { try admit(width: image.bytesPerRow, height: image.height, bytesPerPixel: 1) }

    func admit(_ alternatives: some Sequence<(width: Int, height: Int, bytesPerPixel: Int)>) throws(RenderingError) -> Int {
        try alternatives.map { size throws(RenderingError) in try admit(width: size.width, height: size.height, bytesPerPixel: size.bytesPerPixel) }.max() ?? 0
    }

    // --- [SHARING]

    public func holding<Value>(_ share: Int, _ work: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let reservation = try await reserve(share)
        defer { extendLifetime(reservation) }
        return try await work()
    }

    func reserve(_ amount: some BinaryInteger) async throws(RenderingError) -> Reservation {
        try RenderingError.require(amount >= 0 && amount <= bytes, .capacity(Int(clamping: amount), limit: bytes))
        let share = Int(amount)
        try RenderingError.checkCancellation()
        let turn = Deferred<Reservation, Never>()
        advance { state in state.pending.append((share, turn)) }
        switch await turn.outcome() {
        case .success(let reservation)?:
            try RenderingError.checkCancellation()
            return reservation
        case nil:
            advance { state in state.pending.removeAll { entry in entry.turn === turn } }
            throw .cancelled
        }
    }

    func reserve(_ share: Int, unless held: Reservation?) async throws(RenderingError) -> Reservation {
        switch held {
        case let held?: held
        case nil: try await reserve(share)
        }
    }

    fileprivate func repay(_ share: Int) { advance { state in state.held -= share } }

    private func advance(_ change: (inout State) -> Void) {
        state.withLock { [bytes] state in
            change(&state)
            return state.granted(within: bytes)
        }.forEach { share, turn in turn.resolve(Reservation(of: share, from: self)) }
    }
}

package final class Reservation: Sendable {
    private let share: Int
    private let budget: PixelBudget

    fileprivate init(of share: Int, from budget: PixelBudget) { (self.share, self.budget) = (share, budget) }
    deinit { budget.repay(share) }
}
