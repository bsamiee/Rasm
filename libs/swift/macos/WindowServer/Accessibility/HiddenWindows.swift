internal import Containers
internal import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

struct HiddenWindows: Sendable {
    enum Answer: Equatable, Sendable {
        case window(CGWindowID)
        case part
        case nothing
        case silence
    }

    enum Lookup: Equatable, Sendable {
        case known(UInt64)
        case unknown(from: UInt64)
        case resting
    }

    private var numbers: BoundedCache<CGWindowID, UInt64>
    private var missed: BoundedCache<CGWindowID, ContinuousClock.Instant>
    private var next: UInt64 = 0

    init(capacity: Int) { (numbers, missed) = (BoundedCache(capacity: capacity), BoundedCache(capacity: capacity)) }

    func lookup(_ id: CGWindowID, at now: ContinuousClock.Instant) -> Lookup {
        switch (numbers.peek(id), missed.peek(id)) {
        case (let number?, _): .known(number)
        case (nil, let retry?) where now < retry: .resting
        case (nil, _): .unknown(from: next)
        }
    }

    mutating func record(_ walked: (found: [CGWindowID: UInt64], next: UInt64), for id: CGWindowID, retryingAt retry: ContinuousClock.Instant) {
        walked.found.forEach { window, number in numbers.insert(number, forKey: window) }
        next = max(next, walked.next)
        switch walked.found[id] {
        case .some: missed.removeValue(forKey: id)
        case nil: missed.insert(retry, forKey: id)
        }
    }

    mutating func forget(_ id: CGWindowID) { numbers.removeValue(forKey: id) }

    static func walk(
        for id: CGWindowID, from first: UInt64, limit: Int, asking ask: (UInt64, _ found: [CGWindowID: UInt64]) throws(WindowServerError) -> Answer
    ) throws(WindowServerError) -> (found: [CGWindowID: UInt64], next: UInt64) {
        var (walked, refusal) = ((found: [CGWindowID: UInt64](), next: first), WindowServerError?.none)
        _ = (0..<UInt64(max(0, limit))).contains { offset in
            let number = first + offset
            switch Result(catching: { () throws(WindowServerError) in try ask(number, walked.found) }) {
            case .success(.window(let window)):
                (walked.found[window], walked.next) = (number, number + 1)
                return window == id
            case .success(.part):
                walked.next = number + 1
                return false
            case .success(.nothing): return false
            case .success(.silence): return true
            case .failure(let error):
                refusal = error
                return true
            }
        }
        return switch refusal {
        case let error?: throw error
        case nil: walked
        }
    }
}
