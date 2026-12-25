internal import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

struct FittedSize: Equatable, Sendable {
    private(set) var value: CGSize?
    private var direction = SIMD2<Double>.zero
    private var turns: [Duration] = []

    mutating func follow(_ measured: CGSize, within room: CGSize?, at time: Duration, allowing limit: Int = 4, per span: Duration = .seconds(1)) {
        let asked = CGSize(width: min(measured.width, room?.width ?? .infinity), height: min(measured.height, room?.height ?? .infinity))
        let last = value ?? asked
        let step = SIMD2(asked.width - last.width, asked.height - last.height)
        let recent = (turns.filter { time - $0 < span } + (any(step * direction .< 0) ? [time] : [])).suffix(limit + 1)
        let next = recent.count > limit ? CGSize(width: max(asked.width, last.width), height: max(asked.height, last.height)) : asked
        turns = next == asked ? Array(recent) : recent.map { _ in time }
        direction.replace(with: step, where: step .!= 0)
        value = next
    }
}
