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

        mutating func claim(_ share: Int, within bytes: Int) -> Bool {
            let available = pending.isEmpty && (0...(bytes - held)).contains(share)
            held += available ? share : 0
            return available
        }

        mutating func enqueue(_ share: Int) -> Deferred<Reservation, Never> {
            let turn = Deferred<Reservation, Never>()
            pending.append((share, turn))
            return turn
        }

        mutating func granted(within bytes: Int) -> [(share: Int, turn: Deferred<Reservation, Never>)] {
            var granted: [(share: Int, turn: Deferred<Reservation, Never>)] = []
            while let next = pending.first, next.share <= bytes - held {
                held += next.share
                granted.append(pending.removeFirst())
            }
            return granted
        }
    }

    public static let memory = PixelBudget(bytes: Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))

    public let bytes: Int
    private let state = Mutex(State())

    public init(bytes: Int) { self.bytes = max(bytes, 0) }

    public convenience init(ofVolumeHolding url: URL, share: Double = 0.5) throws(RenderingError) {
        try RenderingError.require(share.isFinite, .parameters)
        let capacity = try RenderingError.bridging(as: RenderingError.unwritten) {
            var volume = url
            volume.removeAllCachedResourceValues()
            let values = try volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            return values.volumeAvailableCapacityForImportantUsage.map { Int(clamping: $0) } ?? values.volumeAvailableCapacity
        }
        let free = try max(0, RenderingError.require(capacity, or: .unwritten(nil)))
        self.init(bytes: share >= 1 ? free : Int(Double(free) * max(share, 0)))
    }

    // --- [ADMISSION] -------------------------------------------------------------------

    @discardableResult public func admit(width: Int, height: Int, bytesPerPixel: Int) throws(RenderingError) -> Int {
        try RenderingError.require(width > 0 && height > 0 && bytesPerPixel > 0, .parameters)
        let (pixels, limit) = (Int128(width) * Int128(height), bytes / bytesPerPixel)
        try RenderingError.require(pixels <= Int128(limit), .capacity(Int(clamping: pixels), limit: limit))
        return Int(pixels) * bytesPerPixel
    }

    func admit(_ image: CGImage) throws(RenderingError) -> Int { try admit(width: image.bytesPerRow, height: image.height, bytesPerPixel: 1) }

    func admit(_ alternatives: some Sequence<(width: Int, height: Int, bytesPerPixel: Int)>) throws(RenderingError) -> Int {
        try alternatives.folded(from: 0) { peak, size throws(RenderingError) in try max(peak, admit(width: size.width, height: size.height, bytesPerPixel: size.bytesPerPixel)) }
    }

    // --- [SHARING] ---------------------------------------------------------------------

    public func holding<Value>(_ share: Int, _ work: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let reservation = try await reserve(share)
        defer { extendLifetime(reservation) }
        return try await work()
    }

    func reserveIfAvailable(_ share: Int) -> Reservation? {
        let admitted = !Task.isCancelled && (share == 0 || state.withLock { [bytes] state in state.claim(share, within: bytes) })
        return admitted ? Reservation(of: share, from: self) : nil
    }

    func reserve(_ amount: some BinaryInteger) async throws(RenderingError) -> Reservation {
        try RenderingError.require(amount >= 0 && amount <= bytes, .capacity(Int(clamping: amount), limit: bytes))
        let share = Int(amount)
        try RenderingError.checkCancellation()
        let turn = state.withLock { [bytes] state in state.claim(share, within: bytes) ? nil : state.enqueue(share) }
        switch (turn, await turn?.outcome()) {
        case (nil, _):
            let reservation = Reservation(of: share, from: self)
            try RenderingError.checkCancellation()
            return reservation
        case (_, let .success(reservation)?): return reservation
        case (let turn?, nil):
            advance { state in state.pending.removeAll { entry in entry.turn === turn } }
            throw .cancelled
        }
    }

    func reserve(_ share: Int, unless held: Reservation?) async throws(RenderingError) -> Reservation {
        switch held {
        case let held? where held.budget === self:
            try RenderingError.checkCancellation()
            try RenderingError.require(share >= 0 && share <= held.share, .capacity(share, limit: held.share))
            return held
        default: return try await reserve(share)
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
    fileprivate let share: Int
    let budget: PixelBudget

    fileprivate init(of share: Int, from budget: PixelBudget) { (self.share, self.budget) = (share, budget) }
    deinit { budget.repay(share) }
}
