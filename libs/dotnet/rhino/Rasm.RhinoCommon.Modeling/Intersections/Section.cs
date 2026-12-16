using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CloudSection {
    public sealed record Points : CloudSection;

    public sealed record Connected : CloudSection;

    public sealed record Fitted(double Slab, double Spacing) : CloudSection {
        public bool Open { get; init; }

        public bool Spline { get; init; } = true;

        public bool Polyline { get; init; }

        public Option<double> Fit { get; init; }
    }
}

public closed record SectionSubject {
    public Transform Xform { get; init; } = Transform.Identity;

    public sealed record Shape(GeometryBase Geometry) : SectionSubject;
    public sealed record Cloud(PointCloud Geometry) : SectionSubject {
        public CloudSection Form { get; init; } = new CloudSection.Connected();
    }
    public sealed record Instance(InstanceReferenceGeometry Geometry, RhinoDoc Document) : SectionSubject {
        public bool HiddenObjects { get; init; }
    }

    internal Fin<(GeometryBase Geometry, bool AsPoints, bool HiddenObjects, RhinoDoc? Document)> Operand
        => this switch {
            Shape { Geometry: PointCloud or InstanceReferenceGeometry } shape => Fault.Of(RhinoReason.Mismatched, shape.Geometry.ObjectType),
            Shape shape => (shape.Geometry, false, false, null),
            Cloud cloud => (cloud.Geometry, cloud.Form is CloudSection.Points, false, null),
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
                from cut in IO.lift(() => subject switch {
                    SectionSubject.Cloud { Geometry: var cloud, Form: CloudSection.Fitted fitted } => (
                        Accepted: subject.Xform.TryGetInverse(out Transform inverse),
                        Curves: cloud.CreateSectionCurve(
                            new Plane(inverse * station.Frame.Origin, inverse * station.Frame.XAxis, inverse * station.Frame.YAxis), conditions.Tolerances.Absolute,
                            fitted.Slab, fitted.Spacing, fitted.Open, fitted.Spline, fitted.Polyline, fitted.Fit.IfNone(conditions.Tolerances.Absolute)),
                        Points: (Point3d[])[],
                        Placed: subject.Xform),
                    SectionSubject.Cloud or SectionSubject.Shape or SectionSubject.Instance => (
                        Accepted: Intersection.GeometryPlane(operand.Geometry, station.Frame, conditions.Tolerances.Absolute, Join, operand.AsPoints, operand.HiddenObjects, operand.Document,
                            subject.Xform, cache, token, out Curve[] curves, out Point3d[] points),
                        Curves: curves,
                        Points: points,
                        Placed: Transform.Identity),
                })
                from kept in Products.Acquired(Products.Many(() => cut.Curves, required: false))
                from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, station.Frame, index))
                from placed in Products.Accepted(() => cut.Placed.IsIdentity || kept.ForAll(curve => curve.Transform(cut.Placed)))
                select (Plane: station.Frame, Curves: kept, Points: Conversions.Rows(cut.Points)))).BracketFail())
            select new SectionShapes(cuts)).Bracket();
}
