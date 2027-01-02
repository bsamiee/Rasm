using Rhino;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FrameChange(Plane Frame, Vector3d Scale) {
    public static Fin<FrameChange> Of(Plane frame, Transform motion, double angleTolerance = RhinoMath.ZeroTolerance) => (motion.IsValid, motion.IsAffine) switch {
        (true, true) => Moved(frame, motion * frame.Origin, axis => motion * axis, angleTolerance),
        (true, false) => Fault.Of(RhinoReason.Unsupported, motion),
        _ => Fault.Of(RhinoReason.Invalid, motion),
    };

    public static Fin<FrameChange> Of(Plane frame, SpaceMorph morph, double tolerance, double angleTolerance = RhinoMath.ZeroTolerance)
        => Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, tolerance)
            .Bind(_ => Moved(frame, morph.MorphPoint(frame.Origin),
                axis => (morph.MorphPoint(frame.Origin + axis * tolerance) - morph.MorphPoint(frame.Origin - axis * tolerance)) / (2d * tolerance), angleTolerance));

    private static Fin<FrameChange> Moved(Plane frame, Point3d origin, Func<Vector3d, Vector3d> move, double angleTolerance)
        => (move(frame.XAxis), move(frame.YAxis), move(frame.ZAxis)) switch {
            (var x, var y, var z) when x.IsValid && y.IsValid && z.IsValid && !(x.IsTiny() || y.IsTiny() || z.IsTiny()) &&
                new Plane(origin, x, y) is { IsValid: true } placed =>
                x.IsPerpendicularTo(y, angleTolerance) && x.IsPerpendicularTo(z, angleTolerance) && y.IsPerpendicularTo(z, angleTolerance)
                    ? new FrameChange(placed, new Vector3d(x * placed.XAxis, y * placed.YAxis, z * placed.ZAxis))
                    : Fault.Of(RhinoReason.Unsupported, (frame, Axes: (x, y, z))),
            var axes => Fault.Of(RhinoReason.Invalid, (frame, Axes: axes)),
        };
}
