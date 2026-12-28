using System.Collections.Generic;
using System.ComponentModel;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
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

    public Option<RhinoDoc> Definitions { get; init; }

    public bool HiddenObjects { get; init; }

    public static Seq<Plane> ClipsOf(ClippingPlaneSurface surface)
        => (surface.Plane, surface.PlaneDepthEnabled) switch {
            (var shown, true) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis), shown with { Origin = shown.Origin + surface.PlaneDepth * shown.Normal }],
            (var shown, false) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis)],
        };

    // --- [PLACEMENT]

    internal static IO<Seq<PlacedSubject>> Placed(Seq<DrawingSubject> subjects)
        => from apart in IO.lift(static () => !RhinoApp.IsOnMainThread)
           let read = from parts in IO.lift(() => Parts(subjects))
                      from shapes in toSeq(parts.Index().SelectMany(static row => row.Item.Map(part => (part.Shape, Subject: row.Index))).DistinctBy(static row => row.Shape))
                          .MapM(row => (apart && row.Shape is { IsDocumentControlled: true } and not BrepFace
                                  ? Scopes.Acquired(row.Shape is Curve curve ? Calls.Of<GeometryBase>(curve.DuplicateCurve) : Calls.Copied(row.Shape))
                                  : IO.pure(row.Shape))
                              .Map(held => (row.Shape, Held: held, row.Subject)))
                      select (Parts: parts, Shapes: shapes)
           from held in subjects.Exists(static subject => subject.Geometry is InstanceReferenceGeometry or { IsDocumentControlled: true }) ? read.OnMainThread : read
           from lowered in held.Shapes.MapM(static row => Lowered(row.Held, row.Subject).Map(pieces => (row.Shape, Pieces: pieces,
               Content: Content(row.Shape, row.Held), Box: row.Held.GetBoundingBox(accurate: true))))
           let shapes = lowered.ToFrozenDictionary(static row => row.Shape)
           select subjects.Zip(held.Parts).Map(row => new PlacedSubject(row.First,
               row.Second.Bind(part => shapes[part.Shape].Pieces.Map(piece => (piece, part.Xform))).Strict(),
               (row.First.Name, row.First.Clips, row.First.OccludingSections, row.First.Hatch, row.Second.Map(part => (shapes[part.Shape].Content, part.Xform)).Strict()),
               row.Second.Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, Moved(shapes[part.Shape].Box, part.Xform))))).Strict();

    private static BoundingBox Moved(BoundingBox box, Transform xform) => box.Transform(xform) ? box : BoundingBox.Unset;

    private static object Content(GeometryBase shape, GeometryBase held)
        => held.DataCRC(0u) is var remainder && (remainder is not 0u || held.DataCRC(1u) is not 1u) ? (held.ObjectType, remainder) : shape;

    private static Fin<Seq<Seq<(GeometryBase Shape, Transform Xform)>>> Parts(Seq<DrawingSubject> subjects) {
        Func<(RhinoDoc Document, bool Hidden, Guid Definition), Fin<Seq<(GeometryBase Shape, Transform Xform)>>> members =
            memoUnsafe<(RhinoDoc Document, bool Hidden, Guid Definition), Fin<Seq<(GeometryBase Shape, Transform Xform)>>>(Members);
        return Calls.Each(subjects, (subject, index) =>
            from placed in Fault.Unless(subject.Xform.IsAffine && subject.Xform.TryGetInverse(out _), RhinoReason.Invalid, subject.Xform, index)
            from clipped in Calls.Each(subject.Clips, (clip, _) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index))
            from parts in subject.Geometry is InstanceReferenceGeometry block
                ? subject.Definitions.ToFin(Fault.Of(RhinoReason.Missing, nameof(Definitions), index)).Bind(doc => members((doc, subject.HiddenObjects, block.ParentIdefId)))
                    .Map(inside => inside.Map(part => (part.Shape, subject.Xform * block.Xform * part.Xform)).Strict())
                : Fin.Succ(Seq((subject.Geometry, subject.Xform)))
            select parts);
    }

    private static Fin<Seq<(GeometryBase Shape, Transform Xform)>> Members((RhinoDoc Document, bool Hidden, Guid Definition) at)
        => from definition in Conversions.Required(at.Document.InstanceDefinitions.FindId(at.Definition), subject: at.Definition)
           from parts in Calls.Each(Conversions.Rows(definition.GetObjects()).Filter(part => at.Hidden || part is InstanceObject || part.Visible), (part, _) => part.Geometry switch {
               InstanceReferenceGeometry nested => Members(at with { Definition = nested.ParentIdefId }).Map(inside => inside.Map(row => (row.Shape, nested.Xform * row.Xform)).Strict()),
               var shape when shape is Brep or Mesh or SubD or Curve or Point or PointCloud or TextDot or TextEntity or Dimension or (Surface and not ClippingPlaneSurface) =>
                   Fin.Succ(Seq((shape, Transform.Identity))),
               _ => Seq<(GeometryBase, Transform)>(),
           })
           select parts.Flatten().Strict();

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
}

