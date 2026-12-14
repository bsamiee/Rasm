using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Closest(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Interior {
    public sealed record Solid : Interior {
        private Solid(Brep brep) => (Brep, Extent) = (brep, brep.GetBoundingBox(accurate: false));

        public Brep Brep { get; }

        internal BoundingBox Extent { get; }

        public static Fin<Solid> Validated(Brep brep) => Fault.Unless(brep.IsSolid, RhinoReason.Invalid, brep.IsSolid).Map(_ => new Solid(brep));

        public static IO<Solid> Validated(SubD subd, SubDToBrepOptions options)
            => Products.Acquired(Products.Of(() => subd.ToBrep(options))).Bind(static brep => IO.lift(Validated(brep))).BracketFail();
    }

    public sealed record Closed : Interior {
        private Closed(Mesh mesh) => (Mesh, Extent) = (mesh, mesh.GetBoundingBox(accurate: false));

        public Mesh Mesh { get; }

        internal BoundingBox Extent { get; }

        public static Fin<Closed> Validated(Mesh mesh)
            => from closed in Fin.Succ((mesh.IsClosed, mesh.IsManifold()))
               from valid in Fault.Unless(closed is (true, true), RhinoReason.Invalid, closed)
               select new Closed(mesh);
    }

    public sealed record Planar : Interior {
        private Planar(Curve curve, Plane plane) => (Curve, Plane) = (curve, plane);

        public Curve Curve { get; }

        public Plane Plane { get; }

        public static Fin<Planar> Validated(Curve curve, Plane plane)
            => (Fault.Unless(curve.IsClosed, RhinoReason.Invalid, curve.IsClosed), Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane))
                .Apply((_, _) => new Planar(curve, plane)).As();
    }

    public PointContainment Contains(Tolerances tolerances, Point3d point)
        => Distance(tolerances, point) switch {
            double.NaN => PointContainment.Unset,
            var signed when Math.Abs(signed) <= tolerances.Absolute => PointContainment.Coincident,
            < 0d => PointContainment.Inside,
            _ => PointContainment.Outside,
        };

    public double Distance(Tolerances tolerances, Point3d point)
        => Switch(
            (Point: point, Tolerance: tolerances.Absolute),
            solid: static (at, solid) => Signed(
                Proximity.Reached(solid.Brep.ClosestPoint(at.Point), at.Point), at.Tolerance,
                within => solid.Extent.MinimumDistanceTo(at.Point) <= within && solid.Brep.IsPointInside(at.Point, within, strictlyIn: true) ? PointContainment.Inside : PointContainment.Outside),
            closed: static (at, closed) => Signed(
                Proximity.Reached(closed.Mesh.ClosestPoint(at.Point), at.Point), at.Tolerance,
                within => closed.Extent.MinimumDistanceTo(at.Point) <= within && closed.Mesh.IsPointInside(at.Point, within, strictlyIn: true) ? PointContainment.Inside : PointContainment.Outside),
            planar: static (at, planar) => Signed(
                Proximity.Distance(planar.Curve, planar.Plane.ClosestPoint(at.Point)), at.Tolerance, within => planar.Curve.Contains(at.Point, planar.Plane, within)));

    private static double Signed(double reach, double tolerance, Func<double, PointContainment> side)
        => reach > RhinoMath.ZeroTolerance
            ? side(Math.Min(tolerance, reach / 2d)) switch {
                PointContainment.Inside => -reach,
                PointContainment.Outside => reach,
                PointContainment.Coincident => 0d,
                PointContainment.Unset => double.NaN,
            }
            : double.IsNaN(reach) ? reach : 0d;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Proximity {
    internal const double Unlimited = 0d;

    public static Fin<Option<Closest>> Nearest(GeometryBase subject, Point3d query, Option<double> limit)
        => from reach in Reach(limit)
           from foot in Foot(subject, query, reach)
           from found in Found(foot.Filter(held => Within(held.At.DistanceTo(query), limit)).Map(static held => held.Closest()), limit)
           select found;

    public static Fin<Option<(Point3d OnCurve, Point3d OnObject, T Geometry)>> Nearest<T>(Curve curve, Seq<T> candidates, Option<double> limit) where T : GeometryBase
        => Reach(limit).Bind(reach => Found(
            Conversions.Present(curve.ClosestPoints(candidates, out Point3d onCurve, out Point3d onObject, out int index, reach), (OnCurve: onCurve, OnObject: onObject, Index: index))
                .Filter(held => Within(held.OnCurve.DistanceTo(held.OnObject), limit))
                .Map(held => (held.OnCurve, held.OnObject, Geometry: candidates[held.Index])),
            limit));

    internal static double Distance(GeometryBase subject, Point3d query)
        => Foot(subject, query, Unlimited).Match(Succ: foot => foot.Map(held => Reached(held.At, query)).IfNone(double.NaN), Fail: static _ => double.NaN);

    internal static Fin<Option<(Point3d At, Func<Closest> Closest)>> Foot(GeometryBase subject, Point3d query, double reach)
        => subject switch {
            Curve curve => curve.ClosestPoint(query, out double t, reach) && curve.PointAt(t) is var at
                ? Some((At: at, Closest: fun(() => new Closest(
                    at, curve is PolyCurve polycurve ? Some(new ComponentIndex(ComponentIndexType.PolycurveSegment, polycurve.SegmentIndex(t))) : None, [t], Some(curve.TangentAt(t))))))
                : None,
            BrepFace face => face.ClosestPointOnFace(query, out double u, out double v, reach) && face.PointAt(u, v) is var at
                ? Some((At: at, Closest: fun(() => new Closest(at, Some(new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex)), [u, v], Some(face.NormalAt(u, v))))))
                : None,
            Extrusion { CapCount: > 0 } extrusion => Capped(extrusion, query, reach),
            Surface surface => surface.ClosestPoint(query, out double u, out double v) && surface.PointAt(u, v) is var at
                ? Some((At: at, Closest: fun(() => new Closest(at, None, [u, v], Some(surface.NormalAt(u, v))))))
                : None,
            Brep brep => brep.ClosestPoint(query, out Point3d at, out ComponentIndex component, out double s, out double t, reach, out Vector3d normal)
                ? Some((At: at, Closest: fun(() => new Closest(at, Some(component), component.ComponentIndexType is ComponentIndexType.BrepEdge ? [s] : [s, t], Some(normal)))))
                : None,
            Mesh mesh => Optional(mesh.ClosestMeshPoint(query, reach)).Map(found => (At: found.Point, Closest: fun(() => new Closest(
                found.Point, Some(found.ComponentIndex), found.ComponentIndex.ComponentIndexType switch {
                    ComponentIndexType.MeshFace => toSeq(found.T),
                    ComponentIndexType.MeshTopologyEdge => [found.EdgeParameter],
                    _ => Seq<double>(),
                }, Some(mesh.NormalAt(found)))))),
            SubD subd => subd.ClosestPoint(query, out Point3d at, out SubDComponentParameter on, reach)
                ? Some((At: at, Closest: fun(() => new Closest(
                    at, Some(on.ComponentIndex), on.IsFaceParameter ? [on.FaceCornerIndex, on.FaceCornerParameters.X, on.FaceCornerParameters.Y] : on.IsEdgeParameter ? [on.EdgeParameter] : [], None))))
                : None,
            PointCloud cloud => Conversions.Present(cloud.ClosestPoint(query)).Map(index => (At: cloud.PointAt(index), Closest: fun(() => new Closest(
                cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [], cloud.ContainsNormals ? Some(cloud[index].Normal) : None)))),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    private static Fin<Option<(Point3d At, Func<Closest> Closest)>> Capped(Extrusion extrusion, Point3d query, double reach) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Foot(solid, query, reach));
    }

    internal static double Reached(Point3d foot, Point3d query) => foot.IsValid ? foot.DistanceTo(query) : double.NaN;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Option<(Closest A, Closest B)>> Between(Mesh a, Mesh b, Option<double> limit, bool threaded = true)
        => IO.lift(() => Reach(limit)).Bind(_ => Native.WithGeometry([a, b], () => {
            rasm_rhino_mesh_proximity result = default;
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_meshes_closest_read((void*)Interop.NativeGeometryConstPointer(a),
                (void*)Interop.NativeGeometryConstPointer(b), Conversions.Unset(limit), threaded, &result);
            return status is rasm_rhino_status.declined ? Option<(Closest A, Closest B)>.None
                : status.ToFin(limit, result).Map(static found => Some((A: Located(found.a), B: Located(found.b))));
        }));

    private static Closest Located(rasm_rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), toSeq(((ReadOnlySpan<double>)at.weights).ToArray()), None);

    private static Fin<double> Reach(Option<double> limit)
        => limit.Match(
            Some: static reach => Fault.Unless(reach > 0d, RhinoReason.OutOfRange, reach).Map(_ => double.IsPositiveInfinity(reach) ? Unlimited : reach),
            None: static () => Unlimited);

    private static Fin<Option<T>> Found<T>(Option<T> found, Option<double> limit)
        => found.IsSome || limit.IsSome ? found : Fault.Of(RhinoReason.Missing, nameof(Nearest));

    private static bool Within(double distance, Option<double> limit) => limit.ForAll(reach => distance <= reach);
}
