internal import Foundation
public import ImagingLayout
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPENING]

extension Lens_pupil: @retroactive Equatable {
    public init(
        blades: Int, rotation: Angle = .zero, roundness: Float = 0.35, obstruction: Float = 0, squeeze: Float = 1, skew: Angle = .zero, play: Float = 0, seed: UInt32 = 0, axialColor: Float = 0,
        spherical: Float = 0, coma: Float = 0, astigmatism: Float = 0, barrel: Float = 0, swirl: Angle = .zero
    ) {
        let iris = metal_iris_parameters(
            blades: Int32(clamping: blades), rotation: Float(rotation.radians), roundness: roundness, obstruction: obstruction, squeeze: squeeze, circumradius: 0, skew: Float(skew.radians), play: play,
            seed: seed)
        self.init(iris: iris, axial_color: axialColor, spherical: spherical, coma: coma, astigmatism: astigmatism, barrel: barrel, swirl: Float(swirl.radians))
    }

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }

    public func closed(to fNumber: Float = 1, as closing: imaging_iris_closing = .init()) -> Self {
        var closed = self
        closed.iris = imaging_iris_closed(iris, closing, fNumber)
        return closed
    }
}

// --- [FOCUS]

extension Lens_focus: @retroactive Equatable { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Lens_focus: @retroactive Animatable {
    public var animatableData: AnimatableValues<Float, Float, Float, Float, Float, Float, Float> {
        get { AnimatableValues(log2(focal_length), log2(f_number), sensor_height, 1 / distance, tilt.x, tilt.y, curvature) }
        set {
            let (length, stop, height, nearness, across, up, bend) = newValue.value
            self = Self(focal_length: exp2(length), f_number: exp2(stop), sensor_height: height, distance: 1 / max(nearness, 1e-9), tilt: SIMD2(across, up), curvature: bend)
        }
    }
}

extension Lens {
    internal func filming(_ size: CGSize, pixelLength: CGFloat) -> Self {
        var lens = self
        let height = focus.sensor_height / focus.focal_length
        (lens.projection.width, lens.projection.height) = (UInt32(max(1, size.width / pixelLength)), UInt32(max(1, size.height / pixelLength)))
        lens.projection.size = SIMD2(height * Float(size.width / max(size.height, .leastNormalMagnitude)), height)
        return projection.width > 0 ? self : lens
    }
}
