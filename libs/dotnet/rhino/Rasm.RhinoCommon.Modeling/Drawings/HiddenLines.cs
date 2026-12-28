using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LineKind { Cut, Profile, Edge, Tangent, Curve, Hidden }

public sealed record HiddenLine(int Subject, string Name, int Curve, HiddenLineDrawingSegment.Visibility Visibility, SilhouetteType Silhouette, ComponentIndex Component) {
    public Option<Plane> Clip { get; init; }

    public bool Wire { get; init; }

    public bool SceneSilhouette { get; init; }

    public Seq<HiddenLineDrawingSegment.SideFill> Sides { get; init; }

    public Option<double> Seam { get; init; }

    public Seq<double> Breaks { get; init; }

    public bool Projecting { get; init; }

    public Option<LineKind> Kind
        => (Visibility, Silhouette, Wire, SceneSilhouette) switch {
            (HiddenLineDrawingSegment.Visibility.Hidden, _, _, _) => LineKind.Hidden,
            (HiddenLineDrawingSegment.Visibility.Visible, var kind, _, _) when kind.HasFlag(SilhouetteType.SectionCut) => LineKind.Cut,
            (HiddenLineDrawingSegment.Visibility.Visible, _, true, _) => LineKind.Curve,
            (HiddenLineDrawingSegment.Visibility.Visible, var kind, _, _)
                when (kind & (SilhouetteType.NonSilhouetteTangent | SilhouetteType.NonSilhouetteSeam)) is not SilhouetteType.None => LineKind.Tangent,
            (HiddenLineDrawingSegment.Visibility.Visible, _, _, true) => LineKind.Profile,
            (HiddenLineDrawingSegment.Visibility.Visible, _, _, false) => LineKind.Edge,
            _ => None,
        };
}

public sealed record HiddenPoint(int Subject, string Name, Point3d Location, HiddenLineDrawingPoint.Visibility Visibility, ComponentIndex Component) {
    public Option<Plane> Clip { get; init; }
}

public sealed record HiddenLineShapes : Shapes<Curve> {
    private readonly HiddenLines _drawing;
    private readonly Seq<(DrawingSubject Subject, BoundingBox Box)> _placed;
    private readonly Transform _seen;

    public Seq<HiddenLine> Lines { get; }

    public Seq<HiddenPoint> Points { get; }

    public Transform WorldToDrawing { get; }

    public BoundingBox VisibleBounds
        => Boxed(static line => line.Visibility is HiddenLineDrawingSegment.Visibility.Visible, static point => point.Visibility is HiddenLineDrawingPoint.Visibility.Visible);

    public BoundingBox Bounds => Boxed(static _ => true, static _ => true);

    protected override IEnumerable<IDisposable> Owned => base.Owned.Append(_drawing.View);

    internal HiddenLineShapes(HiddenLines drawing, Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Transform seen, Transform worldToDrawing,
        Seq<(Curve Curve, HiddenLine Line)> lines, Seq<HiddenPoint> points) : base(lines.Map(static row => row.Curve).Strict()) {
        (_drawing, _placed, _seen, WorldToDrawing, Points) = (drawing, placed, seen, worldToDrawing, points);
        Lines = lines.Map(static row => row.Line).Strict();
        Sources = Lines.Map(static line => Seq(line.Subject)).Strict();
    }

