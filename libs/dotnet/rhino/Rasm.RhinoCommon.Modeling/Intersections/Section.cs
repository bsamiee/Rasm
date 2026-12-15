using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SectionSubject {
    public Transform Xform { get; init; } = Transform.Identity;

    public sealed record Shape(GeometryBase Geometry) : SectionSubject;
    public sealed record Cloud(PointCloud Geometry) : SectionSubject {
        public bool AsPoints { get; init; }
    }
    public sealed record Instance(InstanceReferenceGeometry Geometry, RhinoDoc Document) : SectionSubject {
        public bool HiddenObjects { get; init; }
    }

    internal Fin<(GeometryBase Geometry, bool AsPoints, bool HiddenObjects, RhinoDoc? Document)> Operand
        => this switch {
            Shape { Geometry: PointCloud or InstanceReferenceGeometry } shape => Fault.Of(RhinoReason.Mismatched, shape.Geometry.ObjectType),
            Shape shape => (shape.Geometry, false, false, null),
            Cloud cloud => (cloud.Geometry, cloud.AsPoints, false, null),
            Instance instance => (instance.Geometry, false, instance.HiddenObjects, instance.Document),
        };
}

public sealed record SectionShapes(Seq<(Plane Plane, Seq<Curve> Curves, Seq<Point3d> Points)> Cuts) : Shapes<Curve>(Cuts.Bind(static cut => cut.Curves).Strict());

public sealed record Section(FrameArray Planes) : IOperation<SectionSubject, SectionShapes> {
    public bool Join { get; init; } = true;

    public IO<SectionShapes> Run(Conditions conditions, SectionSubject subject)
        => (from operand in IO.lift(subject.Operand)
            from stations in IO.lift(Planes.Stations(conditions.Tolerances))
            from cache in use(static () => new PlaneIntersectionCache())
            from token in cancelToken
            from cuts in Products.OnGeometry([operand.Geometry], Products.Each(stations.Map((station, index) =>
                from cut in IO.lift(() => (
                    Accepted: Intersection.GeometryPlane(operand.Geometry, station.Frame, conditions.Tolerances.Absolute, Join, operand.AsPoints, operand.HiddenObjects, operand.Document,
                        subject.Xform, cache, token, out Curve[] curves, out Point3d[] points),
                    Curves: curves, Points: points))
                from kept in Products.Acquired(Products.Many(() => cut.Curves, required: false))
                from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, station.Frame, index))
                select (Plane: station.Frame, Curves: kept, Points: Conversions.Rows(cut.Points)))).BracketFail())
            select new SectionShapes(cuts)).Bracket();
}
