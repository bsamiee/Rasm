internal import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

struct FittedSize: Equatable, Sendable {
    private struct Reading: Equatable {
        let measured: CGSize
        let room: CGSize?
    }

    private(set) var value: CGSize?
    private var direction = SIMD2<Double>.zero
    private var turns: [Duration] = []
    private var reading: Reading?

    mutating func read(_ measured: CGSize, within room: CGSize?, at time: Duration) {
        let next = Reading(measured: measured, room: room)
        switch reading {
        case next: ()
        case .some, nil:
            reading = next
            follow(measured, within: room, at: time)
        }
    }

    mutating func rest() { (direction, turns) = (.zero, []) }

    mutating func follow(_ measured: CGSize, within room: CGSize?, at time: Duration, allowing limit: Int = 4, per span: Duration = .seconds(1)) {
        let asked = measured.capped(to: room)
        let last = value?.capped(to: room) ?? asked
        let step = SIMD2(asked.width - last.width, asked.height - last.height)
        let recent = (turns.filter { time - $0 < span } + (any(step * direction .< 0) ? [time] : [])).suffix(limit + 1)
        let next = recent.count > limit ? CGSize(width: max(asked.width, last.width), height: max(asked.height, last.height)) : asked
        turns = next == asked ? Array(recent) : recent.map { _ in time }
        direction.replace(with: step, where: step .!= 0)
        value = next
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { func capped(to room: CGSize?) -> CGSize { CGSize(width: min(width, room?.width ?? .infinity), height: min(height, room?.height ?? .infinity)) } }