internal sealed record PlacedSubject(DrawingSubject Subject, Seq<(GeometryBase Shape, Transform Xform)> Pieces, object Content, BoundingBox Box);

public enum LineKind { Cut, Profile, Edge, Tangent, Curve, Hidden }

public sealed record HiddenLine(Curve Curve, int Subject, string Name, int Parent, HiddenLineDrawingSegment.Visibility Visibility, SilhouetteType Silhouette, ComponentIndex Component) {
    public Option<Plane> Clip { get; init; }

    public bool Wire { get; init; }

    public bool SceneSilhouette { get; init; }

    public Seq<HiddenLineDrawingSegment.SideFill> Sides { get; init; }

    public Option<double> Seam { get; init; }

    public bool Projecting { get; init; }

    [Description("Signed distances behind the drawing plane in model units, from nearest to farthest. Distances in front are negative. Absent without a drawing plane")]
    public Option<Interval> Behind { get; init; }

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
    private readonly Seq<(object Content, BoundingBox Box)> _placed;
    private readonly Transform _seen;

    public Seq<HiddenLine> Lines { get; }

    public Seq<HiddenPoint> Points { get; }

    public Transform WorldToDrawing => _drawing.Onto.Map(Transform.PlanarProjection).IfNone(_seen);

    protected override IEnumerable<IDisposable> Owned => base.Owned.Append(_drawing.View);

    internal HiddenLineShapes(HiddenLines drawing, Seq<(object Content, BoundingBox Box)> placed, Transform seen, Seq<HiddenLine> lines, Seq<HiddenPoint> points)
        : base(lines.Map(static line => line.Curve).Strict()) {
        (_drawing, _placed, _seen, Lines, Points) = (drawing, placed, seen, lines, points);
        Sources = lines.Map(static line => Seq(line.Subject)).Strict();
    }

    public BoundingBox Bounds(bool hidden = true)
        => Points.Filter(point => hidden || point.Visibility is HiddenLineDrawingPoint.Visibility.Visible).Fold(
            Lines.Filter(line => hidden || line.Visibility is HiddenLineDrawingSegment.Visibility.Visible)
                .Fold(BoundingBox.Empty, static (box, line) => BoundingBox.Union(box, line.Curve.GetBoundingBox(accurate: true))),
            static (box, point) => BoundingBox.Union(box, point.Location));

    // --- [REVISIONS]

    public IO<HiddenLineShapes> Updated(Conditions conditions, Seq<DrawingSubject> subjects)
        => DrawingSubject.Placed(subjects).Bind(placed => Revised(conditions, placed)).Bind(static finish => IO.lift(finish)).Bracket();

