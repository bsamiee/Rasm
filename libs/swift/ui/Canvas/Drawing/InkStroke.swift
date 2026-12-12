internal import Algorithms
public import CoreGraphics
internal import Desktop
internal import Foundation
public import PaperKit
public import PencilKit

// --- [MODELS] --------------------------------------------------------------------------

struct FinitePoint: Equatable, Hashable, Sendable {
    let x: CGFloat
    let y: CGFloat

    init?(x: CGFloat, y: CGFloat) {
        switch (x, y) {
        case let (x, y) where x.isFinite && y.isFinite:
            self.x = x
            self.y = y
        default: return nil
        }
    }

    init?(_ point: CGPoint) { self.init(x: point.x, y: point.y) }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

struct UnitInterval: RawRepresentable, Equatable, Hashable, Comparable, Sendable {
    static let zero = Self(unchecked: 0)
    static let one = Self(unchecked: 1)

    let rawValue: CGFloat

    init?(rawValue: CGFloat) {
        switch rawValue {
        case 0...1: self.rawValue = rawValue
        default: return nil
        }
    }

    private init(unchecked rawValue: CGFloat) { self.rawValue = rawValue }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct ValidatedStrokePoint: Sendable {
    let strokePoint: PKStrokePoint

    init?(_ point: PKStrokePoint) {
        let offset = point.timeOffset
        let location = point.location
        let size = point.size
        let angles = point.azimuth.isFinite && point.altitude.isFinite
        let dynamics = point.secondaryScale.isFinite && point.threshold.isFinite && point.lateralJitter.isFinite
        switch offset {
        case 0... where offset.isFinite && location.isFinite && size.isFinite && size.width >= 0 && size.height >= 0 && point.opacity.isFinite && point.force.isFinite && angles && dynamics:
            strokePoint = point
        default: return nil
        }
    }

    init?(
        location: FinitePoint, timeOffset: TimeInterval, size: CGSize, opacity: UnitInterval = .one, force: UnitInterval = .one, azimuth: CGFloat = 0, altitude: CGFloat = .pi / 2,
        secondaryScale: CGFloat = 1, threshold: CGFloat = 0, lateralJitter: CGFloat = 0
    ) {
        let point = PKStrokePoint(
            location: location.cgPoint, timeOffset: timeOffset, size: size, opacity: opacity.rawValue, force: force.rawValue, azimuth: azimuth, altitude: altitude, secondaryScale: secondaryScale,
            threshold: threshold, lateralJitter: lateralJitter)
        self.init(point)
    }
}

struct InProgressInkStroke: ~Copyable, Sendable {
    // --- [SESSION]

    let id: UUID
    let randomSeed: UInt32
    private let ink: PKInk
    private let creationDate: Date
    private var confirmed: [PKStrokePoint] = []
    private var forecast: [PKStrokePoint] = []

    init?<RNG: RandomNumberGenerator>(ink: PKInk, creationDate: Date, using rng: inout RNG) {
        self.init(ink: ink, creationDate: creationDate, randomSeed: UInt32.random(in: .min ... .max, using: &rng))
    }

    init?(ink: PKInk, creationDate: Date, randomSeed: UInt32, startingWith point: ValidatedStrokePoint? = nil) {
        switch creationDate.timeIntervalSinceReferenceDate {
        case let time where time.isFinite:
            self.id = UUID()
            self.ink = ink
            self.creationDate = creationDate
            self.randomSeed = randomSeed
            confirmed = point.map { [$0.strokePoint] } ?? []
        default: return nil
        }
    }

    init?(ink: PKInk, creationDate: Date, startingWith point: ValidatedStrokePoint? = nil) {
        self.init(ink: ink, creationDate: creationDate, randomSeed: .random(in: .min ... .max), startingWith: point)
    }

    // --- [INPUT]

    @discardableResult mutating func append(_ validated: ValidatedStrokePoint) -> Bool {
        let point = validated.strokePoint
        switch confirmed.last {
        case let previous? where point.timeOffset < previous.timeOffset: return false
        case let previous? where point.timeOffset == previous.timeOffset && point.location == previous.location && point.force == previous.force:
            let changed = !forecast.isEmpty
            forecast.removeAll(keepingCapacity: true)
            return changed
        default:
            confirmed.append(point)
            forecast.removeAll(keepingCapacity: true)
            return true
        }
    }

    @discardableResult mutating func append(actual: some Collection<ValidatedStrokePoint>, predicted: some Collection<ValidatedStrokePoint> = EmptyCollection<ValidatedStrokePoint>()) -> Bool {
        append(actual: actual.map(\.strokePoint), predicted: predicted.map(\.strokePoint))
    }

    @discardableResult mutating func append(actual: some Collection<PKStrokePoint>, predicted: some Collection<PKStrokePoint> = EmptyCollection<PKStrokePoint>()) -> Bool {
        switch Self.validatedBatch(actual, after: confirmed.last) {
        case let next?:
            switch Self.validatedBatch(predicted, after: next.last ?? confirmed.last) {
            case let predictions?:
                let changed = !forecast.isEmpty || !next.isEmpty || !predictions.isEmpty
                confirmed.append(contentsOf: next)
                forecast = predictions
                return changed
            case nil: return false
            }
        case nil: return false
        }
    }

    private static func validatedBatch(_ batch: some Collection<PKStrokePoint>, after previous: PKStrokePoint?) -> [PKStrokePoint]? {
        let all = chain(CollectionOfOne(previous), batch.lazy.map(Optional.some)).adjacentPairs()
        let validated = all.allSatisfy { earlier, later in later.flatMap(ValidatedStrokePoint.init).map { point in point.strokePoint.timeOffset >= (earlier?.timeOffset ?? 0) } == true }
        return validated ? all.compactMap { earlier, later in earlier?.timeOffset == later?.timeOffset && earlier?.location == later?.location ? nil : later } : nil
    }

    // --- [SNAPSHOTS]

    var preview: PKStroke? { stroke(from: chain(confirmed, forecast)) }

    consuming func finish() -> PKStroke? { stroke(from: confirmed) }

    private func stroke(from controlPoints: some Collection<PKStrokePoint>) -> PKStroke? {
        controlPoints.isEmpty ? nil : PKStroke(ink: ink, path: PKStrokePath(controlPoints: controlPoints, creationDate: creationDate, id: id), randomSeed: randomSeed, id: id)
    }
}

extension PaperMarkup {
    public init(drawing: PKDrawing, bounds: CGRect) {
        self.init(bounds: bounds)
        subelements.append(contentsOf: drawing.strokes)
    }
}

extension PKDrawing {
    public init?(paperMarkup: PaperMarkup) {
        let elements = paperMarkup.subelements
        let decoded: [PKStroke] = elements.ids.compactMap { element in
            switch element {
            case .stroke(let id):
                elements[id].map { stroke in
                    PKStroke(
                        ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed, id: id, renderGroupID: stroke.renderGroupID,
                        renderState: stroke.renderState)
                }
            default: nil
            }
        }
        switch paperMarkup.backgroundColor {
        case nil where decoded.count == elements.count: self.init(strokes: decoded)
        default: return nil
        }
    }
}
