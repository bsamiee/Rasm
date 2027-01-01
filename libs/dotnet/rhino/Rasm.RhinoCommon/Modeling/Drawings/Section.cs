using System.Collections.Generic;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SectionView { Direct, Reflected }

public closed record CloudSection {
    public static CloudSection Points { get; } = new Plain(nameof(Points));
    public static CloudSection Connected { get; } = new Plain(nameof(Connected));

    internal sealed record Plain(string Name) : CloudSection { public override string ToString() => Name; }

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

    public IO<DrawingMarks> Marks(
        Conditions conditions, StyleMetrics style, LengthUnit units, Func<SectionProfile, Option<SectionMaterial>> material,
        SectionView view = SectionView.Direct, Option<Point3d> anchor = default) {
        Transform placed = ToDrawing(anchor);
        double chord = Quantities.As(style.Scale.ToModel(style.Lines.Fine.Width), units) / 2d;
        Seq<HiddenLine> background = Background.Filter(row => row.View == view).Bind(static row => row.Lines.Lines);
        return Calls.OnGeometry([.. Profiles.Bind(static profile => profile.Geometry), .. background.Map(static line => line.Curve)], (
            from known in IO.lift(Conversions.Known(view))
            from behind in background.Choose(Penned).MapM(Drawn)
            from cuts in Profiles.MapM(Profiled)
            select new DrawingMarks(behind) + cuts.Fold()).Bracket());

        Option<(Curve Curve, StrokeStyle Pen)> Penned(HiddenLine line)
            => line.Kind.Map(kind => (line.Curve, kind switch {
                LineKind.Cut => style.Lines.Stroke(LineRole.Cut),
                LineKind.Hidden => style.Lines.Stroke(LineRole.Hidden),
                LineKind.Tangent => style.Lines.Stroke(LineRole.Tangent),
                LineKind.Profile or LineKind.Edge or LineKind.Curve => style.Outline(Quantities.From(line.Behind.Map(static span => double.Max(0d, span.T0)).IfNone(0d), units)),
            }));

        IO<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Drawn((Curve Curve, StrokeStyle Pen) row)
            => Traced(row.Curve).Map(points => (row.Pen, points.Map(at => (style.Scale.ToPaper(at.X), style.Scale.ToPaper(at.Y))).Strict()));

        IO<DrawingMarks> Profiled(SectionProfile profile) {
            Option<SectionMaterial> filling = material(profile);
            (Seq<Curve> loops, Seq<Curve> lines) = profile.Curves.Partition(curve => filling.IsSome && curve.IsClosed);
            return from strokes in lines.Map(curve => (curve, style.Lines.Stroke(LineRole.Cut))).MapM(Drawn)
                   from caps in loops.IsEmpty || !profile.Caps.IsEmpty
                       ? IO.pure(filling.IsSome ? profile.Caps : [])
                       : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, conditions.Tolerances.Absolute)))
                   from areas in caps.Bind(static cap => toSeq(cap.Faces)).MapM(Ringed)
                   select new DrawingMarks(strokes) + areas.Choose(rings => filling.Map(held => held.Cut(rings[0], style, rings.Tail))).Fold();
        }

        IO<Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>>> Ringed(BrepFace face)
            => toSeq(face.Loops.OrderBy(static loop => loop.LoopType is not BrepLoopType.Outer)).MapM(loop => Scopes.Acquired(Calls.Of(loop.To3dCurve)).Bind(Traced));

        IO<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Traced(Curve curve)
            => (curve.TryGetPolyline(out Polyline exact) ? IO.pure(exact) : Scopes.Acquired(Calls.Of(() => curve.ToPolyline(chord, conditions.Tolerances.Angle, 0d, 0d))).Map(static made => made.ToPolyline()))
                .Map(line => toSeq(line).Map(point => placed * point).Map(at => (Quantities.From(at.X, units), Quantities.From(at.Y, units))).Strict());
    }
}

public sealed record SectionShapes : Shapes {
    private readonly Section _drawing;
    private readonly Tolerances _tolerances;
    private readonly Seq<object> _placed;

    public Seq<SectionCut> Cuts { get; }

    internal SectionShapes(Section drawing, Tolerances tolerances, Seq<PlacedSubject> placed, Seq<SectionCut> cuts)
        => (_drawing, _tolerances, _placed, Cuts) = (drawing, tolerances, placed.Map(static row => row.Content).Strict(), cuts);

