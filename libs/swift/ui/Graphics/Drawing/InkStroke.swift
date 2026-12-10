public import CoreGraphics
public import Foundation
public import PaperKit
public import PencilKit

// --- [MODELS] --------------------------------------------------------------------------

public struct FinitePoint: Equatable, Hashable, Sendable {
    public let x: CGFloat
    public let y: CGFloat

    public init?(x: CGFloat, y: CGFloat) {
        guard x.isFinite, y.isFinite else { return nil }
        self.x = x
        self.y = y
    }

    public init?(_ point: CGPoint) {
        self.init(x: point.x, y: point.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct UnitInterval: RawRepresentable, Equatable, Hashable, Comparable, Sendable {
    public static let zero = Self(unchecked: 0)
    public static let one = Self(unchecked: 1)

    public let rawValue: CGFloat

    public init?(rawValue: CGFloat) {
        guard rawValue.isFinite, rawValue >= 0, rawValue <= 1 else { return nil }
        self.rawValue = rawValue
    }

    private init(unchecked rawValue: CGFloat) {
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct ValidatedStrokePoint: Sendable {
    public let strokePoint: PKStrokePoint

    public init?(_ point: PKStrokePoint) {
        let offset = point.timeOffset
        let location = point.location
        let size = point.size
        guard offset.isFinite, offset >= 0,
            location.x.isFinite, location.y.isFinite,
            size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0,
            point.opacity.isFinite, point.force.isFinite,
            point.azimuth.isFinite, point.altitude.isFinite,
            point.secondaryScale.isFinite, point.threshold.isFinite, point.lateralJitter.isFinite
        else { return nil }
        strokePoint = point
    }

    public init?(
        location: FinitePoint,
        timeOffset: TimeInterval,
        size: CGSize,
        opacity: UnitInterval = .one,
        force: UnitInterval = .one,
        azimuth: CGFloat = 0,
        altitude: CGFloat = .pi / 2,
        secondaryScale: CGFloat = 1,
        threshold: CGFloat = 0,
        lateralJitter: CGFloat = 0,
    ) {
        let point = PKStrokePoint(
            location: location.cgPoint,
            timeOffset: timeOffset,
            size: size,
            opacity: opacity.rawValue,
            force: force.rawValue,
            azimuth: azimuth,
            altitude: altitude,
            secondaryScale: secondaryScale,
            threshold: threshold,
            lateralJitter: lateralJitter,
        )
        self.init(point)
    }
}

public struct InProgressInkStroke: ~Copyable, Sendable {
    // --- [SESSION]

    public let id: UUID
    public let randomSeed: UInt32
    private let ink: PKInk
    private let creationDate: Date
    private var points: [PKStrokePoint] = []
    private var actualCount = 0

    public init?<RNG: RandomNumberGenerator>(ink: PKInk, creationDate: Date, using rng: inout RNG) {
        self.init(ink: ink, creationDate: creationDate, randomSeed: UInt32.random(in: .min ... .max, using: &rng))
    }

    public init?(ink: PKInk, creationDate: Date, randomSeed: UInt32) {
        guard creationDate.timeIntervalSinceReferenceDate.isFinite else { return nil }
        self.id = UUID()
        self.ink = ink
        self.creationDate = creationDate
        self.randomSeed = randomSeed
    }

    public init?(ink: PKInk, creationDate: Date) {
        var generator = SystemRandomNumberGenerator()
        self.init(ink: ink, creationDate: creationDate, using: &generator)
    }

    // --- [INPUT]

    @discardableResult
    public mutating func append(
        actual: some Collection<ValidatedStrokePoint>,
        predicted: some Collection<ValidatedStrokePoint> = EmptyCollection<ValidatedStrokePoint>(),
    ) -> Bool {
        append(actual: actual.map(\.strokePoint), predicted: predicted.map(\.strokePoint))
    }

    @discardableResult
    public mutating func append(
        actual: some Collection<PKStrokePoint>,
        predicted: some Collection<PKStrokePoint> = EmptyCollection<PKStrokePoint>(),
    ) -> Bool {
        let lastActual = actualCount > 0 ? points[actualCount - 1] : nil
        guard let confirmed = Self.validatedBatch(actual, after: lastActual) else { return false }
        let lastConfirmed = confirmed.appended.last ?? lastActual
        guard let forecasted = Self.validatedBatch(predicted, after: lastConfirmed) else { return false }

        let hadPredictions = actualCount < points.count
        if hadPredictions {
            points.removeSubrange(actualCount..<points.count)
        }
        points.append(contentsOf: confirmed.appended)
        actualCount += confirmed.appended.count
        points.append(contentsOf: forecasted.appended)
        return hadPredictions || !confirmed.appended.isEmpty || !forecasted.appended.isEmpty
    }

    private static func validatedBatch(
        _ batch: some Collection<PKStrokePoint>,
        after previous: PKStrokePoint?,
    ) -> (appended: [PKStrokePoint], latest: PKStrokePoint?)? {
        var previousOffset: TimeInterval = 0
        var latest = previous
        var appended: [PKStrokePoint] = []
        appended.reserveCapacity(batch.count)
        for point in batch {
            guard let validated = ValidatedStrokePoint(point)?.strokePoint else { return nil }
            let offset = validated.timeOffset
            guard offset >= previousOffset else { return nil }
            previousOffset = offset
            if let latest {
                let lastOffset = latest.timeOffset
                guard offset > lastOffset || (offset == lastOffset && validated.location != latest.location) else { continue }
            }
            appended.append(validated)
            latest = validated
        }
        return (appended, latest)
    }

    // --- [SNAPSHOTS]

    public var preview: PKStroke? {
        stroke(from: points)
    }

    public consuming func finish() -> PKStroke? {
        stroke(from: points.prefix(actualCount))
    }

    private func stroke(from controlPoints: some Collection<PKStrokePoint>) -> PKStroke? {
        guard !controlPoints.isEmpty else { return nil }
        let path = PKStrokePath(controlPoints: controlPoints, creationDate: creationDate)
        return PKStroke(ink: ink, path: path, randomSeed: randomSeed, id: id)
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
        guard paperMarkup.backgroundColor == nil else { return nil }
        let elements = paperMarkup.subelements
        let decoded: [PKStroke] = elements.ids.compactMap { element in
            guard case .stroke(let id) = element, let stroke = elements[id] else { return nil }
            return PKStroke(
                ink: stroke.ink,
                path: stroke.path,
                transform: stroke.transform,
                mask: stroke.mask,
                randomSeed: stroke.randomSeed,
                id: id,
                renderGroupID: stroke.renderGroupID,
                renderState: stroke.renderState,
            )
        }
        guard decoded.count == elements.count else { return nil }
        self.init(strokes: decoded)
    }
}
