using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Closest(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Interior {
    public sealed record Solid : Interior {
        private readonly BoundingBox _extent;

        private Solid(Brep brep) => (Brep, _extent) = (brep, brep.GetBoundingBox(accurate: false));

        public Brep Brep { get; }

        public static Fin<Solid> Validated(Brep brep) => Fault.Unless(brep.IsSolid, RhinoReason.Invalid, brep.IsSolid).Map(_ => new Solid(brep));

        public static IO<Solid> Validated(SubD subd, SubDToBrepOptions options)
            => Products.Acquired(Products.Of(() => subd.ToBrep(options))).Bind(static brep => IO.lift(Validated(brep))).BracketFail();

        internal bool Holds(Point3d point, double tolerance, bool strictly) => _extent.MinimumDistanceTo(point) <= tolerance && Brep.IsPointInside(point, tolerance, strictly);
    }

    public sealed record Closed : Interior {
        private readonly BoundingBox _extent;

        private Closed(Mesh mesh) => (Mesh, _extent) = (mesh, mesh.GetBoundingBox(accurate: false));

        public Mesh Mesh { get; }

        public static Fin<Closed> Validated(Mesh mesh)
            => from closed in Fin.Succ((mesh.IsClosed, mesh.IsManifold()))
               from valid in Fault.Unless(closed is (true, true), RhinoReason.Invalid, closed)
               select new Closed(mesh);

        internal bool Holds(Point3d point, double tolerance, bool strictly) => _extent.MinimumDistanceTo(point) <= tolerance && Mesh.IsPointInside(point, tolerance, strictly);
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
        => Switch(
            (Point: point, Tolerance: tolerances.Absolute),
            solid: static (at, solid) => solid.Holds(at.Point, at.Tolerance, strictly: true) ? PointContainment.Inside
                : solid.Holds(at.Point, at.Tolerance, strictly: false) ? PointContainment.Coincident
                : PointContainment.Outside,
            closed: static (at, closed) => closed.Holds(at.Point, at.Tolerance, strictly: true) ? PointContainment.Inside
                : closed.Holds(at.Point, at.Tolerance, strictly: false) ? PointContainment.Coincident
                : PointContainment.Outside,
            planar: static (at, planar) => planar.Curve.Contains(at.Point, planar.Plane, at.Tolerance));

    public double Distance(Tolerances tolerances, Point3d point)
        => Switch(
            (Point: point, Tolerance: tolerances.Absolute),
            solid: static (at, solid) => Proximity.Distance(solid.Brep, at.Point) switch {
                var reach when reach > at.Tolerance => solid.Holds(at.Point, at.Tolerance, strictly: true) ? -reach : reach,
                var reach => double.IsNaN(reach) ? reach : 0d,
            },
            closed: static (at, closed) => Proximity.Distance(closed.Mesh, at.Point) switch {
                var reach when reach > at.Tolerance => closed.Holds(at.Point, at.Tolerance, strictly: true) ? -reach : reach,
                var reach => double.IsNaN(reach) ? reach : 0d,
            },
            planar: static (at, planar) => Proximity.Distance(planar.Curve, planar.Plane.ClosestPoint(at.Point)) switch {
                var reach when reach > at.Tolerance => planar.Curve.Contains(at.Point, planar.Plane, at.Tolerance) is PointContainment.Inside ? -reach : reach,
                var reach => double.IsNaN(reach) ? reach : 0d,
            });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Proximity {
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

    private static Fin<Option<T>> Found<T>(bool found, Option<double> limit, Func<T> answer) => Found(found ? Some(answer()) : None, limit);

    private static Fin<Option<T>> Found<T>(Option<T> found, Option<double> limit)
        => found.IsSome || limit.IsSome ? found : Fault.Of(RhinoReason.Missing, nameof(Nearest));

    private static bool Inside(Point3d query, Closest at, Option<double> limit) => limit.ForAll(distance => query.DistanceTo(at.Point) <= distance);
}