    private BoundingBox Boxed(Func<HiddenLine, bool> line, Func<HiddenPoint, bool> point)
        => Points.Filter(point).Fold(
            Values.Zip(Lines).Filter(row => line(row.Second)).Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.First.GetBoundingBox(accurate: true))),
            static (box, held) => BoundingBox.Union(box, held.Location));

    // --- [REVISIONS]

    public IO<HiddenLineShapes> Updated(Conditions conditions, Seq<DrawingSubject> subjects)
        => Revised(conditions, subjects).Bind(static finish => IO.lift(finish)).Bracket();

    internal IO<Func<Fin<HiddenLineShapes>>> Revised(Conditions conditions, Seq<DrawingSubject> subjects)
        => Calls.OnGeometry(subjects.Map(static subject => subject.Geometry),
            from valid in IO.lift(() => DrawingSubject.Valid(subjects))
            let held = DrawingSubject.Matched(_placed.Map(static row => row.Subject), subjects)
            from placed in IO.lift(() => subjects.Zip(held).Map(row => (Subject: row.First, Box: row.Second.Map(index => _placed[index].Box).IfNone(() => row.First.Bounds))).Strict())
            from redrawn in Redrawn(conditions.Tolerances.Absolute, placed, held)
            let whole = redrawn.Seen.Count == subjects.Count
            from part in redrawn.Seen.IsEmpty
                ? IO.pure(Option<HiddenLineShapes>.None)
                : Scopes.Acquired((whole ? _drawing : _drawing with { FitDepth = false }).Run(conditions, redrawn.Seen.Map(index => subjects[index]).Strict()))
                    .Map(static made => Some(made))
            let stale = whole ? redrawn.Seen.ToFrozenSet() : redrawn.Stale.ToFrozenSet()
            select new Func<Fin<HiddenLineShapes>>(() => Joined(placed, part,
                kept: held.Map(static (old, index) => (Old: old, New: index)).Filter(row => !stale.Contains(row.New))
                    .Choose(static row => row.Old.Map(old => (Old: old, row.New))).ToFrozenDictionary(static row => row.Old, static row => row.New),
                fresh: redrawn.Seen.Index().Where(row => stale.Contains(row.Item)).ToFrozenDictionary(static row => row.Index, static row => row.Item))));

    private Fin<HiddenLineShapes> Joined(
        Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Option<HiddenLineShapes> part, FrozenDictionary<int, int> kept, FrozenDictionary<int, int> fresh) {
        HiddenLineShapes basis = part.Filter(_ => kept.Count is 0).IfNone(this);
        return from old in Taken(kept, basis)
               from drawn in part.Traverse(made => made.Taken(fresh, basis)).As()
               select new HiddenLineShapes(_drawing with { View = basis._drawing.View }, placed, basis._seen, basis.WorldToDrawing,
                   (old.Lines + drawn.Map(static made => made.Lines).IfNone([])).Strict(), (old.Points + drawn.Map(static made => made.Points).IfNone([])).Strict());
    }

    private Fin<(Seq<(Curve Curve, HiddenLine Line)> Lines, Seq<HiddenPoint> Points)> Taken(FrozenDictionary<int, int> subjects, HiddenLineShapes basis)
        => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated))).Map(owned => {
            Seq<(Curve Curve, HiddenLine Line)> lines = Values.Zip(Lines).Filter(row => subjects.ContainsKey(row.Second.Subject))
                .Map(row => (row.First, row.Second with { Subject = subjects[row.Second.Subject] })).Strict();
            Seq<HiddenPoint> points = Points.Filter(point => subjects.ContainsKey(point.Subject)).Map(point => point with { Subject = subjects[point.Subject] }).Strict();
            return Calls.Disposed(toSeq(owned.AsEnumerable().Except<IDisposable>(
                [.. lines.Map(static row => row.Curve), basis._drawing.View], ReferenceEqualityComparer.Instance))).Return((lines, points));
        });

    private IO<(Seq<int> Stale, Seq<int> Seen)> Redrawn(double tolerance, Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Seq<Option<int>> held) {
        FrozenSet<int> matched = held.Somes().ToFrozenSet();
        Seq<BoundingBox> changed = placed.Zip(held).Filter(static row => row.Second.IsNone).Map(static row => row.First.Box).Strict()
            + toSeq(_placed.Index().Where(row => !matched.Contains(row.Index)).Select(static row => row.Item.Box)).Strict();
        return changed.IsEmpty || placed.IsEmpty
            ? IO.pure((Seq<int>(), Seq<int>()))
            : (from edited in changed.Traverse(box => Footprint(box, tolerance)).As()
               from standing in placed.Traverse(row => Footprint(row.Box, tolerance)).As()
               select (Edited: edited, Standing: standing)).Match<IO<(Seq<int> Stale, Seq<int> Seen)>>(
                Some: flat => from stale in Overlapping(flat.Standing, flat.Edited)
                              from seen in Overlapping(flat.Standing, stale.Map(index => flat.Standing[index]).Strict())
                              select (stale, seen),
                None: () => IO.pure((Seq<int>(), toSeq(Range(0, placed.Count)).Strict())));
    }

    private static IO<Seq<int>> Overlapping(Seq<BoundingBox> boxes, Seq<BoundingBox> regions)
        => Search.Within(boxes, regions.Map(static SearchRegion (region) => region)).Map(static rows => toSeq(rows.Flatten().Distinct().Order()).Strict());

    private Option<BoundingBox> Footprint(BoundingBox box, double tolerance) {
        ViewportInfo view = _drawing.View;
        bool framed = box.IsValid && (view.IsParallelProjection || (view.TargetPoint.IsValid && box.GetCorners().All(corner =>
            (view.CameraLocation - corner) * view.CameraZ is var depth && depth >= view.FrustumNear && depth <= view.FrustumFar)));
        return Conversions.Present(framed && box.Transform(_seen),
            new BoundingBox(new Point3d(box.Min.X - tolerance, box.Min.Y - tolerance, 0d), new Point3d(box.Max.X + tolerance, box.Max.Y + tolerance, 0d)));
    }
}