    internal IO<Func<Fin<HiddenLineShapes>>> Revised(Conditions conditions, Seq<PlacedSubject> placed) {
        double tolerance = conditions.Tolerances.Absolute;
        Seq<Option<int>> held = Matched(_placed.Map(static row => row.Content).Strict(), placed.Map(static row => row.Content).Strict());
        return IO.lift(() => Changed(placed, held, tolerance)).Bind(changed => changed.Match(
            Some: local =>
                from found in local.Region.Areas.IsEmpty ? IO.pure(Seq<Seq<int>>()) : SpatialSearch.Within(local.Standing, local.Region.Areas.Map(static Operand (area) => area))
                let seen = toSeq(found.Flatten().Distinct().Order()).Strict()
                let near = seen.ToFrozenSet()
                let now = held.Map(static (old, index) => (Old: old, New: index)).Choose(static row => row.Old.Map(old => (Old: old, row.New)))
                    .ToFrozenDictionary(static row => row.Old, static row => row.New)
                from old in IO.lift(() => Lines.Filter(line => now.ContainsKey(line.Subject)).Map(line => line with { Subject = now[line.Subject] })
                    .Map(line => (Line: line, Crossed: near.Contains(line.Subject) && local.Region.Reaches(line.Curve.GetBoundingBox(local.Region.ToDrawing)))).Strict())
                from drawn in seen.Exists(index => !placed[index].Pieces.IsEmpty)
                    ? Scopes.Acquired((_drawing with { FitDepth = false }).Drawn(conditions, seen.Map(index => placed[index]).Strict(),
                        Some((_seen, fun((Seq<(HiddenLine Line, Interval Span)> rows) => local.Region.Merged(old, rows.Map(row => (row.Line with { Subject = seen[row.Line.Subject] }, row.Span)).Strict(), tolerance))))))
                        .Map(static made => Some(made))
                    : IO.pure(Option<HiddenLineShapes>.None)
                let points = (Points.Filter(point => now.ContainsKey(point.Subject) && !local.Region.Holds(local.Region.ToDrawing * point.Location)).Map(point => point with { Subject = now[point.Subject] })
                    + drawn.ToSeq().Bind(static made => made.Points).Filter(point => local.Region.Holds(local.Region.ToDrawing * point.Location)).Map(point => point with { Subject = seen[point.Subject] })).Strict()
                select new Func<Fin<HiddenLineShapes>>(() => Joined(placed, old.Filter(static row => !row.Crossed).Map(static row => row.Line).Strict(), points, drawn, basis: this)),
            None: () => Scopes.Acquired(_drawing.Drawn(conditions, placed)).Map(whole => new Func<Fin<HiddenLineShapes>>(() => Joined(placed, [], whole.Points, Some(whole), basis: whole)))));
    }

    private Option<(Region Region, Seq<BoundingBox> Standing)> Changed(Seq<PlacedSubject> placed, Seq<Option<int>> held, double tolerance) {
        Seq<int> kept = held.Somes().Strict();
        FrozenSet<int> matched = kept.ToFrozenSet();
        Seq<BoundingBox> moved = placed.Zip(held).Filter(static row => row.Second.IsNone).Map(static row => row.First.Box).Strict()
            + toSeq(_placed.Index().Where(row => !matched.Contains(row.Index)).Select(static row => row.Item.Box)).Strict();
        return !kept.Zip(kept.Tail).ForAll(static pair => pair.First < pair.Second)
            ? None
            : from areas in (placed.IsEmpty ? [] : moved).Traverse(box => Footprint(box, 2d * tolerance)).As()
              from standing in (areas.IsEmpty ? [] : placed).Traverse(row => Footprint(row.Box, tolerance)).As()
              select (new Region(areas, _drawing.Onto.IsSome ? _seen : Transform.Identity), standing);
    }

