using System.ComponentModel;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Interior {
    public sealed record Solid : Interior {
        public Brep Brep { get; }

        private Solid(Brep brep) => Brep = brep;

        [MethodShape]
        public static Fin<Solid> Validated(Brep brep) => Fault.Unless(brep.IsSolid, RhinoReason.Invalid, brep.ObjectType).Map(_ => new Solid(brep));

        [Description("A closed brep or extrusion as a solid, held until the scope ends")]
        public static IO<Solid> Of(GeometryBase shape)
            => IO.lift(() => Fault.Unless(shape is Brep { IsSolid: true, IsValid: true } or Extrusion { IsSolid: true, IsValid: true }, RhinoReason.Unsupported, shape.ObjectType))
                .Bind(_ => shape is Extrusion extrusion
                    ? Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true)))
                    : IO.lift(() => Conversions.Cast<Brep>(shape, shape.ObjectType)))
                .Bind(static brep => IO.lift(() => Validated(brep)));

        public static IO<TResult> With<TResult>(SubD subd, SubDToBrepOptions options, Func<Solid, IO<TResult>> read)
            => Calls.OnGeometry([subd], Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))).Bind(static brep => IO.lift(Validated(brep))).Bind(read).Bracket());

        public Fin<Seq<Interval>> Intervals(Tolerances tolerances, Line axis, Interval parameters) {
            Line span = new(axis.PointAt(parameters.T0), axis.PointAt(parameters.T1));
            using LineCurve? path = parameters is { IsValid: true, IsIncreasing: true } && span.IsValid
                ? new LineCurve(span, parameters.T0, parameters.T1)
                : null;
            double absolute = tolerances.Absolute;
            double minimum = absolute / axis.Length;
            return path switch {
                null => Fault.Of(RhinoReason.Invalid, (axis, parameters)),
                _ when Intersection.CurveBrep(path, Brep, absolute, tolerances.Angle, out double[] knots)
                    => toSeq(knots.Where(parameter => parameters.IncludesParameter(parameter))
                        .Append(parameters.T0).Append(parameters.T1).Distinct().Order()
                        .Window(2, static pair => new Interval(pair[0], pair[1]))
                        .Where(piece => piece.Length > minimum && Brep.IsPointInside(axis.PointAt(piece.Mid), absolute, strictlyIn: true))).Strict(),
                _ => Fault.Of(RhinoReason.Declined, (Brep.ObjectType, span)),
            };
        }
    }

    public sealed record Closed : Interior {
        public Mesh Mesh { get; }

        private Closed(Mesh mesh) => Mesh = mesh;

        [MethodShape]
        public static Fin<Closed> Validated(Mesh mesh)
            => (mesh.IsClosed, mesh.IsManifold()) switch {
                (true, true) => new Closed(mesh),
                var state => Fault.Of(RhinoReason.Invalid, state),
            };
    }

    public sealed record Planar : Interior {
        public Curve Curve { get; }

        public Plane Plane { get; }

        private Planar(Curve curve, Plane plane) => (Curve, Plane) = (curve, plane);

        [MethodShape]
        public static Fin<Planar> Validated(Curve curve, Plane plane)
            => (Fault.Unless(curve.IsClosed, RhinoReason.Invalid, curve.ObjectType), Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane))
                .Apply((_, _) => new Planar(curve, plane)).As();
    }

    // --- [FIELDS]

    [Description("Signed distance everywhere, negative inside, to be read while the shape is held")]
    public IO<T> Field<T>(Conditions conditions, Func<ScalarField, IO<T>> sampled)
        => (from held in this switch {
            Solid solid => DetachedFrom(solid.Brep, Solid.Validated),
            Closed closed => DetachedFrom(closed.Mesh, Closed.Validated),
            Planar planar => DetachedFrom(planar.Curve, curve => Planar.Validated(curve, planar.Plane)),
        }
            from bounds in IO.lift(() => (held switch {
                Solid solid => Some<GeometryBase>(solid.Brep),
                Closed closed => Some<GeometryBase>(closed.Mesh),
                Planar => Option<GeometryBase>.None,
            }).Traverse(static shape => shape.GetBoundingBox(accurate: true).ToBounds()).As())
            from value in sampled(new ScalarField.Function(point => held.Distance(conditions, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();

    private IO<Interior> DetachedFrom<T, TInterior>(T geometry, Func<T, Fin<TInterior>> wrap) where T : GeometryBase where TInterior : Interior
        => geometry.IsDocumentControlled
            ? Scopes.Acquired(Calls.Copied(geometry)).Bind(copy => IO.lift(wrap(copy).Map(static Interior (held) => held)))
            : IO.pure(this);

    // --- [SIDES]

    public Fin<PointContainment> Contains(Conditions conditions, Point3d point)
        => Distance(conditions, point).Map(signed => double.Abs(signed) <= conditions.Tolerances.Absolute
            ? PointContainment.Coincident
            : signed < 0d ? PointContainment.Inside : PointContainment.Outside);

    public Fin<double> Distance(Conditions conditions, Point3d point)
        => this switch {
            Solid solid => Spatial(conditions.Tolerances, point, solid.Brep, solid.Brep.IsPointInside),
            Closed closed => Spatial(conditions.Tolerances, point, closed.Mesh, closed.Mesh.IsPointInside),
            Planar planar => Closest.Distance(planar.Curve, planar.Plane.ClosestPoint(point)).Bind(reach => Signed(reach, conditions.Tolerances, point, within =>
                planar.Curve.Contains(point, planar.Plane, within))),
        };

    private static Fin<double> Spatial(Tolerances tolerances, Point3d point, GeometryBase geometry, Func<Point3d, double, bool, bool> inside)
        => Closest.Distance(geometry, point).Bind(reach => Signed(reach, tolerances, point, within =>
            inside(point, within, true) ? PointContainment.Inside : PointContainment.Outside));

    private static Fin<double> Signed(double reach, Tolerances tolerances, Point3d point, Func<double, PointContainment> side)
        => reach switch {
            <= RhinoMath.ZeroTolerance => 0d,
            _ => side(Math.Min(tolerances.Absolute, reach / 2d)) switch {
                PointContainment.Inside => -reach,
                PointContainment.Outside => reach,
                PointContainment.Coincident => 0d,
                PointContainment.Unset => Fault.Of(RhinoReason.Declined, point),
            },
        };
}
