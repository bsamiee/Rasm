using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SectionView { Direct, Reflected }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SectionHatch(int PatternIndex, double Rotation, double Scale) {
    public static Option<SectionHatch> From(SectionStyle style)
        => Conversions.Present(style.HatchIndex).Map(index => new SectionHatch(index, style.HatchRotationRadians, style.HatchScale));
}

public sealed record SectionProfile(int Subject, Seq<Curve> Curves, Seq<Point3d> Points, Seq<Brep> Caps, Seq<Hatch> Hatches) {
    internal Seq<GeometryBase> Geometry => [.. Curves, .. Caps, .. Hatches];
}

public sealed record DrawingSection(Station Station, Seq<SectionProfile> Profiles, Seq<(SectionView View, HiddenLineShapes Lines)> Background) {
    public Transform ToDrawing(Option<Point3d> anchor = default)
        => Transform.PlaneToPlane(Station.Frame with { Origin = Station.Frame.ClosestPoint(anchor.IfNone(Station.Frame.Origin)) }, Plane.WorldXY);
}

public sealed record SectionDrawingShapes(Seq<DrawingSection> Sections) : Shapes {
    public override Seq<GeometryBase> Geometry => Sections.Bind(static section =>
        section.Profiles.Bind(static profile => profile.Geometry) + section.Background.Bind(static background => background.Lines.Geometry)).Strict();
}

public sealed record SectionDrawings(FrameArray Planes) : IOperation<Seq<DrawingSubject>, SectionDrawingShapes> {
    public bool Caps { get; init; }

    public Func<int, Option<SectionHatch>> Hatches { get; init; } = static _ => None;

    public Seq<SectionView> Background { get; init; }

    public Option<double> Depth { get; init; }

    public bool HiddenCurves { get; init; }

    public bool TangentEdges { get; init; }

    public bool TangentSeams { get; init; }

    public bool Threaded { get; init; } = true;

    // --- [RUN]