    private Option<BoundingBox> Footprint(BoundingBox box, double margin) {
        ViewportInfo view = _drawing.View;
        bool framed = box.IsValid && (view.IsParallelProjection || (_drawing.Onto.IsNone && view.TargetPoint.IsValid && box.GetCorners().All(corner =>
            (view.CameraLocation - corner) * view.CameraZ is var depth && depth >= view.FrustumNear && depth <= view.FrustumFar)));
        return Conversions.Present(framed && box.Transform(_seen),
            new BoundingBox(new Point3d(box.Min.X - margin, box.Min.Y - margin, 0d), new Point3d(box.Max.X + margin, box.Max.Y + margin, 0d)));
    }

    private Fin<HiddenLineShapes> Joined(Seq<PlacedSubject> placed, Seq<HiddenLine> lines, Seq<HiddenPoint> points, Option<HiddenLineShapes> drawn, HiddenLineShapes basis)
        => from old in Released(lines.Map(static line => line.Curve), basis)
           from taken in drawn.Traverse(made => made.Released(made.Values, basis)).As()
           select new HiddenLineShapes(_drawing with { View = basis._drawing.View }, placed.Map(static row => (row.Content, row.Box)).Strict(), basis._seen,
               (lines + drawn.ToSeq().Bind(static made => made.Lines)).Strict(), points);