public sealed record HiddenLines(ViewportInfo View) : IOperation<Seq<DrawingSubject>, HiddenLineShapes> {
    public Option<Plane> Onto { get; init; }

    public bool Flatten { get; init; } = true;

    public bool TangentEdges { get; init; }

    public bool TangentSeams { get; init; }

    public bool HiddenCurves { get; init; }

    public bool SectionCuts { get; init; } = true;

    public bool OccludingSections { get; init; }

    public bool Threaded { get; init; } = true;

    public bool Rejoined { get; init; }

    public bool FitDepth { get; init; } = true;

    public Seq<Plane> Clips { get; init; }

    public IO<HiddenLineShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects)
        => Calls.OnGeometry(subjects.Map(static subject => subject.Geometry),
            (from token in cancelToken
             from started in token.Active
             from present in IO.lift(Fault.Unless(!subjects.IsEmpty, RhinoReason.Missing, nameof(DrawingSubject)))
             from valid in IO.lift(() => DrawingSubject.Valid(subjects))
             let global = Clips.Distinct().Strict()
             from clipped in IO.lift(() => Calls.Each(global, static (clip, index) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index)))
             let clips = (global + subjects.Bind(static subject => subject.Clips)).Distinct().Strict()
             let selective = clips.Count > global.Count
             from lowered in subjects.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                 from active in token.Active
                 from pieces in Lowered(row.Subject.Geometry, row.Index)
                 let local = selective ? (global + row.Subject.Clips).Distinct().ToList() : null
                 select (row.Subject, row.Index, Pieces: pieces, Clips: local))
             from nonempty in IO.lift(Fault.Unless(lowered.Exists(static row => !row.Pieces.IsEmpty), RhinoReason.Missing, nameof(DrawingSubject)))
             from placed in IO.lift(() => lowered.Map(static row => (row.Subject, Box: row.Pieces.Fold(BoundingBox.Empty,
                 (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(row.Subject.Xform))))).Strict())
             from camera in use(() => new ViewportInfo(View))
             from bounded in FitDepth
                 ? Calls.Accepted(() => camera.SetFrustumNearFar(placed.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Box))))
                 : IO.lift(Fault.Unless(camera.IsValidCamera && camera.IsValidFrustum, RhinoReason.Invalid, nameof(View)))
             let parameters = new HiddenLineDrawingParameters {
                 AbsoluteTolerance = conditions.Tolerances.Absolute,
                 Flatten = Flatten,
                 IncludeTangentEdges = TangentEdges,
                 IncludeTangentSeams = TangentSeams,
                 IncludeHiddenCurves = HiddenCurves,
                 OccludingSectionOption = OccludingSections,
             }
             from viewed in IO.lift(() => parameters.SetViewport(camera))
             from planes in IO.lift(() => clips.Iter(parameters.AddClippingPlane))
             from added in IO.lift(() => Calls.Each(lowered, (row, _) => {
                 bool occluding = OccludingSections || row.Subject.OccludingSections;
                 return Calls.Each(row.Pieces, (piece, _) => Fault.Unless(row.Clips is null
                     ? parameters.AddGeometry(piece, row.Subject.Xform, row.Index, occluding)
                     : parameters.AddGeometryAndPlanes(piece, row.Subject.Xform, row.Index, occluding, row.Clips), RhinoReason.Unsupported, piece.ObjectType, row.Index));
             }))
             from ready in token.Active
             from drawing in Scopes.Acquired(IO.lift(Fin<HiddenLineDrawing> () =>
                 HiddenLineDrawing.Compute(parameters, Threaded, conditions.Progress.ValueUnsafe(), token) is { } computed
                     ? computed
                     : token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(RhinoReason.Declined, nameof(HiddenLines))))
             from completed in token.Active
             from rejoined in when(Rejoined, IO.lift(drawing.RejoinCompatibleVisible)).As()
             from result in Read(drawing, placed, clips, camera, token)
             select result).Bracket());

    private static IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
        => geometry switch {
            SubD or Surface => BrepConversion.Scoped(geometry).Map(static brep => Seq<GeometryBase>(brep)),
            TextDot dot => Scopes.Acquired(Calls.Of<GeometryBase>(() => new Point(dot.Point))).Map(static point => Seq(point)),
            TextEntity text => Scopes.Acquired(Calls.Many<GeometryBase>(text.Explode)),
            Dimension dimension => Scopes.Acquired(Calls.Many(dimension.Explode))
                .Bind(pieces => Calls.Each(pieces.Map(piece => Lowered(piece, index))))
                .Map(static pieces => pieces.Flatten().Strict()),
            AnnotationBase annotation => IO.fail<Seq<GeometryBase>>(Fault.Of(RhinoReason.Unsupported, annotation.ObjectType, index)),
            _ => IO.pure(Seq(geometry)),
        };

    // --- [RESULTS]

    private IO<HiddenLineShapes> Read(
        HiddenLineDrawing drawing, Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Seq<Plane> clips, ViewportInfo camera, CancellationToken token)
        => (from view in Scopes.Acquired(IO.lift(() => new ViewportInfo(camera)))
            let seen = drawing.WorldToHiddenLine
            from placement in IO.lift(() => Onto.Match(
                Some: plane => Conversions.Required(Conversions.Present(seen.TryGetInverse(out Transform inverse), inverse), subject: seen)
                    .Map(undo => Transform.PlanarProjection(plane) * undo),
                None: static () => Transform.Identity))
            let offset = camera.IsParallelProjection ? Some(0) : Native.Available ? Some(ModelingNative.rhino_hidden_line_perspective_clip_count()) : Option<int>.None
            let clip = fun((int index) => offset.Bind(first => Conversions.Present(index - first)).Filter(at => at < clips.Count).Map(at => clips[at]))
            from points in IO.lift(() => Calls.Each(toSeq(drawing.Points).Filter(point => (SectionCuts || point.ClippingPlaneIndex < 0)
                    && (Onto.IsNone || point.PointVisibility is HiddenLineDrawingPoint.Visibility.Visible or HiddenLineDrawingPoint.Visibility.Hidden)),
                (point, index) => Subject(point.SourceObject, index).Map(subject =>
                    new HiddenPoint(subject, placed[subject].Subject.Name, placement * point.Location, point.PointVisibility, point.SourceObjectComponentIndex) {
                        Clip = clip(point.ClippingPlaneIndex),
                    })))
            from segments in IO.lift(() => Calls.Each(toSeq(drawing.Segments).Filter(segment => Onto.IsNone
                    || segment.SegmentVisibility is HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Hidden),
                static (segment, index) => Conversions.Required(segment.ParentCurve, index, nameof(segment.ParentCurve)).Map(parent => (Segment: segment, Parent: parent, parent.Index))))
            from traced in IO.lift(() => Calls.Each(toSeq(segments.DistinctBy(static row => row.Index)), (row, index) => Subject(row.Parent.SourceObject, index).Map(subject =>
                new HiddenLine(subject, placed[subject].Subject.Name, row.Index, HiddenLineDrawingSegment.Visibility.Unset, row.Parent.SilhouetteType, row.Parent.SourceObjectComponentIndex) {
                    Clip = clip(row.Parent.ClippingPlaneIndex),
                    Wire = placed[subject].Subject.Geometry is Curve,
                    Seam = Conversions.Present(row.Parent.OriginalDomainStart),
                    Breaks = toSeq(row.Parent.Parameters).Strict(),
                    Projecting = row.Parent.IsProjecting,
                })))
            let parents = traced.ToFrozenDictionary(static line => line.Curve)
            from lines in segments.Filter(row => SectionCuts || !parents[row.Index].Silhouette.HasFlag(SilhouetteType.SectionCut)).MapM(row =>
                from active in token.Active
                from copy in Scopes.Acquired(Calls.Of(row.Segment.CurveGeometry.DuplicateCurve))
                from moved in unless(placement.IsIdentity, Calls.Accepted(() => copy.Transform(placement))).As()
                select (Curve: copy, Line: parents[row.Index] with {
                    Visibility = row.Segment.SegmentVisibility,
                    SceneSilhouette = row.Segment.IsSceneSilhouette,
                    Sides = toSeq(row.Segment.CurveSideFills).Strict(),
                }))
            from ready in token.Active
            select new HiddenLineShapes(this with { View = view }, placed, seen, Onto.Map(Transform.PlanarProjection).IfNone(seen), lines, points)).BracketFail();

    private static Fin<int> Subject(HiddenLineDrawingObject? source, int index)
        => source?.Tag is int subject ? subject : Fault.Of(RhinoReason.Missing, nameof(HiddenLineDrawingObject), index);
}
