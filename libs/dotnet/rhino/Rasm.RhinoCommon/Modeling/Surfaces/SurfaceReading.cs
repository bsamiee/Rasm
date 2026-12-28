using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Units;
using Rhino;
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

public sealed record SurfaceEvaluation(Point2d Parameter, Point3d Point, Vector3d Normal, Seq<Vector3d> Derivatives) {
    public Option<Vector3d> Partial(int du, int dv)
        => (du, dv, (long)du + dv) switch {
            ( >= 0, >= 0, > 0 and var degree) when degree <= Derivatives.Count && degree * (degree + 1) / 2 - 1 + dv is var index && index < Derivatives.Count
                => Derivatives.At((int)index),
            _ => None,
        };
}

public readonly union RecognizedSurface(Plane, Sphere, Cylinder, Cone, Torus, Extrusion) : IDisposable {
    public static IO<Option<RecognizedSurface>> Of(Tolerances tolerances, Surface surface)
        => Calls.OnGeometry([surface], IO.lift(() => surface switch {
            _ when surface.TryGetPlane(out Plane plane, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(plane)),
            _ when surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(sphere)),
            _ when surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(cylinder)),
            _ when surface.TryGetCone(out Cone cone, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(cone)),
            _ when surface.TryGetTorus(out Torus torus, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(torus)),
            _ => Calls.Maybe(() => surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute)
                    ? extrusion
                    : Calls.Disposed(Seq(extrusion)).Return(default(Extrusion)))
                .Map(static held => held.Map<RecognizedSurface>(static extrusion => extrusion)),
        }).Flatten());

    public static Fin<(Plane Shape, double Deviation)> Planar(Seq<Point3d> points)
        => Plane.FitPlaneToPoints(points, out Plane plane, out double deviation) switch {
            PlaneFitResult.Success when points is [var origin, _, _, ..]
                && new Line(origin, points.MaxBy(origin.DistanceToSquared)) is { IsValid: true } axis
                && points.Exists(point => axis.DistanceTo(point, limitToFiniteSegment: false) > RhinoMath.ZeroTolerance)
                => (plane, deviation),
            var refused => Fault.Of(RhinoReason.Declined, (refused, points.Count)),
        };

    public static Fin<(Sphere Shape, double Deviation)> Spherical(Seq<Point3d> points)
        => Sphere.FitSphereToPoints(points) switch {
            { IsValid: true } sphere => (sphere, points.Map(point => double.Abs(point.DistanceTo(sphere.Center) - sphere.Radius)).Max(0d)),
            _ => Fault.Of(RhinoReason.Declined, points.Count),
        };

    public void Dispose() => (Value as IDisposable)?.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceReading {
    extension(Surface surface) {
        internal IO<NurbsSurface> Nurbs => surface is NurbsSurface nurbs ? IO.pure(nurbs) : Scopes.Acquired(Calls.Of(surface.ToNurbsSurface));

        public Fin<Point2d> Within(Point2d parameter, Option<int> index = default, bool coveringSpace = false) {
            return (Coordinate(SurfaceDirection.U, parameter.X), Coordinate(SurfaceDirection.V, parameter.Y)).Apply((_, _) => parameter).As();

            Fin<Unit> Coordinate(SurfaceDirection axis, double at)
                => Fault.Unless(parameter.IsValid && (surface.Domain(axis.Index).IncludesParameter(at) || (coveringSpace && surface.IsClosed(axis.Index))),
                    RhinoReason.OutOfRange, (axis, at), index);
        }

        public Fin<Point2d> Parameter(GeometryAddress at, Option<int> index = default, bool coveringSpace = false)
            => at switch {
                Point2d parameter => surface.Within(parameter, index, coveringSpace),
                Point3d to => surface.Foot(to, double.PositiveInfinity, index),
                ValueTuple<Point3d, double>(var to, var within) => surface.Foot(to, within, index),
                null => Fault.Of(RhinoReason.Missing, nameof(GeometryAddress), index),
                double or ValueTuple<CurveMeasure, double> or ValueTuple<int, double> => Fault.Of(RhinoReason.Mismatched, (at, surface.ObjectType), index),
            };

        private Fin<Point2d> Foot(Point3d to, double within, Option<int> index)
            => Fault.Unless(surface.ClosestPoint(to, out double u, out double v), RhinoReason.Declined, to, index)
                .Bind(_ => Fault.Unless(surface.PointAt(u, v).DistanceTo(to) <= within, RhinoReason.OutOfRange, (to, within), index))
                .Map(_ => new Point2d(u, v));

        public Fin<SurfaceEvaluation> At(GeometryAddress at, int order = 2)
            => from held in surface.Parameter(at)
               from valid in Fault.Unless(order >= 0 && (order + 1L) * (order + 2L) / 2 <= System.Array.MaxLength / 3, RhinoReason.OutOfRange, order)
               from evaluated in Fault.Unless(surface.Evaluate(held.X, held.Y, order, out Point3d point, out Vector3d[] partials), RhinoReason.Declined, held)
                   .Map(_ => (Point: point, Partials: partials))
               let normal = surface.OrientedNormalAt(held.X, held.Y)
               from regular in Fault.Unless(normal.IsValid && !normal.IsZero, RhinoReason.Invalid, normal)
               select new SurfaceEvaluation(held, evaluated.Point, normal, toSeq(evaluated.Partials ?? []));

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
