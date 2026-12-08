public import CoreGraphics
package import Foundation
public import PaperKit
public import PencilKit

// --- [MODELS] --------------------------------------------------------------------------

package nonisolated struct InProgressInkStroke: ~Copyable, Sendable {
    // --- [SESSION]

    private let ink: PKInk
    private let creationDate: Date
    private let randomSeed: UInt32
    private let id = UUID()

    package init?(ink: PKInk, creationDate: Date, randomSeed: UInt32 = .random(in: .min ... .max)) {
        guard creationDate.timeIntervalSinceReferenceDate.isFinite else { return nil }
        self.ink = ink
        self.creationDate = creationDate
        self.randomSeed = randomSeed
    }

    // --- [INPUT]

    package enum InputError: Error {
        case invalidPositionOrTime
        case decreasingTime
        case nonfiniteRenderingAttributes
    }

    private var points: [PKStrokePoint] = []
    private var actualCount = 0

    @discardableResult package mutating func append(
        actual: some Collection<PKStrokePoint>,
        predicted: some Collection<PKStrokePoint> = EmptyCollection<PKStrokePoint>(),
    ) throws(InputError) -> Bool {
        let previousCount = points.count
        let lastActual = actualCount > 0 ? points[actualCount - 1] : nil
        do throws(InputError) {
            let lastConfirmed = try appendAdvancing(actual, after: lastActual)
            let addedActualCount = points.count - previousCount
            _ = try appendAdvancing(predicted, after: lastConfirmed)
            let replacedPredictions = actualCount < previousCount
            if replacedPredictions { points.removeSubrange(actualCount..<previousCount) }
            actualCount += addedActualCount
            return replacedPredictions || points.count > previousCount
        } catch {
            points.removeLast(points.count - previousCount)
            throw error
        }
    }

    private mutating func appendAdvancing(
        _ batch: some Collection<PKStrokePoint>,
        after previous: PKStrokePoint?,
    ) throws(InputError) -> PKStrokePoint? {
        var previousOffset: TimeInterval = 0
        var latest = previous
        for point in batch {
            let offset = point.timeOffset
            let location = point.location
            guard offset.isFinite, offset >= 0, location.x.isFinite, location.y.isFinite else {
                throw .invalidPositionOrTime
            }
            guard offset >= previousOffset else { throw .decreasingTime }
            let size = point.size
            guard size.width.isFinite, size.height.isFinite, point.opacity.isFinite, point.force.isFinite,
                point.azimuth.isFinite, point.altitude.isFinite, point.secondaryScale.isFinite, point.threshold.isFinite,
                point.lateralJitter.isFinite
            else { throw .nonfiniteRenderingAttributes }
            previousOffset = offset
            if let latest {
                let lastOffset = latest.timeOffset
                guard offset > lastOffset || (offset == lastOffset && location != latest.location) else { continue }
            }
            points.append(point)
            latest = point
        }
        return latest
    }

    // --- [SNAPSHOTS]

    package var preview: PKStroke? {
        stroke(from: points)
    }

    package consuming func finish() -> PKStroke? {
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
        var strokes: [PKStroke] = []
        strokes.reserveCapacity(elements.count)
        for element in elements.ids {
            guard case .stroke(let id) = element, let stroke = elements[id] else { return nil }
            strokes.append(
                PKStroke(
                    ink: stroke.ink,
                    path: stroke.path,
                    transform: stroke.transform,
                    mask: stroke.mask,
                    randomSeed: stroke.randomSeed,
                    id: id,
                    renderGroupID: stroke.renderGroupID,
                    renderState: stroke.renderState,
                )
            )
        }
        self.init(strokes: strokes)
    }
}