    public override Seq<GeometryBase> Geometry => Cuts.Bind(static cut =>
        cut.Profiles.Bind(static profile => profile.Geometry) + cut.Background.Bind(static row => row.Lines.Geometry)).Strict();

    protected override IEnumerable<IDisposable> Owned => Cuts.AsEnumerable().SelectMany(static cut =>
        cut.Profiles.Bind(static profile => profile.Geometry).AsEnumerable().Concat<IDisposable>(cut.Background.Map(static row => row.Lines).AsEnumerable()));

    public IO<SectionShapes> Updated(Conditions conditions, Seq<DrawingSubject> subjects)
        => _placed.IsEmpty || !_tolerances.Equals(conditions.Tolerances)
            ? Scopes.Transfer(_drawing.Run(conditions, subjects), made => IO.lift(() => Transferred(nameof(Updated), () => Fin.Succ(made))))
            : IO.env.Bind(parent => (
                from placed in DrawingSubject.Placed(subjects)
                let held = Matched(_placed, placed.Map(static row => row.Content).Strict())
                let stations = Cuts.Map(static cut => cut.Station).Strict()
                from cache in use(static () => new PlaneIntersectionCache())
                from fresh in held.Map(static (old, index) => (Old: old, Index: index)).Filter(static row => row.Old.IsNone).MapM(row =>
                    _drawing.Profiled(_tolerances, stations, placed[row.Index], row.Index, cache).Map(made => (row.Index, Made: made))).Scoped(Some(parent))
                from background in Cuts.MapM(cut => cut.Background.MapM(row => row.Lines.Revised(conditions, placed).Map(finish => (row.View, Finish: finish))))
                let made = fresh.ToFrozenDictionary(static row => row.Index, static row => row.Made)
                from updated in IO.lift(() => Redrawn(placed, held, made, background))
                select updated).Bracket()).BracketFail();

    private Fin<SectionShapes> Redrawn(Seq<PlacedSubject> placed, Seq<Option<int>> held, FrozenDictionary<int, Seq<Option<SectionProfile>>> made,
        Seq<Seq<(SectionView View, Func<Fin<HiddenLineShapes>> Finish)>> background)
        => Transferred(nameof(Updated), () => {
            Seq<Seq<Fin<(SectionView View, HiddenLineShapes Lines)>>> finished = background.Map(static rows =>
                rows.Map(static row => Try.lift<HiddenLineShapes>(row.Finish).Run().Map(lines => (row.View, Lines: lines))).Strict()).Strict();
            return from drawn in finished.Traverse(static rows => rows.Traverse(identity).As()).As()
                       .MapFail(error => Calls.Disposed(finished.Flatten().Choose(static row => row.ToOption().Map(static result => result.Lines))).Return(error))
                   let cuts = Cuts.Map((cut, at) => {
                       FrozenDictionary<int, SectionProfile> standing = cut.Profiles.ToFrozenDictionary(static profile => profile.Subject);
                       return new SectionCut(cut.Station, held.Map((old, index) => old.Match(
                           Some: was => Optional(standing.GetValueOrDefault(was)).Map(profile => profile with { Subject = index }),
                           None: () => made.GetValueOrDefault(index).At(at).Flatten())).Somes().Strict(), drawn[at]);
                   }).Strict()
                   select new SectionShapes(_drawing, _tolerances, placed, cuts);
        });
}

public sealed record Section(FrameArray Planes) : IOperation<Seq<DrawingSubject>, SectionShapes> {
    public bool Join { get; init; } = true;
    public CloudSection Clouds { get; init; } = CloudSection.Points;
    public bool ClipCuts { get; init; } = true;
    public bool Caps { get; init; }
    public Seq<SectionView> Background { get; init; }
    public Option<double> Depth { get; init; }
    public bool HiddenCurves { get; init; }
    public bool TangentEdges { get; init; }
    public bool TangentSeams { get; init; }
    public bool Threaded { get; init; } = true;