    private Fin<Unit> Released(Seq<Curve> kept, HiddenLineShapes basis)
        => Claim().ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Updated))).Map(owned => Calls.Disposed(toSeq(
            owned.AsEnumerable().Except<IDisposable>([.. kept, basis._drawing.View], ReferenceEqualityComparer.Instance))));

    private sealed record Region(Seq<BoundingBox> Areas, Transform ToDrawing) {
        private static bool Meets(BoundingBox area, BoundingBox box) => area.Min.X <= box.Max.X && area.Max.X >= box.Min.X && area.Min.Y <= box.Max.Y && area.Max.Y >= box.Min.Y;

        internal bool Reaches(BoundingBox box) => Areas.Exists(area => Meets(area, box));

        internal bool Holds(Point3d seen) => Reaches(new BoundingBox(seen, seen));

        internal Seq<(HiddenLine Line, Interval Span)> Merged(Seq<(HiddenLine Line, bool Crossed)> old, Seq<(HiddenLine Line, Interval Span)> drawn, double tolerance) {
            ILookup<(int Subject, ComponentIndex Component, SilhouetteType Silhouette), (HiddenLine Line, bool Crossed)> known =
                old.ToLookup(static row => (row.Line.Subject, row.Line.Component, row.Line.Silhouette));
            int next = old.Fold(-1, static (last, row) => int.Max(last, row.Line.Parent)) + 1;
            return toSeq(drawn.GroupBy(static row => row.Line.Parent)).Bind(rows => {
                HiddenLine source = rows.First().Line;
                Seq<(HiddenLine Line, bool Crossed)> before = toSeq(known[(source.Subject, source.Component, source.Silhouette)])
                    .Filter(row => rows.Any(fresh => Along(fresh.Line.Curve, row.Line.Curve))).Strict();
                int parent = before.Head.Map(static row => row.Line.Parent).IfNone(next + source.Parent);
                return toSeq(rows.GroupBy(static row => row.Line.Curve)).Bind(own => {
                    Curve curve = own.Key;
                    BoundingBox box = curve.GetBoundingBox(accurate: false);
                    Seq<double> cuts = curve.Cuts(Areas.Filter(area => Meets(area, box)).Bind(static area => Seq(
                        new Plane(area.Min, Vector3d.XAxis), new Plane(area.Min, Vector3d.YAxis), new Plane(area.Max, Vector3d.XAxis), new Plane(area.Max, Vector3d.YAxis))), tolerance);
                    Seq<(HiddenLine Line, Interval Span)> redrawn = toSeq(own).Map(row => (row.Line with { Parent = parent }, row.Span)).Strict();
                    Seq<(HiddenLine Line, Interval Span)> standing = before.Filter(static row => row.Crossed).Map(row => (row.Line with { Curve = curve, Behind = None }, row.Line.Curve.Domain)).Strict();
                    return curve.Laid(redrawn + standing, cuts, tolerance, at => Holds(curve.PointAt(at)) ? redrawn : standing);
                });
            }).Strict();

            bool Along(Curve segment, Curve held)
                => held.Domain.Mid is var at && segment.Domain.IncludesParameter(at)
                    && segment.PointAt(at) - ToDrawing * held.PointAt(at) is var apart && double.Hypot(apart.X, apart.Y) <= 2d * tolerance;
        }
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
        => DrawingSubject.Placed(subjects).Bind(placed => Drawn(conditions, placed)).Bracket();

    internal IO<HiddenLineShapes> Drawn(Conditions conditions, Seq<PlacedSubject> subjects,
        Option<(Transform Seen, Func<Seq<(HiddenLine Line, Interval Span)>, Seq<(HiddenLine Line, Interval Span)>> Merged)> redrawn = default)
        => IO.env.Bind(outer => (
            from token in cancelToken
            from started in token.Active
            from present in IO.lift(Fault.Unless(subjects.Exists(static row => !row.Pieces.IsEmpty), RhinoReason.Missing, nameof(DrawingSubject)))
            let global = Clips.Distinct().Strict()
            from clipped in IO.lift(() => Calls.Each(global, static (clip, index) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index)))
            let clips = (global + subjects.Bind(static row => row.Subject.Clips)).Distinct().Strict()
            from camera in use(() => new ViewportInfo(View))
            from bounded in FitDepth
                ? Calls.Accepted(() => camera.SetFrustumNearFar(subjects.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Box))))
                : IO.lift(Fault.Unless(camera.IsValidCamera && camera.IsValidFrustum, RhinoReason.Invalid, nameof(View)))
            let parameters = new HiddenLineDrawingParameters {
                AbsoluteTolerance = conditions.Tolerances.Absolute,
                Flatten = false,
                IncludeTangentEdges = TangentEdges,
                IncludeTangentSeams = TangentSeams,
                IncludeHiddenCurves = HiddenCurves,
                OccludingSectionOption = OccludingSections,
            }
            from viewed in IO.lift(() => parameters.SetViewport(camera))
            from planes in IO.lift(() => clips.Iter(parameters.AddClippingPlane))
            from added in IO.lift(() => Added(parameters, subjects, global, clips.Count > global.Count))
            from ready in token.Active
            from drawing in Scopes.Acquired(IO.lift(Fin<HiddenLineDrawing> () =>
                HiddenLineDrawing.Compute(parameters, Threaded, conditions.Progress.ValueUnsafe(), token) is { } computed
                    ? computed
                    : token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(RhinoReason.Declined, nameof(HiddenLines))))
            from completed in token.Active
            from view in Scopes.Acquired(IO.lift(() => new ViewportInfo(camera))).Scoped(Some(outer))
            let drawn = drawing.WorldToHiddenLine
            let seen = redrawn.Map(static held => held.Seen).IfNone(drawn)
            from undo in IO.lift(() => Conversions.Required(Conversions.Present(drawn.TryGetInverse(out Transform inverse), inverse), subject: drawn))
            let flat = Flatten ? Transform.PlanarProjection(Plane.WorldXY) : Transform.Identity
            let toPlane = Onto.Map(plane => Transform.PlaneToPlane(plane, Plane.WorldXY) * undo)
            let placement = Onto.Match(Some: plane => Transform.PlanarProjection(plane) * undo * flat, None: () => drawn == seen ? flat : flat * seen * undo)
            let offset = camera.IsParallelProjection ? 0 : ModelingNative.rhino_hidden_line_perspective_clip_count
            let clip = fun((int index) => Conversions.Present(index - offset).Filter(at => at < clips.Count).Map(at => clips[at]))
            from points in IO.lift(() => Calls.Each(toSeq(drawing.Points).Filter(point => (SectionCuts || point.ClippingPlaneIndex < 0)
                    && (Onto.IsNone || point.PointVisibility is HiddenLineDrawingPoint.Visibility.Visible or HiddenLineDrawingPoint.Visibility.Hidden)),
                (point, index) => Subject(point.SourceObject, index).Map(subject =>
                    new HiddenPoint(subject, subjects[subject].Subject.Name, placement * point.Location, point.PointVisibility, point.SourceObjectComponentIndex) {
                        Clip = clip(point.ClippingPlaneIndex),
                    })))
            from segments in IO.lift(() => Calls.Each(toSeq(drawing.Segments), static (segment, index) =>
                Conversions.Required(segment.ParentCurve, index, nameof(segment.ParentCurve)).Map(parent => (Segment: segment, Parent: parent, parent.Index))))
            from traced in IO.lift(() => Calls.Each(toSeq(segments.DistinctBy(static row => row.Index)), (row, index) => Subject(row.Parent.SourceObject, index).Map(subject =>
                new HiddenLine(row.Segment.CurveGeometry, subject, subjects[subject].Subject.Name, row.Index, HiddenLineDrawingSegment.Visibility.Unset, row.Parent.SilhouetteType, row.Parent.SourceObjectComponentIndex) {
                    Clip = clip(row.Parent.ClippingPlaneIndex),
                    Wire = row.Parent.SourceObject.Geometry is Curve,
                    Seam = Conversions.Present(row.Parent.OriginalDomainStart),
                    Projecting = row.Parent.IsProjecting,
                })))
            let starts = segments.GroupBy(static row => row.Index, static row => row.Segment.CurveGeometry).ToFrozenDictionary(static own => own.Key, static own => own.MinBy(static curve => curve.Domain.T0)!.PointAtStart)
            let parents = toSeq(traced.OrderBy(static line => line.Subject).ThenBy(static line => line.Component).ThenBy(static line => line.Silhouette).ThenBy(line => starts[line.Parent]))
                .Map(static (line, order) => (line.Parent, Line: line with { Parent = order })).ToFrozenDictionary(static row => row.Parent, static row => row.Line)
            from settled in Settled(segments.Map(row => parents[row.Index] with {
                Curve = row.Segment.CurveGeometry,
                Visibility = row.Segment.SegmentVisibility,
                SceneSilhouette = row.Segment.IsSceneSilhouette,
                Sides = toSeq(row.Segment.CurveSideFills).Strict(),
            }).Strict(), conditions.Tolerances.Absolute)
            let runs = toSeq(redrawn.Map(held => held.Merged(settled.Rows)).IfNone(settled.Rows)
                .Filter(row => (SectionCuts || !row.Line.Silhouette.HasFlag(SilhouetteType.SectionCut))
                    && (Onto.IsNone || row.Line.Visibility is HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Hidden))
                .OrderBy(static row => row.Line.Parent).ThenBy(static row => row.Span.T0)).Strict()
                .Runs((prior, next) => (Rejoined || redrawn.IsSome || settled.Changed.Contains(next.Line.Parent))
                    && prior.Span.T1 == next.Span.T0 && prior.Line with { Curve = next.Line.Curve } == next.Line)
            from lines in runs.MapM(run => Drawn(conditions.Tolerances, run, toPlane, placement, token)).Scoped(Some(outer))
            from finished in token.Active
            select new HiddenLineShapes(this with { View = view }, subjects.Map(static row => (row.Content, row.Box)).Strict(), seen, lines, points)).Bracket()).BracketFail();

    private Fin<Seq<Seq<Unit>>> Added(HiddenLineDrawingParameters parameters, Seq<PlacedSubject> subjects, Seq<Plane> global, bool clipped)
        => Calls.Each(subjects, (row, index) => {
            bool occluding = OccludingSections || row.Subject.OccludingSections;
            List<Plane> own = (global + row.Subject.Clips).Distinct().ToList();
            return Calls.Each(row.Pieces, (piece, _) => Fault.Unless(clipped
                ? parameters.AddGeometryAndPlanes(piece.Shape, piece.Xform, index, occluding, own)
                : parameters.AddGeometry(piece.Shape, piece.Xform, index, occluding), RhinoReason.Unsupported, piece.Shape.ObjectType, index));
        });

    private static IO<HiddenLine> Drawn(Tolerances tolerances, Seq<(HiddenLine Line, Interval Span)> run, Option<Transform> toPlane, Transform placement, CancellationToken token)
        => from active in token.Active
           from copy in Scopes.Acquired(Cut(tolerances, run))
           from behind in IO.lift(toPlane.Map(copy.GetBoundingBox).Traverse(box =>
               Fault.Unless(box.IsValid, RhinoReason.Invalid, box, run[0].Line.Subject).Map(_ => new Interval(-box.Max.Z, -box.Min.Z))).As())
           from moved in unless(placement.IsIdentity, Calls.Accepted(() => copy.Transform(placement))).As()
           select run[0].Line with { Curve = copy, Behind = behind };

    private static Fin<int> Subject(HiddenLineDrawingObject? source, int index)
        => source?.Tag is int subject ? subject : Fault.Of(RhinoReason.Missing, nameof(HiddenLineDrawingObject), index);

    // --- [COINCIDENT_LINES]

    private static IO<(Seq<(HiddenLine Line, Interval Span)> Rows, FrozenSet<int> Changed)> Settled(Seq<HiddenLine> lines, double tolerance) {
        (Seq<HiddenLine> covered, Seq<HiddenLine> shown) = lines
            .Filter(static line => line.Visibility is HiddenLineDrawingSegment.Visibility.Duplicate or HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Hidden)
            .Partition(static line => line.Visibility is HiddenLineDrawingSegment.Visibility.Duplicate);
        return SpatialSearch.Overlaps(Boxes(covered), 2d * tolerance, Some(Boxes(shown))).Map(pairs => {
            ILookup<Curve, (HiddenLine Line, Interval Span)> changed = pairs.GroupBy(static pair => pair.Second, static pair => pair.First)
                .SelectMany(over => Yielded(shown[over.Key], toSeq(over).Map(index => covered[index]))).ToLookup(static row => row.Line.Curve);
            return (lines.Bind(line => {
                Seq<(HiddenLine Line, Interval Span)> laid = (toSeq(changed[line.Curve]) + Seq((Line: line, Span: line.Curve.Domain))).Strict();
                return laid.Count > 1 ? line.Curve.Laid(laid, [], tolerance, _ => laid) : laid;
            }).Strict(),
            changed.SelectMany(static won => won).Select(static row => row.Line.Parent).ToFrozenSet());
        });

        static Seq<BoundingBox> Boxes(Seq<HiddenLine> lines) => lines.Map(static line => line.Curve.GetBoundingBox(accurate: false)).Strict();

        static (bool Inner, int Parent) Rank(HiddenLine line)
            => ((line.Silhouette & (SilhouetteType.Tangent | SilhouetteType.TangentProjects | SilhouetteType.Crease | SilhouetteType.Boundary)) is SilhouetteType.None, line.Parent);

        Seq<(HiddenLine Line, Interval Span)> Yielded(HiddenLine front, Seq<HiddenLine> behind) {
            Seq<(HiddenLine Line, Interval Own, Interval Along)> rivals = toSeq(behind.Filter(rival => Rank(rival).CompareTo(Rank(front)) < 0).OrderBy(static rival => Rank(rival))).Bind(rival => {
                using CurveIntersections? events = Intersection.CurveCurve(rival.Curve, front.Curve, 2d * tolerance, 2d * tolerance);
                return Conversions.Rows(events).Filter(static hit => hit.IsOverlap).Map(hit => (rival, hit.OverlapA, hit.OverlapB)).Strict();
            }).Strict();
            return front.Curve.Spans(rivals.Bind(static rival => Seq(rival.Along.T0, rival.Along.T1)), tolerance, at => rivals.Find(rival => rival.Along.IncludesParameter(at)))
                .Bind(part => part.Held.ToSeq().Bind(won => {
                    Interval own = new(won.Own.ParameterAt(won.Along.NormalizedParameterAt(part.Span.T0)), won.Own.ParameterAt(won.Along.NormalizedParameterAt(part.Span.T1)));
                    return Seq((front with { Visibility = HiddenLineDrawingSegment.Visibility.Duplicate }, part.Span), (won.Line with {
                        Visibility = front.Visibility,
                        SceneSilhouette = front.SceneSilhouette,
                        Sides = own.IsDecreasing ? front.Sides.Rev() : front.Sides,
                    }, new Interval(own.Min, own.Max)));
                })).Strict();
        }
    }

    private static IO<Curve> Cut(Tolerances tolerances, Seq<(HiddenLine Line, Interval Span)> run)
        => run is [var only]
            ? Calls.Of(() => only.Line.Curve.Trim(only.Span))
            : (from whole in use(static () => new PolyCurve())
               from pieces in run.MapM(static row => Scopes.Acquired(Calls.Of(() => row.Line.Curve.Trim(row.Span))))
               from appended in IO.lift(() => Calls.Each(pieces, (piece, index) => Fault.Unless(whole.Append(piece), RhinoReason.Declined, piece.Domain, index)))
               from made in Calls.Of(() => whole.Simplify(CurveSimplifyOptions.RebuildLines | CurveSimplifyOptions.Merge, tolerances.Absolute, tolerances.Angle) ?? whole.DuplicateCurve())
               from spanned in IO.lift(() => ignore(made.Domain = new Interval(run[0].Span.T0, run[^1].Span.T1)))
               select made).Bracket();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSpans {
    extension(Curve curve) {
        internal Seq<(Interval Span, T Held)> Spans<T>(Seq<double> cuts, double tolerance, Func<double, T> held) {
            Interval domain = curve.Domain;
            bool Apart(double start, double end) => curve.GetLength(new Interval(start, end)) > tolerance;

            Seq<double> knots = toSeq(cuts.Filter(at => domain.IncludesParameter(at, strict: true)).Order())
                .Fold(Seq(domain.T0), (kept, at) => Apart(kept[^1], at) && Apart(at, domain.T1) ? kept.Add(at) : kept).Add(domain.T1);
            return knots.Zip(knots.Tail, static (a, b) => new Interval(a, b)).Map(span => (Span: span, Held: held(span.Mid))).Strict()
                .Runs(static (prior, next) => EqualityComparer<T>.Default.Equals(prior.Held, next.Held))
                .Map(static run => (new Interval(run[0].Span.T0, run[^1].Span.T1), run[0].Held)).Strict();
        }

        internal Seq<(HiddenLine Line, Interval Span)> Laid(
            Seq<(HiddenLine Line, Interval Span)> rows, Seq<double> cuts, double tolerance, Func<double, Seq<(HiddenLine Line, Interval Span)>> choices)
            => curve.Spans(cuts + rows.Bind(static row => Seq(row.Span.T0, row.Span.T1)), tolerance, at => choices(at).Find(row => row.Span.IncludesParameter(at)).Map(static row => row.Line))
                .Choose(static part => part.Held.Map(line => (line, part.Span))).Strict();

        internal Seq<double> Cuts(Seq<Plane> planes, double tolerance)
            => planes.Bind(plane => {
                using CurveIntersections? events = Intersection.CurvePlane(curve, plane, tolerance);
                return Conversions.Rows(events).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA)).Strict();
            }).Strict();
    }

    extension<T>(Seq<T> rows) {
        internal Seq<Seq<T>> Runs(Func<T, T, bool> continues)
            => toSeq(rows.AsEnumerable().Segment((next, prior, _) => !continues(prior, next))).Map(static run => toSeq(run).Strict()).Strict();
    }
}
