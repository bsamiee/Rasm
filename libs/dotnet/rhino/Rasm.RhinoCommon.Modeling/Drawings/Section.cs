using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SectionView { Direct, Reflected }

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

public sealed record SectionProfile(int Subject, string Name, Seq<Curve> Curves, Seq<Point3d> Points) {
    public Seq<Brep> Caps { get; init; }

    public Seq<Hatch> Hatches { get; init; }

    internal Seq<GeometryBase> Geometry => [.. Curves, .. Caps, .. Hatches];
}

public sealed record SectionCut(Station Station, Seq<SectionProfile> Profiles, Seq<(SectionView View, HiddenLineShapes Lines)> Background) {
    public Transform ToDrawing(Option<Point3d> anchor = default)
        => Transform.PlaneToPlane(Station.Frame with { Origin = Station.Frame.ClosestPoint(anchor.IfNone(Station.Frame.Origin)) }, Plane.WorldXY);
}

public sealed record SectionShapes : Shapes {
    private readonly Section _drawing;
    private readonly Seq<DrawingSubject> _subjects;

    public Seq<SectionCut> Cuts { get; }

    public override Seq<GeometryBase> Geometry => Cuts.Bind(static cut =>
        cut.Profiles.Bind(static profile => profile.Geometry) + cut.Background.Bind(static row => row.Lines.Geometry)).Strict();

    protected override IEnumerable<IDisposable> Owned => Cuts.AsEnumerable().SelectMany(static cut =>
        cut.Profiles.Bind(static profile => profile.Geometry).AsEnumerable().Concat<IDisposable>(cut.Background.Map(static row => row.Lines).AsEnumerable()));

    internal SectionShapes(Section drawing, Seq<DrawingSubject> subjects, Seq<SectionCut> cuts) => (_drawing, _subjects, Cuts) = (drawing, subjects, cuts);

    // --- [REVISIONS]

    public IO<SectionShapes> Updated(Conditions conditions, Seq<DrawingSubject> subjects)
        => _subjects.IsEmpty
            ? _drawing.Run(conditions, subjects).Bind(made => IO.lift(Dispose).Map(_ => made))
            : _drawing.Hosted(subjects, IO.env.Bind(parent => (
                from valid in IO.lift(() => DrawingSubject.Valid(subjects))
                let held = DrawingSubject.Matched(_subjects, subjects)
                let stations = Cuts.Map(static cut => cut.Station).Strict()
                from fresh in held.Map(static (old, index) => (Old: old, Index: index)).Filter(static row => row.Old.IsNone).MapM(row =>
                    _drawing.Profiled(conditions.Tolerances, stations, subjects[row.Index], row.Index).Map(made => (row.Index, Made: made))).Scoped(Some(parent))
                from background in Cuts.MapM(cut => cut.Background.MapM(row => row.Lines.Revised(conditions, subjects).Map(finish => (row.View, Finish: finish))))
                from updated in IO.lift(() => Joined(subjects, held, fresh.ToFrozenDictionary(static row => row.Index, static row => row.Made), background))
                select updated).Bracket()).BracketFail());

    private Fin<SectionShapes> Joined(Seq<DrawingSubject> subjects, Seq<Option<int>> held, FrozenDictionary<int, Seq<Option<SectionProfile>>> fresh,
        Seq<Seq<(SectionView View, Func<Fin<HiddenLineShapes>> Finish)>> background)
        => from owned in Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated)))
           from drawn in Calls.Each(background, static (rows, _) => Calls.Each(rows, static (row, _) => row.Finish().Map(lines => (row.View, Lines: lines))))
           let cuts = Cuts.Map((cut, at) => {
               FrozenDictionary<int, SectionProfile> standing = cut.Profiles.ToFrozenDictionary(static profile => profile.Subject);
               return new SectionCut(cut.Station, held.Map((old, index) => old.Match(
                   Some: was => Optional(standing.GetValueOrDefault(was)).Map(profile => profile with { Subject = index }),
                   None: () => fresh[index][at])).Somes().Strict(), drawn[at]);
           }).Strict()
           let kept = cuts.Bind(static cut => cut.Profiles).Bind(static profile => profile.Geometry).Strict()
           select Calls.Disposed(toSeq(owned.AsEnumerable().Except<IDisposable>(kept.AsEnumerable(), ReferenceEqualityComparer.Instance)))
               .Return(new SectionShapes(_drawing, subjects, cuts));
}

public sealed record Section(FrameArray Planes) : IOperation<Seq<DrawingSubject>, SectionShapes> {
    public bool Join { get; init; } = true;

    public CloudSection Clouds { get; init; } = new CloudSection.Points();

    public Option<RhinoDoc> Definitions { get; init; }

    public bool HiddenObjects { get; init; }

    public bool ClipCuts { get; init; } = true;

    public bool Caps { get; init; }

    public Seq<SectionView> Background { get; init; }

