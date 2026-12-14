using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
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

        internal double Reach(Point3d point) => Proximity.Distance(Curve, Plane.ClosestPoint(point));
    }

    public PointContainment Contains(Tolerances tolerances, Point3d point)
        => Switch(
            (Point: point, Tolerance: tolerances.Absolute),
            solid: static (at, solid) => Classified(at.Point, at.Tolerance, solid.Extent, solid.Brep.IsPointInside),
            closed: static (at, closed) => Classified(at.Point, at.Tolerance, closed.Extent, closed.Mesh.IsPointInside),
            planar: static (at, planar) => planar.Curve.Contains(at.Point, planar.Plane, at.Tolerance));

    public double Distance(Tolerances tolerances, Point3d point)
        => Switch(
            (Point: point, Tolerance: tolerances.Absolute),
            solid: static (at, solid) => Signed(at.Point, at.Tolerance, Proximity.Distance(solid.Brep, at.Point), solid.Extent, solid.Brep.IsPointInside),
            closed: static (at, closed) => Signed(at.Point, at.Tolerance, Proximity.Distance(closed.Mesh, at.Point), closed.Extent, closed.Mesh.IsPointInside),
            planar: static (at, planar) => planar.Curve.Contains(at.Point, planar.Plane, at.Tolerance) switch {
                PointContainment.Inside => -planar.Reach(at.Point),
                PointContainment.Coincident => 0d,
                PointContainment.Outside => planar.Reach(at.Point),
                PointContainment.Unset => double.NaN,
            });

    private static PointContainment Classified(Point3d point, double tolerance, BoundingBox extent, Func<Point3d, double, bool, bool> inside)
        => extent.MinimumDistanceTo(point) > tolerance ? PointContainment.Outside
        : inside(point, tolerance, true) ? PointContainment.Inside
        : inside(point, tolerance, false) ? PointContainment.Coincident
        : PointContainment.Outside;

    private static double Signed(Point3d point, double tolerance, double reach, BoundingBox extent, Func<Point3d, double, bool, bool> inside)
        => reach <= tolerance ? 0d
        : extent.MinimumDistanceTo(point) <= tolerance && inside(point, tolerance, true) ? -reach
        : reach;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Proximity {
    public static Fin<Option<Closest>> Nearest(GeometryBase subject, Point3d query, Option<double> limit)
        => subject switch {
            Curve curve => Found(curve.ClosestPoint(query, out double t, limit.IfNone(0d)) ? Some(new Closest(
                curve.PointAt(t), curve is PolyCurve polycurve ? Some(new ComponentIndex(ComponentIndexType.PolycurveSegment, polycurve.SegmentIndex(t))) : None, [t], Some(curve.TangentAt(t)))) : None, limit),
            BrepFace face => Found(face.ClosestPointOnFace(query, out double u, out double v, limit.IfNone(0d)) ? Some(new Closest(
                face.PointAt(u, v), Some(new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex)), [u, v], Some(face.NormalAt(u, v)))) : None, limit),
            Extrusion { CapCount: > 0 } extrusion => Capped(extrusion, query, limit),
            Surface surface => Found(surface.ClosestPoint(query, out double u, out double v) ? Within(query, limit, new Closest(
                surface.PointAt(u, v), None, [u, v], Some(surface.NormalAt(u, v)))) : None, limit),
            Brep brep => Found(brep.ClosestPoint(query, out Point3d point, out ComponentIndex component, out double s, out double t, limit.IfNone(0d), out Vector3d normal) ? Some(new Closest(
                point, Some(component), component.ComponentIndexType is ComponentIndexType.BrepEdge ? [s] : [s, t], Some(normal))) : None, limit),
            Mesh mesh => Found(mesh.ClosestMeshPoint(query, limit.IfNone(0d)) is { } at ? Some(new Closest(
                at.Point, Some(at.ComponentIndex), at.ComponentIndex.ComponentIndexType switch {
                    ComponentIndexType.MeshFace => toSeq(at.T),
                    ComponentIndexType.MeshTopologyEdge => [at.EdgeParameter],
                    _ => Seq<double>(),
                }, Some(mesh.NormalAt(at)))) : None, limit),
            SubD subd => Found(subd.ClosestPoint(query, out Point3d point, out SubDComponentParameter at, limit.IfNone(0d)) ? Some(new Closest(
                point, Some(at.ComponentIndex), at.IsFaceParameter ? [at.FaceCornerIndex, at.FaceCornerParameters.X, at.FaceCornerParameters.Y] : at.IsEdgeParameter ? [at.EdgeParameter] : [], None)) : None, limit),
            PointCloud cloud => Found(cloud.ClosestPoint(query) is >= 0 and var index ? Within(query, limit, new Closest(
                cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [], cloud.ContainsNormals ? Some(cloud[index].Normal) : None)) : None, limit),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    public static Fin<Option<(Point3d OnCurve, Point3d OnObject, T Geometry)>> Nearest<T>(Curve curve, Seq<T> candidates, Option<double> limit) where T : GeometryBase
        => Found(curve.ClosestPoints(candidates, out Point3d onCurve, out Point3d onObject, out int index, limit.IfNone(0d)) ? Some((OnCurve: onCurve, OnObject: onObject, Geometry: candidates[index])) : None, limit);

    internal static double Distance(GeometryBase subject, Point3d query)
        => subject switch {
            Curve curve when curve.ClosestPoint(query, out double t) => Reached(curve.PointAt(t), query),
            BrepFace face when face.ClosestPointOnFace(query, out double u, out double v, 0d) => Reached(face.PointAt(u, v), query),
            Surface surface when surface.ClosestPoint(query, out double u, out double v) => Reached(surface.PointAt(u, v), query),
            Brep brep => Reached(brep.ClosestPoint(query), query),
            Mesh mesh => Reached(mesh.ClosestPoint(query), query),
            SubD subd when subd.ClosestPoint(query, out Point3d point, out _, 0d) => Reached(point, query),
            PointCloud cloud when cloud.ClosestPoint(query) is >= 0 and var index => Reached(cloud.PointAt(index), query),
            _ => double.NaN,
        };

    private static double Reached(Point3d foot, Point3d query) => foot.IsValid ? foot.DistanceTo(query) : double.NaN;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Option<(Closest A, Closest B)>> Between(Mesh a, Mesh b, Option<double> limit, bool threaded = true)
        => Native.WithGeometry([a, b], () => {
            rasm_rhino_mesh_proximity result = default;
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_meshes_closest_read((void*)Interop.NativeGeometryConstPointer(a),
                (void*)Interop.NativeGeometryConstPointer(b), Conversions.Unset(limit), threaded, &result);
            return status is rasm_rhino_status.declined ? Option<(Closest A, Closest B)>.None
                : status.ToFin(limit, result).Map(static found => Some((A: Located(found.a), B: Located(found.b))));
        });

    private static Closest Located(rasm_rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), toSeq(((ReadOnlySpan<double>)at.weights).ToArray()), None);

    private static Fin<Option<Closest>> Capped(Extrusion extrusion, Point3d query, Option<double> limit) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Nearest(solid, query, limit));
    }

    private static Fin<Option<T>> Found<T>(Option<T> found, Option<double> limit)
        => found.IsSome || limit.IsSome ? found : Fault.Of(RhinoReason.Missing, nameof(Nearest));

    private static Option<Closest> Within(Point3d query, Option<double> limit, Closest found)
        => query.DistanceTo(found.Point) <= limit.IfNone(double.PositiveInfinity) ? found : None;
}
