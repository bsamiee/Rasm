public import CoreGraphics
internal import Foundation
internal import ImagingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Aperture: Hashable, Sendable {
    public let blades: Int
    public let rotation: Angle
    public let roundness: CGFloat
    public let obstruction: CGFloat
    public let squeeze: CGFloat
    public let axialColor: CGFloat
    public let spherical: CGFloat
    public let coma: CGFloat
    public let astigmatism: CGFloat
    public let barrel: CGFloat
    public let swirl: Angle
    public let skew: Angle
    public let play: CGFloat
    public let seed: UInt32

    public init(
        blades: Int = 7, rotation: Angle = .zero, roundness: CGFloat = 0.35, obstruction: CGFloat = 0, squeeze: CGFloat = 1, axialColor: CGFloat = 0, spherical: CGFloat = 0, coma: CGFloat = 0,
        astigmatism: CGFloat = 0, barrel: CGFloat = 0, swirl: Angle = .zero, skew: Angle = .zero, play: CGFloat = 0, seed: UInt32 = 0
    ) {
        func held(_ value: CGFloat, _ range: ClosedRange<CGFloat>, or neutral: CGFloat = 0) -> CGFloat { value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : neutral }
        self.blades = min(max(3, blades), Int(iris_most_blades))
        self.rotation = rotation
        self.roundness = held(roundness, -1...1)
        self.obstruction = held(obstruction, 0...0.99)
        self.squeeze = held(squeeze, 0.125...8, or: 1)
        self.axialColor = held(axialColor, -1...1)
        self.spherical = held(spherical, -0.3...1)
        self.coma = held(coma, -0.3...0.3)
        self.astigmatism = held(astigmatism, -0.8...0.8)
        self.barrel = held(barrel, 0...1)
        self.swirl = swirl
        self.skew = .radians(held(skew.radians, 0...0.2))
        self.play = held(play, 0...0.2)
        self.seed = seed
    }

    private var circumradius: Double {
        let count = Double(blades)
        let half = Double.pi / count
        let chord = sin(half)
        let bent = Double(roundness) * chord
        let squared = bent * bent
        let segment = squared < sqrt(Double.ulpOfOne) ? (2.0 / 3.0) * bent * (1 + 0.3 * squared) : (asin(bent) - bent * sqrt(1 - squared)) / squared
        return sqrt(Double.pi / (count * chord * (cos(half) + chord * segment)))
    }

    internal var record: metal_iris_parameters {
        metal_iris_parameters(
            blades: Int32(blades), rotation: Float(rotation.radians), roundness: Float(roundness), obstruction: Float(obstruction), squeeze: Float(squeeze), circumradius: Float(circumradius),
            skew: Float(skew.radians), play: Float(play), seed: seed)
    }

    internal var pupil: Lens_pupil {
        Lens_pupil(
            iris: record, axial_color: Float(axialColor), spherical: Float(spherical), coma: Float(coma), astigmatism: Float(astigmatism), barrel: Float(barrel), swirl: Float(swirl.radians))
    }
}