    public Option<double> Depth { get; init; }

    public bool HiddenCurves { get; init; }

    public bool TangentEdges { get; init; }

    public bool TangentSeams { get; init; }

    public bool Threaded { get; init; } = true;

    public IO<SectionShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects)
        => Hosted(subjects,
            (from token in cancelToken
             from started in token.Active
             from depth in IO.lift(Fault.Unless(Depth.ForAll(static value => value is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Depth))
             from valid in IO.lift(() => DrawingSubject.Valid(subjects))
             from views in IO.lift(() => Calls.Each(subjects.IsEmpty ? [] : Background.Distinct().Strict(), static (view, _) => Conversions.Known(view)))
             from stations in IO.lift(() => Planes.Stations(conditions.Tolerances))
             let work = subjects.Count + stations.Count
             from profiles in subjects.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                 from active in token.Active
                 from made in Profiled(conditions.Tolerances, stations, row.Subject, row.Index)
                 from reported in conditions.Report((row.Index + 1d) / work, token)
                 select made)
             from bounds in IO.lift(() => views.IsEmpty || stations.IsEmpty ? BoundingBox.Empty : subjects.Fold(BoundingBox.Empty, static (box, subject) =>
                 BoundingBox.Union(box, subject.Bounds)))
             from cuts in stations.Map(static (station, index) => (Station: station, Index: index)).MapM(row =>
                 from background in views.Map(static (view, index) => (View: view, Index: index)).MapM(selected =>
                     Scopes.Acquired(Projected(row.Station.Frame, selected.View, bounds, subjects, conditions.Part(subjects.Count + row.Index, work).Part(selected.Index, views.Count)))
                         .Map(lines => (selected.View, Lines: lines)))
                 from reported in conditions.Report((subjects.Count + row.Index + 1d) / work, token)
                 select new SectionCut(row.Station, profiles.Choose(rows => rows[row.Index]).Strict(), background))
             from complete in work is 0 ? conditions.Report(1d, token) : token.Active
             select new SectionShapes(this, subjects, cuts)).BracketFail());

    internal IO<T> Hosted<T>(Seq<DrawingSubject> subjects, IO<T> work)
        => subjects.Exists(static subject => subject.Geometry is InstanceReferenceGeometry)
            ? work.OnMainThread
            : Calls.OnGeometry(Planes.Guides + subjects.Map(static subject => subject.Geometry), work);

    // --- [PROFILES]

    internal IO<Seq<Option<SectionProfile>>> Profiled(Tolerances tolerances, Seq<Station> stations, DrawingSubject subject, int index)
        => Scopes.Captured(
            (from token in cancelToken
             from intersect in Prepared(subject, tolerances.Absolute, token)
             let clips = ClipCuts ? subject.Clips.Distinct().Strict() : []
             from rows in stations.Map(static (station, at) => (station.Frame, Index: at)).MapM(row => {
                 IO<(Seq<Curve> Curves, Seq<Point3d> Points)> cut =
                     from raw in Scopes.Captured(() => intersect(row.Frame), static result => result.Curves ?? [])
                     from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(raw.Accepted, RhinoReason.Declined, (index, row.Frame), row.Index))
                     from curves in Calls.Many(() => raw.Curves, minimum: 0)
                     select (curves, Conversions.Rows(raw.Points));
                 return (clips.IsEmpty ? cut : Clipped(cut, clips, tolerances.Absolute)).Bind(visible => visible.Curves.IsEmpty && visible.Points.IsEmpty
                     ? IO.pure(Option<SectionProfile>.None)
                     : Filled(row.Frame, new SectionProfile(index, subject.Name, visible.Curves, visible.Points), subject.Hatch, tolerances.Absolute, token)
                         .Map(static profile => Some(profile)));
             }).BracketFail()
             select rows).Bracket(), static rows => rows.Somes().Bind(static profile => profile.Geometry).AsEnumerable());

    private IO<Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)>> Prepared(DrawingSubject subject, double tolerance, CancellationToken token)
        => (subject.Geometry, Clouds) switch {
            (PointCloud cloud, CloudSection.Fitted fit) =>
                from limits in IO.lift(Fault.Unless(fit.Slab is >= 0d and < double.PositiveInfinity && fit.Spacing is >= 0d and < double.PositiveInfinity
                    && fit.Fit.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, fit))
                from forms in IO.lift(Fault.Unless(fit.Spline || fit.Polyline, RhinoReason.Missing, fit))
                from source in subject.Xform.IsIdentity ? IO.pure(cloud) : Scopes.Acquired(Calls.Copied(cloud))
                    .Bind(copy => Calls.Accepted(() => copy.Transform(subject.Xform)).Map(_ => copy))
                select new Func<Plane, (bool, Curve[], Point3d[])>(plane => (true,
                    source.CreateSectionCurve(plane, tolerance, fit.Slab, fit.Spacing, fit.Open, fit.Spline, fit.Polyline, fit.Fit.IfNone(tolerance)), [])),
            (InstanceReferenceGeometry, _) when Definitions.IsNone =>
                IO.fail<Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)>>(Fault.Of(RhinoReason.Missing, nameof(Definitions))),
            _ =>
                from cache in use(static () => new PlaneIntersectionCache())
                select new Func<Plane, (bool, Curve[], Point3d[])>(plane => (
                    Intersection.GeometryPlane(subject.Geometry, plane, tolerance, Join, Clouds is CloudSection.Points,
                        HiddenObjects, Definitions.ValueUnsafe(), subject.Xform, cache, token, out Curve[] curves, out Point3d[] points), curves, points)),
        };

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

    private IO<SectionProfile> Filled(Plane plane, SectionProfile cut, Option<SectionHatch> hatch, double tolerance, CancellationToken token) {
        Seq<Curve> loops = Caps || hatch.IsSome ? cut.Curves.Filter(static curve => curve.IsClosed).Strict() : [];
        return loops.IsEmpty ? IO.pure(cut) :
            IO.env.Bind(parent => (
                from local in IO.env
                from caps in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance))).Scoped(Some(Caps ? parent : local))
                from hatches in (
                    from pattern in hatch.ToSeq()
                    from cap in caps
                    from face in toSeq(Range(0, cap.Faces.Count))
                    select (Pattern: pattern, Cap: cap, Face: face)).MapM(row =>
                    Hatched(plane, row.Pattern, row.Cap, row.Face, token).Scoped(Some(parent)))
                select cut with { Caps = Caps ? caps : [], Hatches = hatches }).Bracket());
    }

    private static IO<Hatch> Hatched(Plane plane, SectionHatch pattern, Brep cap, int face, CancellationToken token)
        => from active in token.Active
           from valid in IO.lift(Fault.Unless(pattern.PatternIndex >= 0 && double.IsFinite(pattern.Rotation)
               && pattern.Scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, pattern))
           from hatch in Scopes.Acquired(Calls.Of(() => Hatch.CreateFromBrep(cap, face, pattern.PatternIndex, 0d, pattern.Scale, plane.Origin)))
           from rotated in IO.lift(() => {
               Plane basis = hatch.Plane;
               Vector3d direction = double.Cos(pattern.Rotation) * plane.XAxis + double.Sin(pattern.Rotation) * plane.YAxis;
               hatch.PatternRotation = double.Atan2(direction * basis.YAxis, direction * basis.XAxis);
           })
           select hatch;

    // --- [BACKGROUND]

    private IO<HiddenLineShapes> Projected(Plane plane, SectionView view, BoundingBox bounds, Seq<DrawingSubject> subjects, Conditions conditions)
        => (from camera in use(static () => ViewportInfo.DefaultTop)
            from posed in IO.lift(() => Aimed(camera, plane, view, bounds, conditions.Tolerances.Absolute))
            from lines in new HiddenLines(camera) {
                Onto = plane,
                Clips = plane.Cons(Depth.Map(distance => new Plane(plane.Origin - distance * plane.ZAxis, plane.YAxis, plane.XAxis)).ToSeq()),
                SectionCuts = false,
                HiddenCurves = HiddenCurves,
                TangentEdges = TangentEdges,
                TangentSeams = TangentSeams,
                OccludingSections = view is SectionView.Direct,
                Threaded = Threaded,
                FitDepth = false,
            }.Run(conditions, subjects)
            select lines).Bracket();

    private static Fin<Unit> Aimed(ViewportInfo camera, Plane plane, SectionView view, BoundingBox bounds, double tolerance)
        => from limits in Fault.Unless(plane.DistanceTo(bounds, out double min, out double max) && bounds.IsValid, RhinoReason.Invalid, bounds)
            .Map(_ => (Min: min, Max: max))
           let target = plane.ClosestPoint(bounds.Center)
           let margin = bounds.Diagonal.Length + tolerance
           let sight = view switch {
               SectionView.Direct => (Offset: double.Max(limits.Max, 0d) + margin, Direction: -plane.ZAxis),
               SectionView.Reflected => (Offset: double.Min(limits.Min, 0d) - margin, Direction: plane.ZAxis),
           }
           let side = Vector3d.CrossProduct(camera.CameraDirection, sight.Direction)
           from clear in Fault.Unless(side.IsTiny() || camera.SetCameraUp(side), RhinoReason.Declined, side)
           from aimed in Fault.Unless(camera.SetCameraDirection(sight.Direction) && camera.SetCameraUp(plane.YAxis), RhinoReason.Declined, plane)
           from placed in Fault.Unless(camera.SetCameraLocation(target + sight.Offset * plane.ZAxis) && camera.SetFrustumNearFar(bounds), RhinoReason.Declined, target)
           select ignore(camera.TargetPoint = target);
}