    public IO<SectionDrawingShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects) {
        Seq<GeometryBase> guides = Planes switch {
            FrameArray.Along along => along.Rail.Guides,
            FrameArray.OnSurface on => [on.Surface],
            FrameArray.Through or FrameArray.Linear or FrameArray.Grid or FrameArray.Polar => [],
        };
        return Calls.OnGeometry(subjects.Map(static subject => subject.Geometry) + guides,
            (from token in cancelToken
             from started in DrawingProgress.Active(token)
             from depth in IO.lift(Fault.Unless(Depth.ForAll(static value => value is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Depth))
             from views in subjects.IsEmpty ? IO.pure(Seq<SectionView>()) : IO.lift(() => Calls.Each(Background.Distinct().Strict(), static (view, index) =>
                 Fault.Unless(Enum.IsDefined(view), RhinoReason.Unsupported, view, index).Map(_ => view)))
             from stations in IO.lift(() => Planes.Stations(conditions.Tolerances))
             let section = new Section(new FrameArray.Through(stations.Map(static station => station.Frame)))
             let work = subjects.Count + stations.Count
             from sources in subjects.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                 from active in DrawingProgress.Active(token)
                 from cut in Scopes.Acquired(section.Run(conditions, SectionOf(row.Subject)))
                 let hatch = cut.Cuts.Exists(static cut => !cut.Curves.IsEmpty) ? Hatches(row.Index) : None
                 from reported in DrawingProgress.Report(conditions, (row.Index + 1d) / work, token)
                 select (Source: row.Index, cut.Cuts, Hatch: hatch))
             let bounds = views.IsEmpty || stations.IsEmpty ? BoundingBox.Empty : subjects.Fold(BoundingBox.Empty, static (box, subject) =>
                 BoundingBox.Union(box, subject.Geometry.GetBoundingBox(subject.Xform)))
             from drawings in stations.Map(static (station, index) => (Station: station, Index: index)).MapM(row =>
                 from active in DrawingProgress.Active(token)
                 from profiles in sources.Filter(source => source.Cuts[row.Index] is { Curves.IsEmpty: false } or { Points.IsEmpty: false }).MapM(source =>
                     Profile(row.Station.Frame, source.Source, source.Cuts[row.Index].Curves, source.Cuts[row.Index].Points, source.Hatch, conditions.Tolerances.Absolute, token))
                 from backgrounds in views.Map(static (view, index) => (View: view, Index: index)).MapM(selected =>
                     Projected(row.Station.Frame, selected.View, bounds, subjects,
                         DrawingProgress.Part(DrawingProgress.Part(conditions, subjects.Count + row.Index, work), selected.Index, views.Count), token))
                 from reported in DrawingProgress.Report(conditions, (subjects.Count + row.Index + 1d) / work, token)
                 select new DrawingSection(row.Station, profiles, backgrounds))
             from complete in work is 0 ? DrawingProgress.Report(conditions, 1d, token) : DrawingProgress.Active(token)
             select new SectionDrawingShapes(drawings)).BracketFail());
    }

    private static SectionSubject SectionOf(DrawingSubject subject)
        => subject.Geometry is PointCloud cloud
            ? new SectionSubject.Cloud(cloud) { Form = new CloudSection.Points(), Xform = subject.Xform }
            : new SectionSubject.Shape(subject.Geometry) { Xform = subject.Xform };

    private IO<SectionProfile> Profile(Plane plane, int source, Seq<Curve> curves, Seq<Point3d> points, Option<SectionHatch> hatch, double tolerance, CancellationToken token) {
        Seq<Curve> loops = Caps || hatch.IsSome ? curves.Filter(static curve => curve.IsClosed).Strict() : [];
        return loops.IsEmpty ? IO.pure(new SectionProfile(source, curves, points, [], [])) :
            IO.env.Bind(parent => (
                from local in IO.env
                from caps in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance))).Scoped(Some(Caps ? parent : local))
                from hatches in (
                    from pattern in hatch.ToSeq()
                    from cap in caps
                    from face in toSeq(Range(0, cap.Faces.Count))
                    select (Pattern: pattern, Cap: cap, Face: face)).MapM(row =>
                    Hatched(plane, row.Pattern, row.Cap, row.Face, token).Scoped(Some(parent)))
                select new SectionProfile(source, curves, points, Caps ? caps : [], hatches)).Bracket());
    }

    private static IO<Hatch> Hatched(Plane plane, SectionHatch pattern, Brep cap, int face, CancellationToken token)
        => from active in DrawingProgress.Active(token)
           from valid in IO.lift(Fault.Unless(pattern.PatternIndex >= 0 && double.IsFinite(pattern.Rotation)
               && pattern.Scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, pattern))
           from hatch in Scopes.Acquired(Calls.Of(() => Hatch.CreateFromBrep(cap, face, pattern.PatternIndex, 0d, pattern.Scale, plane.Origin)))
           from rotated in IO.lift(() => {
               Plane basis = hatch.Plane;
               Vector3d direction = double.Cos(pattern.Rotation) * plane.XAxis + double.Sin(pattern.Rotation) * plane.YAxis;
               hatch.PatternRotation = double.Atan2(direction * basis.YAxis, direction * basis.XAxis);
           })
           select hatch;

    private IO<(SectionView View, HiddenLineShapes Lines)> Projected(Plane plane, SectionView view, BoundingBox bounds,
        Seq<DrawingSubject> subjects, Conditions conditions, CancellationToken token)
        => IO.env.Bind(parent => (
            from active in DrawingProgress.Active(token)
            from camera in use(static () => ViewportInfo.DefaultTop)
            from posed in IO.lift(() => Aimed(camera, plane, view, bounds, conditions.Tolerances.Absolute))
            let clips = Depth.Match(
                Some: distance => Seq(plane, new Plane(plane.Origin - distance * plane.ZAxis, plane.YAxis, plane.XAxis)),
                None: () => Seq(plane))
            let drawing = new HiddenLines(camera) {
                Clips = clips,
                HiddenCurves = HiddenCurves,
                TangentEdges = TangentEdges,
                TangentSeams = TangentSeams,
                OccludingSections = view is SectionView.Direct,
                Threaded = Threaded,
                FitDepth = false,
            }
            from lines in Scopes.Acquired(drawing.Project(conditions, subjects, plane)).Scoped(Some(parent))
            from completed in DrawingProgress.Report(conditions, 1d, token)
            select (view, lines)).Bracket());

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
