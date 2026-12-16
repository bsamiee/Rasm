using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SurfaceDirection {
    public static readonly SurfaceDirection U = new(0, static surface => surface.KnotsU, static (surface, degree) => surface.IncreaseDegreeU(degree));
    public static readonly SurfaceDirection V = new(1, static surface => surface.KnotsV, static (surface, degree) => surface.IncreaseDegreeV(degree));

    public int Index { get; }

    public SurfaceDirection Across => Map(u: V, v: U);

    public Interval Domain(Surface surface) => surface.Domain(Index);

    [UseDelegateFromConstructor]
    public partial NurbsSurfaceKnotList Knots(NurbsSurface surface);

    [UseDelegateFromConstructor]
    public partial bool IncreaseDegree(NurbsSurface surface, int degree);
}

public sealed record SurfacePoint(Point2d Parameter, Point3d Point, Vector3d Normal, Seq<Seq<Vector3d>> Orders) {
    public Option<Vector3d> Partial(int du, int dv)
        => (du, dv, (long)du + dv) switch {
            ( >= 0, >= 0, > 0 and var order) when order <= Orders.Count => Orders[(int)order - 1].At(dv),
            _ => None,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfacePoints {
    extension(Surface surface) {
        public Fin<Point2d> Within(Point2d parameter)
            => (Conversions.Within(SurfaceDirection.U.Domain(surface), parameter.X), Conversions.Within(SurfaceDirection.V.Domain(surface), parameter.Y)).Apply((_, _) => parameter).As();

        public Fin<SurfacePoint> At(Point2d parameter, int order = 2)
            => from held in surface.Within(parameter)
               let normal = surface.NormalAt(held.X, held.Y)
               from point in (
                       Fault.Unless(surface.Evaluate(held.X, held.Y, order, out Point3d at, out Vector3d[] partials), RhinoReason.Declined, held),
                       Fault.Unless(normal != Vector3d.Zero, RhinoReason.Invalid, normal))
                   .Apply((_, _) => new SurfacePoint(
                       held, at, normal, toSeq(Enumerable.Range(1, order).Select(degree => toSeq(partials.AsSpan(degree * (degree + 1) / 2 - 1, degree + 1).ToArray()))).Strict()))
                   .As()
               select point;

        public Seq<double> Breaks(Tolerances tolerances, SurfaceDirection direction, Continuity kind)
            => Spacing.Breaks(tolerances, kind, surface.IsClosed(direction.Index), direction.Domain(surface), (read, start, end, cosAngle, curvature) =>
                Conversions.Present(surface.GetNextDiscontinuity(direction.Index, read, start, end, cosAngle, curvature, out double at), at));
    }

    extension(BrepFace face) {
        public Fin<Point3d> InteriorPoint() => face.TryGetInteriorPoint(out Point3d point) ? point : Fault.Of(RhinoReason.Declined, face.FaceIndex);

        public Fin<(Point3d Point, double Angle)> DraftPoint(Point2d seed, Vector3d pull, double angle, bool onEdge)
            => face.DraftAnglePoint(seed, angle, pull, onEdge, out Point3d point, out double drafted) ? (point, drafted) : Fault.Of(RhinoReason.Declined, (seed, angle));
    }
}
