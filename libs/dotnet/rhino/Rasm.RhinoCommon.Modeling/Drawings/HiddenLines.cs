using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SectionHatch(int PatternIndex, double Rotation, double Scale) {
    public static Option<SectionHatch> From(SectionStyle style)
        => Conversions.Present(style.HatchIndex).Map(index => new SectionHatch(index, style.HatchRotationRadians, style.HatchScale));
}

public sealed record DrawingSubject(GeometryBase Geometry) {
    public string Name { get; init; } = "";

    public Transform Xform { get; init; } = Transform.Identity;

    public Seq<Plane> Clips { get; init; }

    public bool OccludingSections { get; init; }

    public Option<SectionHatch> Hatch { get; init; }

    internal BoundingBox Bounds => Geometry.GetBoundingBox(Xform);

    public static Seq<Plane> ClipsOf(ClippingPlaneSurface surface)
        => (surface.Plane, surface.PlaneDepthEnabled) switch {
            (var shown, true) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis), shown with { Origin = shown.Origin + surface.PlaneDepth * shown.Normal }],
            (var shown, false) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis)],
        };

    internal static Fin<Unit> Valid(Seq<DrawingSubject> subjects)
        => Calls.Each(subjects, static (subject, index) =>
            from placed in Fault.Unless(subject.Xform.IsAffine && subject.Xform.TryGetInverse(out _), RhinoReason.Invalid, subject.Xform, index)
            from clipped in Calls.Each(subject.Clips, (clip, _) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index))
            select unit).Map(static _ => unit);
}

public enum LineKind { Cut, Profile, Edge, Tangent, Curve, Hidden }

public sealed record HiddenLine(int Subject, string Name, int Curve, HiddenLineDrawingSegment.Visibility Visibility, SilhouetteType Silhouette, ComponentIndex Component) {
    public Option<Plane> Clip { get; init; }

    public bool Wire { get; init; }

    public bool SceneSilhouette { get; init; }

    public Seq<HiddenLineDrawingSegment.SideFill> Sides { get; init; }

