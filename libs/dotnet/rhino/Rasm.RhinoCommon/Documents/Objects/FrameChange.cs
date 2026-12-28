using Rhino;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FrameChange(Plane Frame, Vector3d Scale) {
    public static Fin<FrameChange> Of(Plane frame, Transform motion) => (motion.IsValid, motion.IsAffine) switch {
        (true, true) => Moved(frame, motion * frame.Origin, axis => motion * axis),
        (true, false) => Fault.Of(RhinoReason.Unsupported, motion),
        _ => Fault.Of(RhinoReason.Invalid, motion),
    };

    public static Fin<FrameChange> Of(Plane frame, SpaceMorph morph, double tolerance)
        => Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, tolerance)
            .Bind(_ => Moved(frame, morph.MorphPoint(frame.Origin),
                axis => (morph.MorphPoint(frame.Origin + axis * tolerance) - morph.MorphPoint(frame.Origin - axis * tolerance)) / (2d * tolerance)));

    private static Fin<FrameChange> Moved(Plane frame, Point3d origin, Func<Vector3d, Vector3d> move)
        => (move(frame.XAxis), move(frame.YAxis), move(frame.ZAxis)) switch {
            (var x, var y, var z) when x.IsValid && y.IsValid && z.IsValid && !(x.IsTiny() || y.IsTiny() || z.IsTiny()) &&
                new Plane(origin, x, y) is { IsValid: true } placed =>
                x.IsPerpendicularTo(y, RhinoMath.ZeroTolerance) && x.IsPerpendicularTo(z, RhinoMath.ZeroTolerance) && y.IsPerpendicularTo(z, RhinoMath.ZeroTolerance)
                    ? new FrameChange(placed, new Vector3d(x * placed.XAxis, y * placed.YAxis, z * placed.ZAxis))
                    : Fault.Of(RhinoReason.Unsupported, (frame, Axes: (x, y, z))),
            var axes => Fault.Of(RhinoReason.Invalid, (frame, Axes: axes)),
        };
}
