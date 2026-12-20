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

    public Seq<Plane> Clips { get; init; }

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
        IO<SectionShapes> sections =
            from valid in IO.lift(() => Fault.Unless(subject is not SectionSubject.Shape { Geometry: PointCloud or InstanceReferenceGeometry },
                RhinoReason.Mismatched, subject.Source.ObjectType))
            from placed in IO.lift(() => Fault.Unless(subject.Xform.IsValid && subject.Xform.TryGetInverse(out _), RhinoReason.Declined, subject.Xform))
            from clips in IO.lift(() => Calls.Each(subject.Clips.Distinct().Strict(), static (clip, index) =>
                Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index).Map(_ => clip)))
            from stations in IO.lift(() => Planes.Stations(tolerances))
            from token in cancelToken
            from intersect in Prepared(subject, tolerances.Absolute, token)
            from cuts in stations.Map(static (station, index) => (station.Frame, Index: index)).MapM(row => {
                IO<(Seq<Curve> Curves, Seq<Point3d> Points)> cut =
                    from raw in Scopes.Captured(() => intersect(row.Frame), static result => result.Curves ?? [])
                    from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(raw.Accepted, RhinoReason.Declined, row.Frame, row.Index))
                    from curves in Calls.Many(() => raw.Curves, minimum: 0)
                    select (curves, Conversions.Rows(raw.Points));
                return (clips.IsEmpty ? cut : Clipped(cut, clips, tolerances.Absolute)).Map(visible => (row.Frame, visible.Curves, visible.Points));
            }).BracketFail()
            select new SectionShapes(cuts);
        return subject is SectionSubject.Instance ? sections.Bracket().OnMainThread : Calls.OnGeometry(Planes.Guides.Add(subject.Source), sections.Bracket());
    }

    private static IO<(Seq<Curve> Curves, Seq<Point3d> Points)> Clipped(IO<(Seq<Curve> Curves, Seq<Point3d> Points)> cut, Seq<Plane> clips, double tolerance) {
        bool Inside(Point3d point) => clips.ForAll(plane => plane.DistanceTo(point) <= tolerance);

        Seq<Interval> Visible(Curve curve) {
            Seq<double> cuts = clips.Bind(plane => {
                using CurveIntersections? events = Intersection.CurvePlane(curve, plane, tolerance);
                return Conversions.Rows(events).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA)).Strict();
            });
            Seq<double> interior = toSeq(cuts.Filter(parameter => curve.Domain.IncludesParameter(parameter, strict: true)).Distinct().Order()).Strict();
            return curve.Domain.T0.Cons(interior).Zip(interior.Add(curve.Domain.T1), static (a, b) => new Interval(a, b))
                .Filter(span => Inside(curve.PointAt(span.Mid))).Strict();
        }

        IO<Seq<Brep>> Trimmed(Seq<Brep> prior, Plane clip)
            => prior.MapM(cap => Scopes.Acquired(Calls.Many(() => cap.Trim(clip, tolerance), minimum: 0)))
                .Map(static pieces => pieces.Flatten().Strict());

        return IO.env.Bind(parent => (
            from result in cut
            let loops = result.Curves.Filter(static curve => curve.IsClosed).Strict()
            from caps in loops.IsEmpty ? IO.pure(Seq<Brep>()) : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance)))
            from visible in clips.FoldM(caps, Trimmed)
            from closed in visible.Bind(static cap => toSeq(cap.Loops)).MapM(loop => Scopes.Acquired(Calls.Of(loop.To3dCurve)).Scoped(Some(parent)))
            from open in result.Curves.Filter(static curve => !curve.IsClosed).MapM(curve => Visible(curve).MapM(span =>
                Scopes.Acquired(Calls.Of(() => curve.Trim(span))).Scoped(Some(parent))))
            select (closed + open.Flatten(), result.Points.Filter(Inside).Strict())).Bracket());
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
