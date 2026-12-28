using System.ComponentModel;
using Arches.Placement;
using Arches.Viewport.Controls;
using Arches.Viewport.Inspection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Viewport.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchPreview {
    public static TimingCurve Leaving { get; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220d), Easing.EaseOut);

    internal static WidgetStyle Previous { get; } = new() {
        Width = Some<Scalar>(1d), Dash = DashPattern.Of(3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        Depth = WidgetDepth.XRay, OccludedOpacity = 0.32d, Leave = Leaving,
    };

    private static readonly WidgetStyle s_live = new WidgetStyle {
        Depth = WidgetDepth.XRay, OccludedDash = DashPattern.Of(2d, 3d), OccludedOpacity = 0.38d, Reveal = WidgetReveal.Always,
    }.Stroked(GuideDrawing.Active, 1.7d);

    private static readonly WidgetStyle s_beds = new() {
        Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.74d), Depth = WidgetDepth.Visible, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_rear = s_beds.Faded(0.49d) with {
        Width = Some<Scalar>(0.85d),
        Dash = DashPattern.Of(4d, 3d),
        HaloWidth = 0d,
        Depth = WidgetDepth.XRay,
        OccludedDash = DashPattern.Of(2d, 4d),
        OccludedOpacity = 0.32d,
    };

    internal static WireframePreview Relief { get; } = new() {
        Edges = WireframeEdges.None,
        Silhouette = s_beds with { Stroke = Some<WidgetPaint>(GuideDrawing.Ink), HaloWidth = 0d },
        Material = Some(WidgetMaterial.Shaded),
        Pattern = Some(new GrasshopperDisplayMaterial(System.Drawing.Color.FromArgb(51, 151, 161, 171))),
    };

    private static readonly WireframePreview s_section = Relief with {
        Face = GuideDrawing.Wash(GuideDrawing.Ink, 0.055d, 0.085d),
        Silhouette = None,
    };

    private static readonly WidgetStyle s_ink = new WidgetStyle { Reveal = WidgetReveal.Always, HaloWidth = 0d }.Stroked(GuideDrawing.Ink, 1.15d);
    private static readonly WidgetStyle s_trace = s_ink.Faded(0.56d) with { Dash = DashPattern.Of(4d, 4d) };
    private static readonly WidgetStyle s_active = s_ink.Stroked(GuideDrawing.Active, 1.65d);
    private static readonly ICache<(ArchShape From, ArchShape To), Seq<(System.Numerics.Complex From, System.Numerics.Complex To)>> s_correspondence =
        new ConcurrentLruBuilder<(ArchShape, ArchShape), Seq<(System.Numerics.Complex, System.Numerics.Complex)>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    // --- [ARCHES]

    internal static Widget XRay(Arch arch) {
        WidgetStyle ink = s_beds.Stroked(GuideDrawing.Ink, 1.15d).Faded(0.62d) with { HaloWidth = 0d, Depth = WidgetDepth.XRay, OccludedOpacity = 0.3d };
        return Shaded(arch, s_section, settled: true) + Contour(arch, ink)
            + new Widget(ArchGeometry.Shown(arch).Choose(row => row.Bay.Ring.Map(_ => Linework(ink.Faded(0.22d) with { Width = Some<Scalar>(0.85d) },
                Joints(row.Stones).Add(GuideDrawing.Path(row.Bay.Contour.Map(row.Bay.Back), closed: true))))));
    }

    internal static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => Linework(style, GuideDrawing.Path(bay.Contour, bay.Ring.IsSome))));

    internal static Widget Seams(Arch arch, WidgetStyle style)
        => new(ArchGeometry.Shown(arch).Filter(static row => row.Bay.Ring.IsSome).Map(row => Linework(style, Joints(row.Stones))));

    private static Seq<Primitive> Joints(Seq<ArchStone> stones)
        => stones.Map<Primitive>(static stone => GuideDrawing.Path(stone.Bay.At(stone.Face), closed: true)).Strict();

    private static WidgetPart Linework(WidgetStyle style, params Seq<Primitive> paths) => new(paths) { Role = WidgetRole.Line, Style = style };

    internal static Widget Drafted(Arch arch, ArchDraft draft) {
        Plane face = arch.Facing;
        double half = arch.Length / 2d;
        double rise = arch.Shape.Profile.Rise * arch.Length;
        Seq<Primitive> witnesses = [
            .. draft.SpanPicked ? Seq<Primitive>(new Primitive.Path(face.Origin, arch.Top), new Primitive.Path(face.PointAt(-1.4d * half, rise), face.PointAt(1.4d * half, rise))) : [],
            .. draft.Centered || arch.Ramp is not 0d ? Seq<Primitive>(new Primitive.Path(arch.Foot(left: true), face.Origin, arch.Foot(left: false))) : [],
        ];
        return Preview(arch)
            + Linework(new WidgetStyle { Width = Some<Scalar>(1d), Dash = DashPattern.Of(4d, 4d), Opacity = Some<Scalar>(0.75), Reveal = WidgetReveal.Always },
                new Primitive.Path(arch.Span.Start, arch.Span.End))
            + new Widget(draft.Picks.Map(static at => new WidgetPart(new Primitive.Path(at)) {
                Role = WidgetRole.Handle,
                Style = new WidgetStyle { Point = PointStyle.ControlPoint, Extent = Some<Scalar>(6.4d), Width = Some<Scalar>(1.4d), Reveal = WidgetReveal.Always },
            }).Strict())
            + new Widget(witnesses.Map(static line => GuideDrawing.Trace(line, Previous.Faded(0.67d))));
    }

    internal static Widget Preview(Arch arch, bool settled = false) => Preview(arch, s_live, s_beds, s_rear, Relief, settled);

    internal static Widget Preview(Arch arch, WidgetStyle contour, WidgetStyle seams, WidgetStyle rear, WireframePreview? relief = null, bool settled = false)
        => Optional(relief).Filter(_ => arch.Ring.IsSome).Map(style => Shaded(arch, style, settled)).IfNone(Widget.Empty)
            + new Widget(ArchGeometry.Shown(arch).Bind(row => OutlineStones(row.Stones, seams, rear)
                .Add(Linework(contour, GuideDrawing.Path(row.Bay.Contour, row.Bay.Ring.IsSome)))).Strict());

    private static Widget Shaded(Arch arch, WireframePreview style, bool settled)
        => Monoid.combine((arch.Row.SharesSpringers && arch.RingsMeet ? Seq(arch) : arch.Stood)
            .Map(placed => ReliefFor(placed, style, settled).In(new PartFrame.Model(placed.Span.Frame))));

    private static Widget ReliefFor(Arch arch, WireframePreview style, bool settled) {
        double half = arch.Length / 2d;
        Arch bay = new(arch.Shape, ArchSpan.Create(new Point3d(-half, 0d, 0d), new Point3d(half, 0d, 0d), Vector3d.ZAxis)) {
            Stilt = arch.Stilt, Ring = arch.Ring, OutwardDepth = arch.OutwardDepth, Ends = arch.Ends, Row = arch.Row,
        };
        return style.Of(new Primitive.Built(bay, conditions => conditions.Quality == Quality.Draft
            ? DraftMesh(bay)
            : (from stones in Scopes.Acquired(ArchGeometry.Stones(conditions, bay))
               from meshes in Scopes.Acquired(Scopes.Transfer(stones.Values.Map(piece => new Tessellation.Meshed().Run(conditions, piece))))
               from joined in new MeshCombination.Joined().Single(conditions, meshes.Bind(static batch => batch.Values))
               select Seq<GeometryBase>(joined)).Bracket()) {
            Quality = settled ? Quality.Final : Quality.Draft, RequiredForPresentation = false,
        });
    }

    private static IO<Seq<GeometryBase>> DraftMesh(Arch bay)
        => Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() => {
            ArchGeometry.Shown(bay).Iter(row => row.Stones.Iter(stone => Append(mesh, stone.Outline, row.Bay.Inward)));
            mesh.Unweld(Rhino.RhinoMath.DefaultAngleTolerance, modifyNormals: true);
            mesh.Normals.ComputeNormals();
            return Seq<GeometryBase>(mesh);
        }));

    private static void Append(Mesh mesh, (Seq<Point3d> Front, Seq<Point3d> Back) stone, Vector3d inward) {
        Point3d origin = stone.Front[0];
        bool turned = stone.Front.Zip(stone.Front.Tail).Sum(pair => inward * Vector3d.CrossProduct(pair.First - origin, pair.Second - origin)) > 0d;
        (Seq<Point3d> front, Seq<Point3d> back) = turned ? (stone.Front.Rev(), stone.Back.Rev()) : stone;
        Polyline closed = [.. front];
        int first = mesh.Vertices.Count;
        int count = closed.Count - 1;
        mesh.Vertices.AddVertices(front.Take(count) + back.Take(count));
        Seq<MeshFace> caps = toSeq(closed.TriangulateClosedPolyline()).Bind(face => Seq(
            new MeshFace(first + face.A, first + face.B, first + face.C),
            new MeshFace(first + count + face.C, first + count + face.B, first + count + face.A)));
        mesh.Faces.AddFaces(caps + toSeq(Range(0, count)).Map(index => {
            int a = first + index;
            int b = first + (index + 1) % count;
            return new MeshFace(a, a + count, b + count, b);
        }));
    }

    private static Seq<WidgetPart> OutlineStones(Seq<ArchStone> stones, WidgetStyle seams, WidgetStyle rear)
        => stones.IsEmpty ? [] : [
            Linework(rear, stones.Map<Primitive>(static stone => GuideDrawing.Path(stone.Outline.Back, closed: true))
                + stones.Bind(static stone => stone.Corners).Distinct().Map<Primitive>(static edge => new Primitive.Path(edge.Front, edge.Back))),
            Linework(seams, stones.Map<Primitive>(static stone => GuideDrawing.Path(stone.Outline.Front, closed: true))),
        ];

    // --- [PROFILES]

    private static WidgetPart Note(Point3d point, Readout words)
        => new(new Primitive.Label(words, point) {
            Places = [new(new Vector2d(0d, 24d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 30,
        }) {
            Role = WidgetRole.Measure, Style = new WidgetStyle { Weight = Font.FontWeight.Normal, Reveal = WidgetReveal.Always },
        };

    public static Widget Proposed(Arch before, Arch after, Scalar progress, bool shaded) {
        Scalar share = progress.Max(0d).Min(1d);
        bool aligned = before.Shape != after.Shape && before.Span == after.Span && before.Row == after.Row && before.Up == after.Up;
        Scalar arrived = aligned ? share * share : share;
        WidgetStyle proposed = s_active with { OccludedOpacity = 0.72d };
        return before == after ? Widget.Empty
            : Contour(before, s_trace.Faded(0.56d * share)).While(share)
                + (aligned ? ProfileTrace(before, after, share, proposed) : Widget.Empty)
                + Preview(after, proposed.Faded(arrived), proposed.Faded(0.68d * arrived) with { Width = Some<Scalar>(1d) },
                    proposed.Faded(0.37d * arrived) with { Width = Some<Scalar>(1d), Dash = DashPattern.Of(3d, 3d) }, shaded ? Relief : null).While(arrived);
    }

    private static Widget ProfileTrace(Arch before, Arch after, Scalar share, WidgetStyle style) {
        Seq<(System.Numerics.Complex From, System.Numerics.Complex To)> profiles = s_correspondence.GetOrAdd((before.Shape, after.Shape), static shapes => {
            (ProfileLine from, ProfileLine to) = (shapes.From.Profile.Line, shapes.To.Profile.Line);
            return ProfileLine.Sampling(0d, 2d, from, to).Map(station => (from.At(station), to.At(station))).Strict();
        });
        Scalar trace = 4d * share * (1d - share);
        return GuideDrawing.Trace(Primitive.Path.Between(profiles.Map(pair => (before.At(pair.From), after.At(pair.To))), share),
            style.Faded(0.85d * trace) with { Dash = DashPattern.Of(4d, 3d) }).While(trace);
    }

    // --- [CHANGES]

    private static readonly Func<ArchState, Point3d> s_top = static state => state.Arch.Top;
    private static readonly Func<ArchState, Point3d> s_crown = static state => state.Arch.Section.Map(section => state.Arch.At(section.Outer(1d, section.Ring.KeyProjection))).IfNone(state.Arch.Top);
    private static readonly Func<ArchState, Point3d> s_foot = static state => state.Arch.Span.End;
    private static readonly Func<ArchState, Point3d> s_back = static state => state.Arch.Back(state.Arch.Span.End);
    private static readonly Func<ArchState, Point3d> s_end = static state => state.Arch.Stood.Last.Map(static bay => bay.Span.End).IfNone(state.Arch.Span.End);

    private static readonly Seq<(Property<ArchState> Of, Func<ArchState, Point3d> At)> s_first = [
        (ArchParameters.Type, s_top), (ArchParameters.Lobes, s_top), (ArchParameters.Crown, s_top), (ArchParameters.Span, s_foot), (ArchParameters.Rise, s_top), (ArchParameters.Ramp, static state => state.Arch.Foot(state.Arch.Ramp < 0d)), (ArchParameters.Stilt, s_foot),
    ];

    private static readonly Seq<(Property<ArchState> Of, Func<ArchState, Point3d> At)> s_last = [
        (ArchParameters.Bays, s_end), (ArchParameters.Pier, s_end), (ArchParameters.Depth, s_back), (ArchParts.Left.Value, static state => state.Arch.Back(state.Arch.Span.Start)),
        (ArchParts.Right.Value, s_back), (ArchParameters.Slope, s_foot), (ArchParameters.Heading, s_foot), (ArchParameters.Tilt, s_top),
    ];

    private static readonly Seq<(Property<ArchState> Of, Func<ArchState, Point3d> At)> s_told = (s_first
        + ArchParts.All.Map(static handle => handle.Value).Filter(static value => value.Key != ArchParameters.Thrust.Key && !(s_first + s_last).Exists(row => row.Of.Key == value.Key))
            .Map(static value => (Of: value, At: s_crown)) + s_last).Strict();

    private static bool Apart(double from, double to) => double.Abs(from - to) > RhinoMath.ZeroTolerance;

    [Description("What the last edit changed: the first of its settings, as it was and as it is, over the arch as it stood")]
    public static Widget Echo(ArchState before, ArchState after) {
        (ArchSpan was, ArchSpan now) = (before.Arch.Span, after.Arch.Span);
        bool left = was.Start.DistanceTo(now.Start) > was.End.DistanceTo(now.End);
        return before.Arch == after.Arch || after.Menu.IsSome ? Widget.Empty
            : (s_told.Find(row => Differs(row.Of)).Map(row => row.Of.Key == ArchParameters.Span.Key && left
                    ? Told(row.Of.Name, Value(row.Of, before), Value(row.Of, after), was.Start, now.Start)
                    : Told(row.Of.Name, Value(row.Of, before), Value(row.Of, after), row.At(before), row.At(after)))
                || before.Arch.Stood.Zip(after.Arch.Stood).Find(static pair => Apart(pair.First.Length, pair.Second.Length)).Map(pair =>
                    Told("Opening", Readout.Length(pair.First.Length), Readout.Length(pair.Second.Length), pair.First.Span.End, pair.Second.Span.End))
                || Conversions.Present(Apart(was.Frame.Origin.DistanceTo(now.Frame.Origin), 0d),
                    Echoed(before.Arch, after.Arch, Readout.Of($"Moved {Readout.Length(was.Frame.Origin.DistanceTo(now.Frame.Origin))}"), was.Frame.Origin, now.Frame.Origin)))
                .IfNone(Widget.Empty);

        bool Differs(Property<ArchState> of)
            => (from first in of.Number(before) from last in of.Number(after) select Apart(first, last)).IfNone(() => !of.Differences(before, after).IsEmpty);

        static Readout Value(Property<ArchState> of, ArchState state) => of.In(new Snapshot<ArchState>([state], static (_, _) => unitIO)).Rescaled(state.Metre);

        Widget Told(Readout name, Readout from, Readout to, Point3d start, Point3d end)
            => Echoed(before.Arch, after.Arch, Readout.Of($"{name}  {from} → {to.Weighted(Font.FontWeight.Medium).Accented(1d)}"), start, end);
    }

    private static Widget Echoed(Arch before, Arch after, Readout said, Point3d from, Point3d to) {
        (WidgetPart start, WidgetPart end) = (WidgetPart.Anchored(from), WidgetPart.Anchored(to));
        Scalar apart = ScalarPoint.OnScreen(start).Distance(ScalarPoint.OnScreen(end)) >= 7d;
        bool relaid = (before.Shape, before.Span, before.Row) == (after.Shape, after.Span, after.Row) && before.Ring != after.Ring;
        return new Widget(start, end) + Note(to, said)
            + (relaid ? Seams(before, s_trace) + Seams(after, s_active.Faded(0.32d)) : Widget.Empty)
            + (before.Contour == after.Contour && before.Row == after.Row ? Widget.Empty : Contour(before, s_trace))
            + GuideDrawing.Trace(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active).While(apart)
            + GuideDrawing.Trace(new Primitive.Path(from), s_ink with { Extent = Some<Scalar>(7d) }).While(apart);
    }

    // --- [TRANSFORMS]

    private static readonly WidgetStyleSheet s_motion = new(HashMap(
        ((WidgetRole.Line, Option<uint>.None), WidgetStyle.Empty.Stroked(GuideDrawing.Active, 1.65d)),
        ((WidgetRole.Sweep, Option<uint>.None), new WidgetStyle { Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.075d) })));

    public static Widget Transforming(WidgetState<ArchState> widget, Transform transform, RhinoViewport viewport) {
        (ArchState state, Arch before) = (widget.Value, widget.Value.Arch);
        return (from change in FrameChange.Of(before.Span.Frame, transform)
                from moved in before.Moved(transform)
                select (Scaled: (change.Scale - new Vector3d(1d, 1d, 1d)).Length > RhinoMath.SqrtEpsilon, Moved: moved)).ToOption().Filter(result => result.Moved != before).Map(result => {
                    Arch moved = result.Moved;
                    Seq<Arch> rest = state.Menu.IsSome ? widget.Targets.Tail.Choose(target => target.Arch.Moved(transform).ToOption()) : [];
                    return Monoid.combine(moved.Cons(rest).Map(static next => Preview(next))) + Contour(before, s_trace)
                        + GuideDrawing.Trace(new Primitive.Path(before.Span.Start, before.Span.End), s_trace)
                        + GuideDrawing.Trace(new Primitive.Path(moved.Span.Start, moved.Span.End), s_active)
                        + (result.Scaled ? Sized(moved, Graduation.Linear(widget.Units))
                            : Manipulators.Motion(before.Span.Frame, moved.Span.Frame, double.Max(before.Length / 2d, before.Top.DistanceTo(before.Span.Frame.Origin)),
                                viewport, widget.Units, Graduation.Angular(widget.Document)).Styled(s_motion) + Clearance(state, moved, widget.Units.Tolerances))
                        + CalloutViewport.Of(viewport).Bind(screen => new ArchDetail(state.With(moved), viewport, screen, []).Moved(before, widget)).Map(static pose => pose.Widget).IfNone(Widget.Empty);
                }).IfNone(Widget.Empty);
    }

    private static Widget Sized(Arch arch, Seq<Graduation> graduation)
        => GuideDrawing.Trace(new Primitive.Ruler(new Track(new Primitive.Path(arch.Span.Start, arch.Span.End), 0d, arch.Length), graduation) { TickSpacing = 12d, Spacing = 56d, Ends = false }, s_ink)
            + Note(arch.Top, Readout.Of($"{Readout.Length(arch.Length).Sized(20d)}  Span\nRise  {Readout.Length(arch.Rise)}")
                + arch.Ring.Map(static ring => Readout.Of($"   Depth  {Readout.Length(ring.Depth)}")).IfNone(static () => new Readout()));

    private static Widget Clearance(ArchState state, Arch moved, Tolerances tolerances) {
        double parallel = double.Cos(tolerances.Angle);
        Seq<Arch> neighbors = state.Beside.Map(static row => row.Bay);
        static Point3d Bearing(Arch arch, bool right)
            => arch.Section.Map(section => arch.Facing.PointAt(section.Outer(right ? 2d : 0d).Real * arch.Length, -arch.Springing))
                .IfNone(() => right ? arch.Span.End : arch.Span.Start);
        return moved.Stood.Bind(bay => neighbors.Choose(other => {
            Plane frame = bay.Span.Frame;
            Plane nearby = other.Span.Frame;
            Vector3d delta = nearby.Origin - frame.Origin;
            double alignment = nearby.XAxis * frame.XAxis;
            return double.Abs(alignment) < parallel || double.Abs(nearby.YAxis * frame.YAxis) < parallel
                || double.Abs(delta * frame.YAxis) > tolerances.Absolute || double.Abs(delta * frame.ZAxis) > tolerances.Absolute
                ? None : Gap(bay, other, frame, delta * frame.XAxis >= 0d, alignment > 0d);
        })).Map(Some).DefaultIfEmpty(None).MinBy(static pair => pair.Map(static gap => gap.Distance).IfNone(double.PositiveInfinity)).Map(pair => {
            bool overlap = pair.Distance < -tolerances.Absolute;
            WidgetStyle style = overlap ? s_ink with { Stroke = Some<WidgetPaint>(GuideDrawing.Fault) } : s_ink;
            Readout apart = Readout.Length(double.Abs(pair.Distance));
            Readout readout = double.Abs(pair.Distance) <= tolerances.Absolute ? "The feet meet" : overlap ? Readout.Of($"The feet overlap by {apart}") : Readout.Of($"{apart} clear between the feet");
            return GuideDrawing.Trace(new Primitive.Path(pair.Start, pair.End), style) + Note(pair.Start + (pair.End - pair.Start) / 2d, readout);
        }).IfNone(Widget.Empty);

        static Option<(Point3d Start, Point3d End, double Distance)> Gap(Arch bay, Arch other, Plane frame, bool right, bool aligned) {
            Point3d start = Bearing(bay, right);
            Point3d end = Bearing(other, right != aligned);
            double gap = (end - start) * frame.XAxis * (right ? 1d : -1d);
            return gap <= bay.Length ? Some((start, end, gap)) : None;
        }
    }
}