    public IO<SectionShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects)
        => IO.env.Bind(parent => (
            from token in cancelToken
            from started in token.Active
            from depth in IO.lift(Fault.Unless(Depth.ForAll(static value => value is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Depth))
            from views in IO.lift(() => Calls.Each(subjects.IsEmpty ? [] : Background.Distinct().Strict(), static (view, _) => Conversions.Known(view)))
            from stations in Calls.OnGeometry(Planes.Guides, IO.lift(() => Planes.Stations(conditions.Tolerances)))
            from placed in DrawingSubject.Placed(subjects)
            from cache in use(static () => new PlaneIntersectionCache())
            let work = placed.Count + stations.Count
            from profiles in placed.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                from active in token.Active
                from made in Profiled(conditions.Tolerances, stations, row.Subject, row.Index, cache)
                from reported in conditions.Report((row.Index + 1d) / work, token)
                select made).Scoped(Some(parent))
            let bounds = placed.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Box))
            from cuts in stations.Map(static (station, index) => (Station: station, Index: index)).MapM(row =>
                from background in views.Map(static (view, index) => (View: view, Index: index)).MapM(selected =>
                    Scopes.Acquired(Projected(row.Station.Frame, selected.View, bounds, placed, conditions.Part(placed.Count + row.Index, work).Part(selected.Index, views.Count)))
                        .Map(lines => (selected.View, Lines: lines)))
                from reported in conditions.Report((placed.Count + row.Index + 1d) / work, token)
                select new SectionCut(row.Station, profiles.Choose(rows => rows[row.Index]).Strict(), background)).Scoped(Some(parent))
            from complete in work is 0 ? conditions.Report(1d, token) : token.Active
            select new SectionShapes(this, conditions.Tolerances, placed, cuts)).Bracket()).BracketFail();

    // --- [PROFILES]

    internal IO<Seq<Option<SectionProfile>>> Profiled(Tolerances tolerances, Seq<Station> stations, PlacedSubject placed, int index, PlaneIntersectionCache cache)
        => Scopes.Captured(
            (from token in cancelToken
             from pieces in placed.Pieces.MapM(piece => Prepared(piece, tolerances.Absolute, cache, token))
             let clips = ClipCuts ? placed.Subject.Clips.Distinct().Strict() : []
             from rows in stations.Map(static (station, at) => (station.Frame, Index: at)).MapM(row => {
                 IO<(Seq<Curve> Curves, Seq<Point3d> Points)> cut = pieces.MapM(intersect => Cut(intersect, row.Frame, index, token, row.Index))
                     .Map(static made => (made.Bind(static piece => piece.Curves).Strict(), made.Bind(static piece => piece.Points).Strict()));
                 return (clips.IsEmpty ? cut : Clipped(cut, clips, tolerances.Absolute)).Bind(visible => visible.Curves.IsEmpty && visible.Points.IsEmpty
                     ? IO.pure(Option<SectionProfile>.None)
                     : Filled(row.Frame, new SectionProfile(index, placed.Subject.Name, visible.Curves, visible.Points), placed.Subject.Hatch, tolerances.Absolute, token)
                         .Map(static profile => Some(profile)));
             }).BracketFail()
             select rows).Bracket(), static rows => rows.Somes().Bind(static profile => profile.Geometry).AsEnumerable());

    internal static IO<(Seq<Curve> Curves, Seq<Point3d> Points)> Cut(
        Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)> intersect, Plane plane, object subject, CancellationToken token, Option<int> index = default)
        => from ready in token.Active
           from raw in Scopes.Captured(() => intersect(plane), static result => result.Curves ?? [])
           from complete in token.Active
           from accepted in IO.lift(Fault.Unless(raw.Accepted, RhinoReason.Declined, (subject, plane), index))
           from curves in Calls.Many(() => raw.Curves, minimum: 0)
           select (curves, Conversions.Rows(raw.Points));

    internal static Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)> IntersectionOf(
        GeometryBase shape, Transform placement, double tolerance, bool join, bool pointCloudAsPoints, RhinoDoc? doc, PlaneIntersectionCache cache, CancellationToken token)
        => plane => (Intersection.GeometryPlane(shape, plane, tolerance, join, pointCloudAsPoints, includeHiddenObjects: false, doc, placement, cache, token, out Curve[] curves, out Point3d[] points),
            curves, points);

    private IO<Func<Plane, (bool Accepted, Curve[] Curves, Point3d[] Points)>> Prepared(
        (GeometryBase Shape, Transform Xform) piece, double tolerance, PlaneIntersectionCache cache, CancellationToken token)
        => (piece.Shape, Clouds) switch {
            (PointCloud cloud, CloudSection.Fitted fit) =>
                from limits in IO.lift(Fault.Unless(fit.Slab is >= 0d and < double.PositiveInfinity && fit.Spacing is >= 0d and < double.PositiveInfinity
                    && fit.Fit.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, fit))
                from forms in IO.lift(Fault.Unless(fit.Spline || fit.Polyline, RhinoReason.Missing, fit))
                from source in piece.Xform.IsIdentity ? IO.pure(cloud) : Scopes.Acquired(Calls.Copied(cloud))
                    .Bind(copy => Calls.Accepted(() => copy.Transform(piece.Xform)).Map(_ => copy))
                select new Func<Plane, (bool, Curve[], Point3d[])>(plane => (true,
                    source.CreateSectionCurve(plane, tolerance, fit.Slab, fit.Spacing, fit.Open, fit.Spline, fit.Polyline, fit.Fit.IfNone(tolerance)), [])),
            (_, CloudSection.Plain or CloudSection.Fitted) => IO.pure(IntersectionOf(piece.Shape, piece.Xform, tolerance, Join, Clouds == CloudSection.Points, doc: null, cache, token)),
        };

    private static IO<(Seq<Curve> Curves, Seq<Point3d> Points)> Clipped(IO<(Seq<Curve> Curves, Seq<Point3d> Points)> cut, Seq<Plane> clips, double tolerance) {
        bool Inside(Point3d point) => clips.ForAll(plane => plane.DistanceTo(point) <= tolerance);

        IO<Seq<Brep>> Trimmed(Seq<Brep> prior, Plane clip)
            => prior.MapM(cap => Scopes.Acquired(Calls.Many(() => cap.Trim(clip, tolerance), minimum: 0)))
                .Map(static pieces => pieces.Flatten().Strict());

        return IO.env.Bind(parent => (
            from result in cut
            let loops = result.Curves.Filter(static curve => curve.IsClosed).Strict()
            from caps in loops.IsEmpty ? IO.pure(Seq<Brep>()) : Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance)))
            from visible in clips.FoldM(caps, Trimmed)
            from closed in visible.Bind(static cap => toSeq(cap.Loops)).MapM(loop => Scopes.Acquired(Calls.Of(loop.To3dCurve)).Scoped(Some(parent)))
            from open in result.Curves.Filter(static curve => !curve.IsClosed).MapM(curve =>
                curve.Spans(curve.Cuts(clips, tolerance), tolerance, at => Inside(curve.PointAt(at))).Filter(static part => part.Held).MapM(part =>
                    Scopes.Acquired(Calls.Of(() => curve.Trim(part.Span))).Scoped(Some(parent))))
            select (closed + open.Flatten(), result.Points.Filter(Inside).Strict())).Bracket());
    }

    private IO<SectionProfile> Filled(Plane plane, SectionProfile cut, Option<SectionHatch> hatch, double tolerance, CancellationToken token) {
        Seq<Curve> loops = Caps || hatch.IsSome ? cut.Curves.Filter(static curve => curve.IsClosed).Strict() : [];
        return loops.IsEmpty ? IO.pure(cut) : IO.env.Bind(parent => (
            from valid in IO.lift(Fault.Unless(hatch.ForAll(static pattern => pattern.PatternIndex >= 0 && double.IsFinite(pattern.Rotation)
                && pattern.Scale is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, hatch))
            from local in IO.env
            from caps in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerance))).Scoped(Some(Caps ? parent : local))
            from hatches in hatch.ToSeq().Bind(pattern => caps.Bind(cap => toSeq(Range(0, cap.Faces.Count)).Map(face => (Pattern: pattern, Cap: cap, Face: face))))
                .MapM(row => Hatched(plane, row.Pattern, row.Cap, row.Face, parent, token))
            select cut with { Caps = Caps ? caps : [], Hatches = hatches }).Bracket());
    }

    private static IO<Hatch> Hatched(Plane plane, SectionHatch pattern, Brep cap, int face, EnvIO parent, CancellationToken token)
        => from active in token.Active
           from made in Scopes.Acquired(Calls.Of(() => Hatch.CreateFromBrep(cap, face, pattern.PatternIndex, 0d, pattern.Scale, plane.Origin))).Scoped(Some(parent))
           from rotated in IO.lift(() => {
               Vector3d direction = double.Cos(pattern.Rotation) * plane.XAxis + double.Sin(pattern.Rotation) * plane.YAxis;
               made.PatternRotation = double.Atan2(direction * made.Plane.YAxis, direction * made.Plane.XAxis);
           })
           select made;

    // --- [BACKGROUND]

    private IO<HiddenLineShapes> Projected(Plane plane, SectionView view, BoundingBox bounds, Seq<PlacedSubject> placed, Conditions conditions)
        => (from camera in use(static () => ViewportInfo.DefaultTop)
            from aimed in Calls.Accepted(() => camera.TransformCamera(Transform.PlaneToPlane(Plane.WorldXY, view switch {
                SectionView.Direct => plane,
                SectionView.Reflected => new Plane(plane.Origin, -plane.XAxis, plane.YAxis),
            }))
                && camera.SetCameraLocation(bounds.Center + 2d * (bounds.Diagonal.Length + conditions.Tolerances.Absolute) * camera.CameraZ) && camera.SetFrustumNearFar(bounds))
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
            }.Drawn(conditions, placed)
            select lines).Bracket();
}

