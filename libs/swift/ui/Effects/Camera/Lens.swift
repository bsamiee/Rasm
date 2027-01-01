internal import Foundation
internal import Imaging
public import ImagingLayout
internal import Rendering
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPENING]

extension imaging_lens_pupil {
    public init(
        blades: Int, rotation: Angle = .zero, roundness: Float = 0.35, obstruction: Float = 0, squeeze: Float = 1, skew: Angle = .zero, play: Float = 0, seed: UInt32 = 0, axialColor: Float = 0,
        spherical: Float = 0, coma: Float = 0, astigmatism: Float = 0, barrel: Float = 0, barrelRadius: Float = 1, swirl: Angle = .zero
    ) {
        let iris = imaging_iris(
            blades: Int32(clamping: blades), rotation: Float(rotation.radians), roundness: roundness, obstruction: obstruction, squeeze: squeeze, circumradius: 0, skew: Float(skew.radians),
            play: play, seed: seed)
        self.init(iris: iris, axial_color: axialColor, spherical: spherical, coma: coma, astigmatism: astigmatism, barrel: barrel, barrel_radius: barrelRadius, swirl: Float(swirl.radians))
    }

    func closed() -> Self {
        var closed = self
        closed.iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness)
        return closed
    }
}

// --- [FOCUS]

extension imaging_lens_focus: @retroactive Animatable {
    public var animatableData: AnimatableValues<Float, Float, Float, Float, Float, Float, Float> {
        get { AnimatableValues(log2(focal_length), log2(f_number), sensor_height, 1 / distance, tilt.x, tilt.y, curvature) }
        set {
            let (length, stop, height, nearness, across, up, bend) = newValue.value
            let distance = Self.held(1 / max(nearness, Float.leastNormalMagnitude), at: \.distance)
            self = Self(focal_length: exp2(length), f_number: exp2(stop), sensor_height: height, distance: distance, tilt: SIMD2(across, up), curvature: bend)
        }
    }
}

extension imaging_lens { func stopped(over raster: SIMD2<Int>) -> Self { imaging_lens_stopped(self, UInt32(clamping: max(1, raster.x)), UInt32(clamping: max(1, raster.y))) } }
