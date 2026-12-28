using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union GeometricPrimitive(Rectangle3d, Box, Sphere, Cylinder, Cone, TruncatedCone, Torus, Revolution) {
    internal IO<T> Made<T>(Func<Rectangle3d, IO<T>> flat, Func<Box, IO<T>> box, Func<Revolution, IO<T>> round)
        => this switch {
            Rectangle3d { IsValid: true, X.IsSingleton: false, Y.IsSingleton: false } rectangle =>
                flat(new Rectangle3d(rectangle.Plane, Rising(rectangle.X), Rising(rectangle.Y))),
            Box { IsValid: true } solid => box(solid),
            Sphere sphere => round(new(sphere)),
            Cylinder cylinder => round(new(cylinder)),
            Cone cone => round(new(cone)),
            TruncatedCone cone => round(new(cone)),
            Torus torus => round(new(torus)),
            Revolution revolution => round(revolution),
            Rectangle3d or Box => IO.fail<T>(Fault.Of(RhinoReason.Invalid, Value)),
            null => IO.fail<T>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
        };

    private static Interval Rising(Interval side) => new(side.Min, side.Max);
}
