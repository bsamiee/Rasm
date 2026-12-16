using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ClosestPoint(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal);

public sealed record ClosestPair(ClosestPoint OnSubject, ClosestPoint OnOther, double Distance) {
    public Option<int> Candidate { get; init; }
}

public closed record Closest {
    public Option<double> Within { get; init; }

    public sealed record ToPoint(Point3d Point) : Closest;
    public sealed record ToAny(Seq<GeometryBase> Candidates) : Closest;
    public sealed record ToMesh(Mesh Mesh) : Closest {
        public bool Threaded { get; init; } = true;
    }

    // --- [RUN]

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
                (void*)Interop.NativeGeometryConstPointer(first), (void*)Interop.NativeGeometryConstPointer(second), Conversions.Unset(Within.Filter(double.IsFinite)), threaded, pair), first, second)
            .Found
            .Map(found => found.Map(pair => new ClosestPair(Located(first, pair.a), Located(second, pair.b), pair.a.point.DistanceTo(pair.b.point))));

    private static ClosestPoint Located(Mesh mesh, rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), toSeq(((ReadOnlySpan<double>)at.weights).ToArray()),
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
                ? Some(new ClosestPoint(at, curve is PolyCurve polycurve ? Some(new ComponentIndex(ComponentIndexType.PolycurveSegment, polycurve.SegmentIndex(t))) : None, [t], Some(curve.TangentAt(t))))
                : None,
            BrepFace face => face.ClosestPointOnFace(point, out double u, out double v, reach) && face.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, Some(new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex)), [u, v], Conversions.Present(face.NormalAt(u, v))))
                : None,
            Extrusion { CapCount: > 0 } extrusion => Capped(extrusion, point, reach),
            Surface surface => surface.ClosestPoint(point, out double u, out double v) && surface.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, None, [u, v], Conversions.Present(surface.NormalAt(u, v))))
                : None,
            Brep brep => brep.ClosestPoint(point, out Point3d at, out ComponentIndex component, out double s, out double t, reach, out Vector3d normal)
                ? Some(new ClosestPoint(at, Some(component), component.ComponentIndexType is ComponentIndexType.BrepEdge ? [s] : [s, t], Conversions.Present(normal)))
                : None,
            Mesh mesh => Optional(mesh.ClosestMeshPoint(point, reach)).Map(found => new ClosestPoint(
                found.Point, Some(found.ComponentIndex), found.ComponentIndex.ComponentIndexType switch {
                    ComponentIndexType.MeshFace => toSeq(found.T),
                    ComponentIndexType.MeshTopologyEdge => [found.EdgeParameter],
                    _ => [],
                }, Conversions.Present(mesh.NormalAt(found)))),
            SubD subd => subd.ClosestPoint(point, out Point3d at, out SubDComponentParameter on, reach)
                ? Some(new ClosestPoint(at, Some(on.ComponentIndex),
                    on.IsFaceParameter ? [on.FaceCornerIndex, on.FaceCornerParameters.X, on.FaceCornerParameters.Y] : on.IsEdgeParameter ? [on.EdgeParameter] : [], None))
                : None,
            Point held => Some(new ClosestPoint(held.Location, None, [], None)),
            PointCloud cloud => Conversions.Present(cloud.ClosestPoint(point)).Map(index => new ClosestPoint(
                cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [], cloud.ContainsNormals ? Conversions.Present(cloud[index].Normal) : None)),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    private static Fin<Option<ClosestPoint>> Capped(Extrusion extrusion, Point3d point, double reach) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Reached(solid, point, reach));
    }

    private static Fin<double> Reach(Option<double> within)
        => within.Match(
            Some: static reach => Fault.Unless(reach > 0d, RhinoReason.OutOfRange, reach).Map(_ => double.IsPositiveInfinity(reach) ? 0d : reach),
            None: static () => 0d);
}