public sealed record SectionSliceShapes(Seq<(Station Station, double Thickness, Seq<(Guid ObjectId, GeometryBase Piece, ObjectAttributes Attributes)> Pieces)> Slices) : Shapes {
    public override Seq<GeometryBase> Geometry => Slices.Bind(static slice => slice.Pieces.Map(static row => row.Piece)).Strict();
    protected override IEnumerable<IDisposable> Owned => base.Owned.Concat(Slices.Bind(static slice => slice.Pieces).Map(static row => row.Attributes));
}

public sealed record SectionSlices(FrameArray Planes, Func<Station, double> Thickness) : IOperation<Seq<RhinoObject>, SectionSliceShapes> {
    public Func<Station, string> Name { get; init; } = static _ => "";

    public IO<SectionSliceShapes> Run(Conditions conditions, Seq<RhinoObject> objects)
        => (from token in cancelToken
            from active in token.Active
            from stations in IO.lift(() => Planes.Stations(conditions.Tolerances).Bind(found => Calls.Each(found, (station, index) => {
                double thickness = Thickness(station);
                return Fault.Unless(thickness is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, thickness, index)
                    .Map(_ => (Station: station, Thickness: thickness, Index: index, Name: Name(station)));
            })))
            from slices in stations.MapM(row => objects.Map(static (source, index) => (Source: source, Index: index)).MapM(item =>
                from pieces in Captured(item.Source, row.Station.Frame, row.Name, row.Thickness, conditions.Tolerances.Absolute, token)
                from reported in conditions.Report((row.Index + (item.Index + 1d) / objects.Count) / stations.Count, token)
                select pieces).Map(cuts => (row.Station, row.Thickness, cuts.Flatten().Strict())))
            from complete in stations.IsEmpty || objects.IsEmpty ? conditions.Report(1d, token) : token.Active
            select new SectionSliceShapes(slices)).BracketFail().OnMainThread;

    private static IO<Seq<(Guid ObjectId, GeometryBase Piece, ObjectAttributes Attributes)>> Captured(
        RhinoObject source, Plane plane, string name, double thickness, double tolerance, CancellationToken token)
        => from active in token.Active
           from made in Scopes.Captured(() => (Geometry: source.CreateSlices(plane, name, thickness, tolerance, out ObjectAttributes[] attributes), Attributes: attributes),
               static owned => [.. owned.Geometry ?? [], .. owned.Attributes ?? []])
           from complete in token.Active
           from paired in IO.lift(() => Fault.Unless(made.Geometry is { } pieces && made.Attributes?.Length == pieces.Length, RhinoReason.Mismatched, source.Id)
               .Bind(_ => Calls.Each(toSeq(made.Geometry).Zip(toSeq(made.Attributes)), (pair, index) =>
                   Fault.Unless(pair is ( { IsValid: true }, { IsValid: true }), RhinoReason.Invalid, source.Id, index).Map(_ => (source.Id, pair.First, pair.Second)))))
           select paired;
}
