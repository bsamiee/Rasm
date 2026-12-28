internal import AppKit
internal import Fixtures
internal import Foundation
package import PencilKit

// --- [FIXTURES] ------------------------------------------------------------------------

extension PKDrawing {
    package static func maskedMarkerStrokes() throws -> Self {
        let mask = NSBezierPath(rect: CGRect(x: 2, y: 0, width: 15, height: 24))
        mask.appendRect(CGRect(x: 24, y: 0, width: 15, height: 24))
        let ink = PKInk(.marker, color: .blue)
        func identifier(_ seed: UInt8) -> UUID { UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, seed)) }
        let group = identifier(1)
        let points = [5, 18, 35].enumerated().map { index, x in
            PKStrokePoint(location: CGPoint(x: x, y: 12), timeOffset: Double(index) / 10, size: CGSize(width: 5, height: 5), opacity: 0.6, force: 0.8, azimuth: 0, altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: points, creationDate: .testEpoch)
        let strokes = [UInt32(20), 21].enumerated().map { index, seed in
            PKStroke(
                ink: ink, path: path, transform: CGAffineTransform(translationX: CGFloat(index + 1), y: 3), mask: mask, randomSeed: seed, id: identifier(UInt8(seed)), renderGroupID: group,
                renderState: .init(grainOffset: CGPoint(x: 2, y: 5)))
        }

        return try Self(data: Self(strokes: strokes).dataRepresentation())
    }
}