public closed record Interior {
    public sealed record Solid : Interior {
        private Solid(Brep brep) => (Brep, Extent) = (brep, brep.GetBoundingBox(accurate: false));

        public Brep Brep { get; }

        internal BoundingBox Extent { get; }

        [MethodShape]
        public static Fin<Solid> Validated(Brep brep) => Fault.Unless(brep.IsSolid, RhinoReason.Invalid, brep.ObjectType).Map(_ => new Solid(brep));

        public static IO<Solid> Validated(SubD subd, SubDToBrepOptions options)
            => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))).Bind(static brep => IO.lift(Validated(brep))).BracketFail();
    }

    public sealed record Closed : Interior {
        private Closed(Mesh mesh) => (Mesh, Extent) = (mesh, mesh.GetBoundingBox(accurate: false));

        public Mesh Mesh { get; }

        internal BoundingBox Extent { get; }

        [MethodShape]
        public static Fin<Closed> Validated(Mesh mesh)
            => (mesh.IsClosed, mesh.IsManifold()) switch {
                (true, true) => new Closed(mesh),
                var state => Fault.Of(RhinoReason.Invalid, state),
            };
    }

    public sealed record Planar : Interior {
        private Planar(Curve curve, Plane plane) => (Curve, Plane) = (curve, plane);

        public Curve Curve { get; }

        public Plane Plane { get; }

        [MethodShape]
        public static Fin<Planar> Validated(Curve curve, Plane plane)
            => (Fault.Unless(curve.IsClosed, RhinoReason.Invalid, curve.ObjectType), Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)).Apply((_, _) => new Planar(curve, plane)).As();
    }

    // --- [OWNERSHIP]

    internal IO<Interior> Detached
        => this switch {
            Solid { Brep: { IsDocumentControlled: true } brep } => Scopes.Acquired(Calls.Copied(brep)).Bind(static copy => IO.lift(Solid.Validated(copy).Map(static Interior (held) => held))),
            Closed { Mesh: { IsDocumentControlled: true } mesh } => Scopes.Acquired(Calls.Copied(mesh)).Bind(static copy => IO.lift(Closed.Validated(copy).Map(static Interior (held) => held))),
            Planar { Curve: { IsDocumentControlled: true } curve } planar
                => Scopes.Acquired(Calls.Copied(curve)).Bind(copy => IO.lift(Planar.Validated(copy, planar.Plane).Map(static Interior (held) => held))),
            Solid or Closed or Planar => IO.pure(this),
        };

    // --- [SIDES]

    public Fin<PointContainment> Contains(Conditions conditions, Point3d point)
        => this switch {
            Solid solid when point.IsValid && solid.Extent.MinimumDistanceTo(point) > conditions.Tolerances.Absolute => PointContainment.Outside,
            Closed closed when point.IsValid && closed.Extent.MinimumDistanceTo(point) > conditions.Tolerances.Absolute => PointContainment.Outside,
            _ => Distance(conditions, point).Map(signed => double.Abs(signed) <= conditions.Tolerances.Absolute
                ? PointContainment.Coincident
                : signed < 0d ? PointContainment.Inside : PointContainment.Outside),
        };

    public Fin<double> Distance(Conditions conditions, Point3d point)
        => this switch {
            Solid solid => Spatial(conditions.Tolerances, point, solid.Brep, solid.Extent, solid.Brep.IsPointInside),
            Closed closed => Spatial(conditions.Tolerances, point, closed.Mesh, closed.Extent, closed.Mesh.IsPointInside),
            Planar planar => Closest.Distance(planar.Curve, planar.Plane.ClosestPoint(point)).Bind(reach => Signed(reach, conditions.Tolerances, point, within =>
                planar.Curve.Contains(point, planar.Plane, within))),
        };

    private static Fin<double> Spatial(Tolerances tolerances, Point3d point, GeometryBase geometry, BoundingBox extent, Func<Point3d, double, bool, bool> inside)
        => Closest.Distance(geometry, point).Bind(reach => Signed(reach, tolerances, point, within =>
            extent.MinimumDistanceTo(point) <= within && inside(point, within, true) ? PointContainment.Inside : PointContainment.Outside));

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