    public Option<double> Seam { get; init; }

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
            let held = Matched(_placed.Map(static row => row.Subject), subjects)
            from placed in IO.lift(() => subjects.Zip(held).Map(row => (Subject: row.First, Box: row.Second.Map(index => _placed[index].Box).IfNone(() => row.First.Bounds))).Strict())
            from changed in IO.lift(() => Changed(placed, held, conditions.Tolerances.Absolute))
            from finish in changed.Match(
                Some: local => Patched(conditions, placed, held, local.Region, local.Standing),
                None: () => Scopes.Acquired(_drawing.Run(conditions, subjects))
                    .Map(whole => new Func<Fin<HiddenLineShapes>>(() => Joined(placed, [], [], whole, basis: whole))))
            select finish);

    private Option<(Region Region, Seq<BoundingBox> Standing)> Changed(Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Seq<Option<int>> held, double tolerance) {
        FrozenSet<int> matched = held.Somes().ToFrozenSet();
        Seq<BoundingBox> moved = placed.Zip(held).Filter(static row => row.Second.IsNone).Map(static row => row.First.Box).Strict()
            + toSeq(_placed.Index().Where(row => !matched.Contains(row.Index)).Select(static row => row.Item.Box)).Strict();
        Transform toDrawing = _drawing.Onto.IsSome ? _seen : Transform.Identity;
        return moved.IsEmpty || placed.IsEmpty
            ? Some((new Region([], [], toDrawing), Seq<BoundingBox>()))
            : from boxes in moved.Traverse(box => Footprint(box, 2d * tolerance)).As()
              from standing in placed.Traverse(row => Footprint(row.Box, tolerance)).As()
              from back in Conversions.Present(toDrawing.TryGetInverse(out Transform inverse), inverse)
              let sides = boxes.Bind(static box => Seq(
                      new Plane(box.Min, Vector3d.XAxis), new Plane(box.Min, Vector3d.YAxis), new Plane(box.Max, Vector3d.XAxis), new Plane(box.Max, Vector3d.YAxis)))
                  .Choose(side => Conversions.Present(side.Transform(back), side)).Strict()
              select (new Region(boxes, sides, toDrawing), standing);
    }

    private Option<BoundingBox> Footprint(BoundingBox box, double margin) {
        ViewportInfo view = _drawing.View;
        bool framed = box.IsValid && (view.IsParallelProjection || (_drawing.Onto.IsNone && view.TargetPoint.IsValid && box.GetCorners().All(corner =>
            (view.CameraLocation - corner) * view.CameraZ is var depth && depth >= view.FrustumNear && depth <= view.FrustumFar)));
        return Conversions.Present(framed && box.Transform(_seen),
            new BoundingBox(new Point3d(box.Min.X - margin, box.Min.Y - margin, 0d), new Point3d(box.Max.X + margin, box.Max.Y + margin, 0d)));
    }

    private IO<Func<Fin<HiddenLineShapes>>> Patched(
        Conditions conditions, Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Seq<Option<int>> held, Region region, Seq<BoundingBox> standing) {
        double tolerance = conditions.Tolerances.Absolute;
        FrozenDictionary<int, int> now = held.Map(static (old, index) => (Old: old, New: index)).Choose(static row => row.Old.Map(old => (Old: old, row.New)))
            .ToFrozenDictionary(static row => row.Old, static row => row.New);
        return from found in region.Boxes.IsEmpty ? IO.pure(Seq<Seq<int>>()) : Search.Within(standing, region.Boxes.Map(static SearchRegion (box) => box))
               let seen = toSeq(found.Flatten().Distinct().Order()).Strict()
               let near = seen.ToFrozenSet()
               from part in seen.IsEmpty
                   ? IO.pure(Option<HiddenLineShapes>.None)
                   : Scopes.Acquired((_drawing with { FitDepth = false }).Run(conditions, seen.Map(index => placed[index].Subject).Strict())).Map(static made => Some(made))
               from old in IO.lift(() => Values.Zip(Lines).Filter(row => now.ContainsKey(row.Second.Subject)).Map(row => {
                   HiddenLine line = row.Second with { Subject = now[row.Second.Subject] };
                   return (Curve: row.First, Line: line, Spans: near.Contains(line.Subject) ? region.Spans(row.First, inside: false, tolerance) : Seq(row.First.Domain));
               }).Strict())
               from fresh in IO.lift(() => part.ToSeq().Bind(made => made.Values.Zip(made.Lines)).Map(row =>
                   (Curve: row.First, Line: row.Second with { Subject = seen[row.Second.Subject] }, Spans: region.Spans(row.First, inside: true, tolerance))).Strict())
               let whole = old.Filter(static row => row.Spans is [var span] && span == row.Curve.Domain).Map(static row => (row.Curve, row.Line)).Strict()
               let parent = Parents(old.Map(static row => row.Line).Strict(), fresh.Map(static row => row.Line).Strict())
               let runs = toSeq((old.Filter(static row => row.Spans is not [var span] || span != row.Curve.Domain)
                           .Bind(static row => row.Spans.Map(span => new Piece(row.Curve, span, row.Line, Old: true)))
                       + fresh.Bind(row => row.Spans.Map(span => new Piece(row.Curve, span, row.Line with { Curve = parent(row.Line) }, Old: false))))
                   .GroupBy(static piece => (piece.Line.Subject, piece.Line.Curve, piece.Line.Visibility, piece.Line.SceneSilhouette)))
                   .Bind(pieces => toSeq(pieces.OrderBy(static piece => piece.Span.T0)).Strict()
                       .Runs((prior, next) => prior.Old != next.Old && prior.End.DistanceTo(next.Start) <= 2d * tolerance)).Strict()
               from patch in Scopes.Acquired(Scopes.Transfer(() => new ViewportInfo(_drawing.View), view =>
                   Scopes.Transfer(runs.Map(run => Stitched(conditions.Tolerances, run))).Map(curves => new HiddenLineShapes(_drawing with { View = view }, [], _seen, WorldToDrawing,
                       curves.Zip(runs).Bind(static row => row.First.Map(curve => (curve, row.Second[0].Line))).Strict(),
                       part.ToSeq().Bind(static made => made.Points).Filter(point => region.Holds(point.Location)).Map(point => point with { Subject = seen[point.Subject] }).Strict()))))
               let points = Points.Filter(point => now.ContainsKey(point.Subject) && !region.Holds(point.Location)).Map(point => point with { Subject = now[point.Subject] }).Strict()
               select new Func<Fin<HiddenLineShapes>>(() => Joined(placed, whole, points, patch, basis: this));
    }

    private static Func<HiddenLine, int> Parents(Seq<HiddenLine> old, Seq<HiddenLine> fresh) {
        static FrozenDictionary<(int Subject, ComponentIndex Component, SilhouetteType Silhouette), Seq<int>> Traced(Seq<HiddenLine> lines)
            => lines.GroupBy(static line => (line.Subject, line.Component, line.Silhouette), static line => line.Curve)
                .ToFrozenDictionary(static traced => traced.Key, static traced => toSeq(traced.Distinct()).Strict());

        FrozenDictionary<(int Subject, ComponentIndex Component, SilhouetteType Silhouette), Seq<int>> before = Traced(old), after = Traced(fresh);
        int next = old.Fold(-1, static (last, line) => int.Max(last, line.Curve)) + 1;
        return line => (line.Subject, line.Component, line.Silhouette) is var key && before.TryGetValue(key, out Seq<int> known) && known is [var only] && after[key].Count is 1
            ? only
            : next + line.Curve;
    }

    private static IO<Seq<Curve>> Stitched(Tolerances tolerances, Seq<Piece> run)
        => run is [var only]
            ? only.Cut.Map(static curve => Seq(curve))
            : (from pieces in Scopes.Acquired(Scopes.Transfer(run.Map(static piece => piece.Cut)))
               from joined in Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(pieces, 2d * tolerances.Absolute, preserveDirection: true)))
               from made in Scopes.Transfer(joined.Map(curve => Calls.Of(() => curve.Simplify(CurveSimplifyOptions.All, tolerances.Absolute, tolerances.Angle) ?? curve.DuplicateCurve())))
               from spanned in when(made.Count is 1, IO.lift(() => ignore(made[0].Domain = new Interval(run[0].Span.T0, run[^1].Span.T1)))).As()
               select made).Bracket();

    private Fin<HiddenLineShapes> Joined(Seq<(DrawingSubject Subject, BoundingBox Box)> placed, Seq<(Curve Curve, HiddenLine Line)> lines, Seq<HiddenPoint> points,
        HiddenLineShapes patch, HiddenLineShapes basis)
        => from old in Released(lines.Map(static row => row.Curve), basis)
           from drawn in patch.Released(patch.Values, basis)
           select new HiddenLineShapes(_drawing with { View = basis._drawing.View }, placed, basis._seen, basis.WorldToDrawing,
               (lines + patch.Values.Zip(patch.Lines)).Strict(), (points + patch.Points).Strict());

    private Fin<Unit> Released(Seq<Curve> kept, HiddenLineShapes basis)
        => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated))).Map(owned => Calls.Disposed(toSeq(
            owned.AsEnumerable().Except<IDisposable>([.. kept, basis._drawing.View], ReferenceEqualityComparer.Instance))));

    private sealed record Region(Seq<BoundingBox> Boxes, Seq<Plane> Sides, Transform ToDrawing) {
        internal bool Holds(Point3d point) {
            Point3d at = ToDrawing * point;
            return Boxes.Exists(box => at.X >= box.Min.X && at.X <= box.Max.X && at.Y >= box.Min.Y && at.Y <= box.Max.Y);
        }

        internal Seq<Interval> Spans(Curve curve, bool inside, double tolerance) {
            BoundingBox box = curve.GetBoundingBox(ToDrawing);
            BoundingBox flat = new(new Point3d(box.Min.X, box.Min.Y, 0d), new Point3d(box.Max.X, box.Max.Y, 0d));
            return (Boxes.Exists(held => BoundingBox.Intersection(held, flat).IsValid), inside) switch {
                (true, _) => curve.SpansWhere(Sides, tolerance, point => Holds(point) == inside),
                (false, true) => [],
                (false, false) => [curve.Domain],
            };
        }
    }

    private sealed record Piece(Curve Curve, Interval Span, HiddenLine Line, bool Old) {
        internal Point3d Start => Curve.PointAt(Span.T0);

        internal Point3d End => Curve.PointAt(Span.T1);

        internal IO<Curve> Cut => Calls.Of(() => Span == Curve.Domain ? Curve.DuplicateCurve() : Curve.Trim(Span));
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
            let offset = camera.IsParallelProjection ? 0 : ModelingNative.rhino_hidden_line_perspective_clip_count
            let clip = fun((int index) => Conversions.Present(index - offset).Filter(at => at < clips.Count).Map(at => clips[at]))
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSpans {
    extension(Curve curve) {
        internal Seq<Interval> SpansWhere(Seq<Plane> planes, double tolerance, Func<Point3d, bool> kept) {
            Seq<double> cuts = planes.Bind(plane => {
                using CurveIntersections? events = Intersection.CurvePlane(curve, plane, tolerance);
                return Conversions.Rows(events).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA)).Strict();
            });
            Seq<double> interior = toSeq(cuts.Filter(parameter => curve.Domain.IncludesParameter(parameter, strict: true)).Distinct().Order()).Strict();
            return curve.Domain.T0.Cons(interior).Zip(interior.Add(curve.Domain.T1), static (a, b) => new Interval(a, b))
                .Map(span => (Span: span, Kept: kept(curve.PointAt(span.Mid)))).Strict()
                .Runs(static (prior, next) => prior.Kept == next.Kept)
                .Filter(static run => run[0].Kept).Map(static run => new Interval(run[0].Span.T0, run[^1].Span.T1))
                .Filter(span => curve.GetLength(span) > tolerance).Strict();
        }
    }

    extension<T>(Seq<T> rows) {
        internal Seq<Seq<T>> Runs(Func<T, T, bool> continues)
            => toSeq(rows.AsEnumerable().Segment((next, prior, _) => !continues(prior, next))).Map(static run => toSeq(run).Strict()).Strict();
    }
}
