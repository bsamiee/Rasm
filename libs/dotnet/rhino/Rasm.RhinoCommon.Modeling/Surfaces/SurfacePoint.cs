using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SurfaceDirection {
    public static readonly SurfaceDirection U = new(0, static surface => surface.KnotsU, static (surface, degree) => surface.IncreaseDegreeU(degree));
    public static readonly SurfaceDirection V = new(1, static surface => surface.KnotsV, static (surface, degree) => surface.IncreaseDegreeV(degree));

    public int Index { get; }

    public SurfaceDirection Across => Map(u: V, v: U);

    [UseDelegateFromConstructor]
    public partial NurbsSurfaceKnotList Knots(NurbsSurface surface);

    [UseDelegateFromConstructor]
    public partial bool IncreaseDegree(NurbsSurface surface, int degree);
}

public sealed record SurfacePoint(Point2d Parameter, Point3d Point, Vector3d Normal, Seq<Vector3d> Derivatives) {
    public Option<Vector3d> Partial(int du, int dv)
        => (du, dv, (long)du + dv) switch {
            ( >= 0, >= 0, > 0 and var degree) when degree <= Derivatives.Count && degree * (degree + 1) / 2 - 1 + dv is var index && index < Derivatives.Count
                => Derivatives.At((int)index),
            _ => None,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfacePoints {
    extension(Surface surface) {
        internal IO<NurbsSurface> Nurbs => surface is NurbsSurface nurbs ? IO.pure(nurbs) : Scopes.Acquired(Calls.Of(surface.ToNurbsSurface));

        public Fin<Point2d> Within(Point2d parameter, Option<int> index = default, bool coveringSpace = false) {
            return (Coordinate(SurfaceDirection.U, parameter.X), Coordinate(SurfaceDirection.V, parameter.Y)).Apply((_, _) => parameter).As();

            Fin<Unit> Coordinate(SurfaceDirection axis, double at)
                => Fault.Unless(parameter.IsValid && (surface.Domain(axis.Index).IncludesParameter(at) || (coveringSpace && surface.IsClosed(axis.Index))),
                    RhinoReason.OutOfRange, (axis, at), index);
        }

        public Fin<SurfacePoint> At(Point2d parameter, int order = 2)
            => from held in surface.Within(parameter)
               from valid in Fault.Unless(order >= 0 && (order + 1L) * (order + 2L) / 2 <= System.Array.MaxLength / 3, RhinoReason.OutOfRange, order)
               from evaluated in Fault.Unless(surface.Evaluate(held.X, held.Y, order, out Point3d at, out Vector3d[] partials), RhinoReason.Declined, held)
                   .Map(_ => (Point: at, Partials: partials))
               let normal = surface.OrientedNormalAt(held.X, held.Y)
               from regular in Fault.Unless(normal.IsValid && !normal.IsZero, RhinoReason.Invalid, normal)
               select new SurfacePoint(held, evaluated.Point, normal, toSeq(evaluated.Partials ?? []));

        internal Vector3d OrientedNormalAt(double u, double v) {
            Vector3d normal = surface.NormalAt(u, v);
            return normal.IsValid && surface is BrepFace { OrientationIsReversed: true } ? -normal : normal;
        }

        public Seq<double> Breaks(Tolerances tolerances, SurfaceDirection direction, Continuity kind)
            => Spacing.Breaks(tolerances, kind, surface.IsClosed(direction.Index), surface.Domain(direction.Index), (read, start, end, cosAngle, curvature) =>
                Conversions.Present(surface.GetNextDiscontinuity(direction.Index, read, start, end, cosAngle, curvature, out double at), at));
    }

    extension(BrepFace face) {
        public Fin<Point3d> InteriorPoint() => face.TryGetInteriorPoint(out Point3d point) ? point : Fault.Of(RhinoReason.Declined, face.FaceIndex);

        public Fin<(Point3d Point, double Angle)> DraftPoint(Point2d seed, Vector3d pull, double angle, bool edge = false)
            => face.Within(seed).Bind(held => Fault.Unless(face.DraftAnglePoint(held, angle, pull, edge, out Point3d point, out double drafted), RhinoReason.Declined, (held, angle))
                .Map(_ => (Point: point, Angle: drafted)));
    }
}
