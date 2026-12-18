using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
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

    internal GeometryBase Source
        => this switch {
            Shape shape => shape.Geometry,
            Cloud cloud => cloud.Geometry,
            Instance instance => instance.Geometry,
        };
}

public sealed record SectionShapes(Seq<(Plane Plane, Seq<Curve> Curves, Seq<Point3d> Points)> Cuts) : Shapes {
    public override Seq<GeometryBase> Geometry => Cuts.Bind(static cut => cut.Curves.Map(static GeometryBase (curve) => curve)).Strict();
}

public sealed record Section(FrameArray Planes) : IOperation<SectionSubject, SectionShapes> {
    public bool Join { get; init; } = true;

    public IO<SectionShapes> Run(Conditions conditions, SectionSubject subject) {
        Tolerances tolerances = conditions.Tolerances;
        Seq<GeometryBase> guides = Planes switch {
            FrameArray.Along along => [.. along.Rail.Guides, subject.Source],
            FrameArray.OnSurface on => [on.Surface, subject.Source],
            FrameArray.Through or FrameArray.Linear or FrameArray.Grid or FrameArray.Polar => [subject.Source],
        };
        IO<SectionShapes> sections =
            from valid in IO.lift(() => Fault.Unless(subject is not SectionSubject.Shape { Geometry: PointCloud or InstanceReferenceGeometry },
                RhinoReason.Mismatched, subject.Source.ObjectType))
            from placed in IO.lift(() => Fault.Unless(subject.Xform.IsValid && subject.Xform.TryGetInverse(out _), RhinoReason.Declined, subject.Xform))
            from stations in IO.lift(() => Planes.Stations(tolerances))
            from token in cancelToken
            from intersect in Prepared(subject, tolerances.Absolute, token)
            from cuts in stations.Map(static (station, index) => (station.Frame, Index: index)).MapM(row =>
                from cut in IO.lift(() => intersect(row.Frame))
                from curves in Scopes.Acquired(Calls.Many(() => cut.Curves, minimum: 0))
                from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(cut.Accepted, RhinoReason.Declined, row.Frame, row.Index))
                select (Plane: row.Frame, Curves: curves, Points: Conversions.Rows(cut.Points))).BracketFail()
            select new SectionShapes(cuts);
        return subject is SectionSubject.Instance ? sections.Bracket().OnMainThread : Calls.OnGeometry(guides, sections.Bracket());
    }

    private IO<Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)>> Prepared(SectionSubject subject, double tolerance, CancellationToken token)
        => subject switch {
            SectionSubject.Cloud { Geometry: var cloud, Form: CloudSection.Fitted fit } =>
                from limits in IO.lift(Fault.Unless(fit.Slab is >= 0d and < double.PositiveInfinity && fit.Spacing is >= 0d and < double.PositiveInfinity
                    && fit.Fit.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, fit))
                from forms in IO.lift(Fault.Unless(fit.Spline || fit.Polyline, RhinoReason.Missing, fit))
                from source in subject.Xform.IsIdentity ? IO.pure(cloud) : Scopes.Acquired(Calls.Copied(cloud))
                    .Bind(copy => Calls.Accepted(() => copy.Transform(subject.Xform)).Map(_ => copy))
                select new Func<Plane, (bool, Curve[], Point3d[])>(plane => (true,
                    source.CreateSectionCurve(plane, tolerance, fit.Slab, fit.Spacing, fit.Open, fit.Spline, fit.Polyline, fit.Fit.IfNone(tolerance)), [])),
            SectionSubject.Shape or SectionSubject.Cloud or SectionSubject.Instance =>
                from cache in use(static () => new PlaneIntersectionCache())
                let instance = subject as SectionSubject.Instance
                select new Func<Plane, (bool, Curve[], Point3d[])>(plane => (
                    Intersection.GeometryPlane(subject.Source, plane, tolerance, Join, subject is SectionSubject.Cloud { Form: CloudSection.Points },
                        instance is { HiddenObjects: true }, instance?.Document, subject.Xform, cache, token, out Curve[] curves, out Point3d[] points), curves, points)),
        };
}
