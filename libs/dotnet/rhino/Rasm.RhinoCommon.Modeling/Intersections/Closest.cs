using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Rhino.Geometry.Intersect;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ClosestPoint(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal) {
    public Option<Vector3d> Tangent { get; init; }
}

public sealed record ClosestPair(ClosestPoint OnSubject, ClosestPoint OnOther, double Distance) {
    public Option<int> Candidate { get; init; }
}

public closed record Closest {
    public sealed record ToPoint(Point3d Point) : Closest;
    public sealed record ToAny(Seq<GeometryBase> Candidates) : Closest;
    public sealed record ToMesh(Mesh Mesh) : Closest {
        public bool Threaded { get; init; } = true;
    }

    public Option<double> Within { get; init; }

    // --- [PAIRS]

    public IO<Option<ClosestPair>> Run(GeometryBase subject)
        => (this switch {
            ToPoint held => Calls.OnGeometry([subject], IO.lift(() => Foot(subject, held.Point, Within)
                .Map(foot => foot.Map(on => new ClosestPair(on, new ClosestPoint(held.Point, None, [], None), on.Point.DistanceTo(held.Point)))))),
            ToAny held when subject is Curve curve => Calls.OnGeometry(held.Candidates.Add(curve), Paired(curve, held.Candidates)),
            ToMesh held when subject is Mesh mesh => Calls.OnGeometry([mesh, held.Mesh], IO.lift(() => Native.Available
                ? Reach(Within).Bind(_ => Measured(mesh, held.Mesh, held.Threaded))
                : Fault.Of(RhinoReason.Unavailable, nameof(ToMesh)))),
            ToAny or ToMesh => IO.fail<Option<ClosestPair>>(Fault.Of(RhinoReason.Mismatched, subject.ObjectType)),
        }).Bind(found => IO.lift(found.IsSome || Within.IsSome ? Fin.Succ(found) : Fault.Of(RhinoReason.Missing, subject.ObjectType)));

    private IO<Option<ClosestPair>> Paired(Curve curve, Seq<GeometryBase> candidates)
        => from reach in IO.lift(Reach(Within))
           from token in cancelToken
           from indexed in IO.lift(() => Native.Available ? Search.Indexed(candidates.Add(curve), token) : unit)
           from found in IO.lift(Fin<Option<ClosestPair>> () => {
               bool hit = curve.ClosestPoints(candidates, out Point3d onCurve, out Point3d onObject, out int which, reach);
               return hit switch {
                   false => Option<ClosestPair>.None,
                   true when which < 0 || which >= candidates.Count => Fault.Of(RhinoReason.Mismatched, candidates.Count, which),
                   true => (Foot(curve, onCurve, None), Foot(candidates[which], onObject, None))
                       .Apply((subject, other) => Some(new ClosestPair(subject.IfNone(new ClosestPoint(onCurve, None, [], None)),
                           other.IfNone(new ClosestPoint(onObject, None, [], None)), onCurve.DistanceTo(onObject)) { Candidate = which })).As(),
               };
           })
           select found.Filter(pair => Within.ForAll(limit => pair.Distance <= limit));

    [SupportedOSPlatform("macos")]
    private unsafe Fin<Option<ClosestPair>> Measured(Mesh first, Mesh second, bool threaded)
        => Native.Value<rhino_mesh_proximity>((first.ObjectType, second.ObjectType), pair => ModelingNative.rhino_closest_points_read(
                (void*)Interop.NativeGeometryConstPointer(first), (void*)Interop.NativeGeometryConstPointer(second),
                Conversions.Unset(Within.Filter(double.IsFinite)), threaded, pair), first, second)
            .Found
            .Map(found => found.Map(pair => new ClosestPair(Located(first, pair.a), Located(second, pair.b), pair.a.point.DistanceTo(pair.b.point))));

    private static ClosestPoint Located(Mesh mesh, rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), LanguageExt.Seq.createRange((ReadOnlySpan<double>)at.weights),
            Conversions.Present(mesh.NormalAt(at.face, at.weights[0], at.weights[1], at.weights[2], at.weights[3])));

    // --- [FEET]

    public static Fin<Option<ClosestPoint>> Foot(GeometryBase subject, Point3d point, Option<double> within)
        => from reach in Reach(within)
           from valid in Fault.Unless(point.IsValid, RhinoReason.Invalid, point)
           from foot in Reached(subject, point, reach)
           select foot.Filter(held => held.Point.IsValid && within.ForAll(limit => held.Point.DistanceTo(point) <= limit));

    public static Fin<double> Distance(GeometryBase subject, Point3d point)
        => Foot(subject, point, None).Bind(foot => foot.Map(held => held.Point.DistanceTo(point)).ToFin(Fault.Of(RhinoReason.Missing, (subject.ObjectType, point))));

    private static Fin<Option<ClosestPoint>> Reached(GeometryBase subject, Point3d point, double reach)
        => subject switch {
            Curve curve => curve.ClosestPoint(point, out double t, reach) && curve.PointAt(t) is var at
                ? Some(new ClosestPoint(at, curve is PolyCurve polycurve ? Some(new ComponentIndex(ComponentIndexType.PolycurveSegment, polycurve.SegmentIndex(t))) : None,
                    [t], None) { Tangent = Conversions.Present(curve.TangentAt(t)).Filter(static direction => !direction.IsZero) })
                : None,
            BrepFace face => face.ClosestPointOnFace(point, out double u, out double v, reach) && face.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, Some(new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex)), [u, v], Conversions.Present(face.OrientedNormalAt(u, v))))
                : None,
            Extrusion { CapCount: > 0 } extrusion => Capped(extrusion, point, reach),
            Surface surface => surface.ClosestPoint(point, out double u, out double v) && surface.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, None, [u, v], Conversions.Present(surface.NormalAt(u, v))))
                : None,
            Brep brep => brep.ClosestPoint(point, out Point3d at, out ComponentIndex component, out double s, out double t, reach, out Vector3d normal)
                ? Some(component.ComponentIndexType is ComponentIndexType.BrepEdge
                    ? new ClosestPoint(at, component, [s], None) { Tangent = Conversions.Present(normal) }
                    : new ClosestPoint(at, component, [s, t], Conversions.Present(normal)))
                : None,
            Mesh mesh => Optional(mesh.ClosestMeshPoint(point, reach)).Map(found => new ClosestPoint(
                found.Point, Some(found.ComponentIndex), found.ComponentIndex.ComponentIndexType switch {
                    ComponentIndexType.MeshFace => toSeq(found.T),
                    ComponentIndexType.MeshTopologyEdge => [found.EdgeParameter],
                    _ => [],
                }, Conversions.Present(mesh.NormalAt(found)))),
            SubD subd => subd.ClosestPoint(point, out Point3d at, out SubDComponentParameter on, reach)
                ? Some(new ClosestPoint(at, Some(on.ComponentIndex),
                    on.IsFaceParameter ? [on.FaceCornerIndex, on.FaceCornerParameters.X, on.FaceCornerParameters.Y] : on.IsEdgeParameter ? [on.EdgeParameter] : [],
                    Conversions.Present(subd.Evaluate(on, out _, out Vector3d normal), normal)))
                : None,
            Point held => Some(new ClosestPoint(held.Location, None, [], None)),
            PointCloud cloud => Conversions.Present(cloud.ClosestPoint(point)).Map(index => new ClosestPoint(
                cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [],
                cloud.ContainsNormals ? Conversions.Present(cloud[index].Normal) : None)),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    private static Fin<Option<ClosestPoint>> Capped(Extrusion extrusion, Point3d point, double reach) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Reached(solid, point, reach));
    }

    internal static Fin<double> Reach(Option<double> within)
        => within.Match(
            Some: static reach => Fault.Unless(reach > 0d, RhinoReason.OutOfRange, reach).Map(_ => double.IsPositiveInfinity(reach) ? 0d : reach),
            None: static () => 0d);
}

public closed record Interior {
    public sealed record Solid : Interior {
        public Brep Brep { get; }

        private Solid(Brep brep) => Brep = brep;

        [MethodShape]
        public static Fin<Solid> Validated(Brep brep) => Fault.Unless(brep.IsSolid, RhinoReason.Invalid, brep.ObjectType).Map(_ => new Solid(brep));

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

    // --- [OWNERSHIP]

    internal IO<Interior> Detached
        => this switch {
            Solid solid => DetachedFrom(solid.Brep, Solid.Validated),
            Closed closed => DetachedFrom(closed.Mesh, Closed.Validated),
            Planar planar => DetachedFrom(planar.Curve, curve => Planar.Validated(curve, planar.Plane)),
        };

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
