using System.Collections.Generic;
using System.Globalization;
using Arches.Placement;
using Arches.Viewport.Controls;
using Arches.Viewport.Inspection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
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
            + new Widget(arch.Stood.Choose(bay => bay.Ring.Map(_ => Linework(ink.Faded(0.22d) with { Width = Some<Scalar>(0.85d) },
                Joints(bay).Add(GuideDrawing.Path(bay.Contour.Map(bay.Back), closed: true))))));
    }

    internal static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => Linework(style, GuideDrawing.Path(bay.Contour, bay.Ring.IsSome))));

    internal static Widget Seams(Arch arch, WidgetStyle style)
        => new(arch.Stood.Filter(static bay => bay.Ring.IsSome).Map(bay => Linework(style, Joints(bay))));

    private static Seq<Primitive> Joints(Arch bay)
        => ArchStone.Shown(bay).Bind(static stone => stone.Unit.Beds).Distinct().Map<Primitive>(joint => new Primitive.Path(bay.At(joint.Intrados), bay.At(joint.Extrados))).Strict();

    private static WidgetPart Linework(WidgetStyle style, params Seq<Primitive> paths) => new(paths) { Role = WidgetRole.Line, Style = style };

    internal static Widget Drafted(Arch arch, ArchDraft draft) {
        Plane face = arch.Facing;
        double half = arch.Length / 2d;
        double rise = arch.Shape.Profile.Rise * arch.Length;
        Seq<Primitive> witnesses = [
            .. draft.SpanPicked ? Seq<Primitive>(new Primitive.Path(face.Origin, arch.Top), new Primitive.Path(face.PointAt(-1.4d * half, rise), face.PointAt(1.4d * half, rise))) : [],
            .. draft.Centered ? Seq<Primitive>(new Primitive.Path(face.PointAt(-half, 0d), face.Origin, face.PointAt(half, 0d))) : [],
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
            + new Widget(arch.Stood.Bind(bay => OutlineStones(ArchStone.Shown(bay), seams, rear)
                .Add(Linework(contour, GuideDrawing.Path(bay.Contour, bay.Ring.IsSome)))).Strict());

    private static Widget Shaded(Arch arch, WireframePreview style, bool settled)
        => Monoid.combine(arch.Stood.Map(placed => ReliefFor(placed, style, settled).In(new PartFrame.Model(placed.Span.Frame))));

    private static Widget ReliefFor(Arch arch, WireframePreview style, bool settled) {
        double half = arch.Length / 2d;
        Arch bay = new(arch.Shape, ArchSpan.Create(new Point3d(-half, 0d, 0d), new Point3d(half, 0d, 0d), Vector3d.ZAxis)) {
            Stilt = arch.Stilt, Ring = arch.Ring, OutwardDepth = arch.OutwardDepth,
        };
        return style.Of(new Primitive.Built(bay, conditions => conditions.Fidelity == Fidelity.Draft
            ? DraftMesh(bay)
            : (from stones in Scopes.Acquired(ArchGeometry.Stones(conditions, bay))
               from meshes in Scopes.Acquired(Scopes.Transfer(stones.Values.Map(piece => new Tessellation.Meshed().Run(conditions, piece))))
               from joined in new MeshCombination.Joined().Single(conditions, meshes.Bind(static batch => batch.Values))
               select Seq<GeometryBase>(joined)).Bracket()) {
            Fidelity = settled ? Fidelity.Final : Fidelity.Draft, RequiredForPresentation = false,
        });
    }

    private static IO<Seq<GeometryBase>> DraftMesh(Arch bay)
        => Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() => {
            ArchStone.Shown(bay).Iter(stone => Append(mesh, stone.Outline, bay.Inward));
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

    public static Widget Echo(ArchState before, ArchState after)
        => before.Arch == after.Arch || after.Menu.IsSome ? Widget.Empty
            : (from first in before.Arch.Stood.Last
               from last in after.Arch.Stood.Last
               from row in Change(before, after, first.Span.End, last.Span.End)
               select Echoed(before, after, row.Name, row.Value, row.At)).IfNone(Widget.Empty);

    private static Option<(string Name, Func<ArchState, Readout> Value, Func<ArchState, Point3d> At)> Change(ArchState before, ArchState after, Point3d beforeEnd, Point3d afterEnd) {
        static Point3d Top(ArchState state) => state.Arch.Top;
        static Point3d Edge(ArchState state) => state.Arch.Section.Map(section => state.Arch.At(section.Outer(1d, section.Ring.KeyProjection))).IfNone(state.Arch.Top);
        Point3d End(ArchState state) => ReferenceEquals(state, before) ? beforeEnd : afterEnd;
        static Point3d Back(ArchState state) => state.Arch.Back(state.Arch.Span.End);
        static Point3d Arm(ArchState state) => state.Arch.Span.At(0.95d);
        static bool Apart(double from, double to) => double.Abs(from - to) > RhinoMath.ZeroTolerance;
        Point3d origin = before.Arch.Span.Frame.Origin;
        bool start = before.Arch.Span.Start.DistanceTo(after.Arch.Span.Start) > before.Arch.Span.End.DistanceTo(after.Arch.Span.End);

        return Changed("Opening", static state => state.Arch.Wall.IsSome, static state => state.Arch.Wall.IsSome ? "Cut" : "Uncut", Back)
            || Changed("Profile", static state => state.Title, static state => Readout.Of($"{state.Title}  {Readout.Length(state.Rise)}"), Top)
            || Count("Lobes", static state => state.Lobes, Top)
            || Changed("Crown", static state => state.Crown, static state => Item.Named(unit, state.Crown).Name, Top)
            || Length("Span", static state => state.Span, state => start ? state.Arch.Span.Start : state.Arch.Span.End, Apart)
            || Length("Rise", static state => state.Rise, Top)
            || Length("Stilt", static state => state.Arch.Stilt, static state => state.Arch.Facing.PointAt(-state.Span / 2d, 0d))
            || Changed("Ring", static state => state.Ring, static state => state.Arch.Ring.IsNone ? "Line" : Readout.Length(state.Ring), Edge)
            || Count("Rings", static state => state.Stone.Orders.Count, Edge)
            || Length("Step between rings", static state => ArchParameters.Step(state.Stone), Edge)
            || Changed("Whole bricks", static state => ArchParameters.Rough(state.Stone), static state => ArchParameters.Rough(state.Stone) ? "On" : "Off", Edge)
            || Length("Foot", static state => state.Stone.Foot, static state => state.Arch.Facing.PointAt(state.Span / 2d + state.Stone.Foot, 0d))
            || Count("Bays", static state => state.Bays, End)
            || Length("Pier", static state => state.Pier, End)
            || Changed("Depth", static state => (state.Depth, state.Arch.OutwardDepth), static state => Readout.Length(state.Depth), Back)
            || Angle("Splay", static state => state.Stone.LeftJamb, static state => state.Arch.Back(state.Arch.Span.Start))
            || Angle("Splay", static state => state.Stone.RightJamb, Back)
            || Angle("Abutment", static state => state.Stone.Slope, Arm)
            || Changed("Keystone", static state => (state.Stone.Keystone, state.Stone.KeyProjection),
                static state => state.Stone.Keystone ? Readout.Length(state.Stone.KeyProjection) : "Off", Edge)
            || Changed("Key width", static state => state.Stone.KeyWidth, static state => string.Create(CultureInfo.CurrentCulture, $"{state.Stone.KeyWidth:0.##} ×"), Edge)
            || Count("Stones", static state => state.Stone.Count, Edge)
            || Length("Joint", static state => state.Stone.Joint, Edge)
            || Changed("Back", static state => state.Stone.Corner, static state => Item.Named(unit, state.Stone.Corner).Name, Edge)
            || Changed("Turn", static state => state.Arch.Span.Frame.XAxis, static state => Readout.Angle(state.Heading), Arm,
                static (first, second) => (first - second).Length > RhinoMath.SqrtEpsilon)
            || Angle("Tilt", static state => state.Tilt, Top, Apart)
            || Length("Move", state => origin.DistanceTo(state.Arch.Span.Frame.Origin), static state => state.Arch.Span.Frame.Origin, Apart);

        Option<(string, Func<ArchState, Readout>, Func<ArchState, Point3d>)> Changed<T>(string name, Func<ArchState, T> read, Func<ArchState, Readout> format,
            Func<ArchState, Point3d> at, Func<T, T, bool>? differs = null) where T : notnull {
            (T from, T to) = (read(before), read(after));
            return (differs?.Invoke(from, to) ?? !EqualityComparer<T>.Default.Equals(from, to)) ? Some((name, format, at)) : None;
        }

        Option<(string, Func<ArchState, Readout>, Func<ArchState, Point3d>)> Length(string name, Func<ArchState, double> read,
            Func<ArchState, Point3d> at, Func<double, double, bool>? differs = null) => Changed(name, read, state => Readout.Length(read(state)), at, differs);

        Option<(string, Func<ArchState, Readout>, Func<ArchState, Point3d>)> Angle(string name, Func<ArchState, double> read,
            Func<ArchState, Point3d> at, Func<double, double, bool>? differs = null) => Changed(name, read, state => Readout.Angle(read(state)), at, differs);

        Option<(string, Func<ArchState, Readout>, Func<ArchState, Point3d>)> Count(string name, Func<ArchState, int> read, Func<ArchState, Point3d> at)
            => Changed(name, read, state => read(state).ToString(CultureInfo.CurrentCulture), at);
    }

    private static Widget Echoed(ArchState before, ArchState after, string name, Func<ArchState, Readout> value, Func<ArchState, Point3d> at) {
        (Point3d from, Point3d to) = (at(before), at(after));
        WidgetPart start = WidgetPart.Anchored(from);
        WidgetPart end = WidgetPart.Anchored(to);
        Scalar apart = ScalarPoint.OnScreen(start).Distance(ScalarPoint.OnScreen(end)) >= 7d;
        Widget trail = before.Arch.Shape == after.Arch.Shape && before.Arch.Span == after.Arch.Span && before.Arch.Row == after.Arch.Row
            && before.Arch.Ring.IsSome && after.Arch.Ring.IsSome
            && (before.Stone.Count, before.Stone.Joint, before.Stone.Keystone, before.Stone.KeyWidth, before.Stone.Orders, before.Stone.Level)
                != (after.Stone.Count, after.Stone.Joint, after.Stone.Keystone, after.Stone.KeyWidth, after.Stone.Orders, after.Stone.Level)
            ? Seams(before.Arch, s_trace) + Seams(after.Arch, s_active.Faded(0.32d))
            : before.Arch.Contour == after.Arch.Contour && before.Arch.Row == after.Arch.Row ? Widget.Empty : Contour(before.Arch, s_trace);
        return new Widget(start, end)
            + Note(to, Readout.Of($"{name}  {value(before)} → {value(after).Weighted(Font.FontWeight.Medium).Accented(1d)}"))
            + trail
            + GuideDrawing.Trace(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active).While(apart)
            + GuideDrawing.Trace(new Primitive.Path(from), s_ink with { Extent = Some<Scalar>(7d) }).While(apart);
    }

    // --- [TRANSFORMS]

    public static Widget Transforming(WidgetState<ArchState> widget, Transform transform, RhinoViewport viewport) {
        ArchState state = widget.Value;
        Arch before = state.Arch;
        return FrameChange.Of(before.Span.Frame, transform).Bind(change => before.Moved(transform).Map(moved => (change, moved)))
            .ToOption().Filter(result => result.moved != before).Map(result => {
                (FrameChange change, Arch moved) = result;
                Point3d origin = before.Span.Frame.Origin;
                Point3d here = moved.Span.Frame.Origin;
                Vector3d shift = here - origin;
                Seq<Arch> rest = state.Menu.IsSome ? widget.Targets.Tail.Choose(target => target.Arch.Moved(transform).ToOption()) : [];
                Widget ground = Monoid.combine(moved.Cons(rest).Map(static next => Preview(next))) + Contour(before, s_trace)
                    + GuideDrawing.Trace(new Primitive.Path(before.Span.Start, before.Span.End), s_trace)
                    + GuideDrawing.Trace(new Primitive.Path(moved.Span.Start, moved.Span.End), s_active);
                Widget motion = (change.Scale - new Vector3d(1d, 1d, 1d)).Length > RhinoMath.SqrtEpsilon
                    ? Sized(moved, Graduation.Linear(widget.Units))
                    : Turned(before.Span.Frame, moved.Span.Frame).Match(
                        Some: turn => Sweep(before, moved, turn.Axis, turn.Angle, viewport, Graduation.Angular(widget.Document))
                            + Travel(here - shift * turn.Axis * turn.Axis, here, Graduation.Linear(widget.Units)),
                        None: () => Travel(origin, here, Graduation.Linear(widget.Units)) + Clearance(state, moved, widget.Units.Tolerances));
                return ground + motion + CalloutViewport.Of(viewport)
                    .Bind(screen => new ArchDetail(state.With(moved), viewport, screen, []).Moved(before, widget)).Map(static pose => pose.Widget).IfNone(Widget.Empty);
            }).IfNone(Widget.Empty);
    }

    private static Widget Travel(Point3d from, Point3d to, Seq<Graduation> graduation) {
        double length = from.DistanceTo(to);
        return length > RhinoMath.ZeroTolerance
            ? Ruler(from, to, length, graduation)
                + GuideDrawing.Trace(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active)
                + Note(to, Readout.Length(length).Sized(20d) + "  Move\n"
                    + Readout.Of($"X  {Readout.Length(to.X)}   Y  {Readout.Length(to.Y)}   Z  {Readout.Length(to.Z)}"))
            : Widget.Empty;
    }

    private static WidgetPart Ruler(Point3d from, Point3d to, double length, Seq<Graduation> graduation)
        => GuideDrawing.Trace(new Primitive.Ruler(new Track(new Primitive.Path(from, to), 0d, length), graduation) {
            TickSpacing = 12d, Spacing = 56d, Ends = false,
        }, s_ink);

    private static Widget Sized(Arch arch, Seq<Graduation> graduation)
        => Ruler(arch.Span.Start, arch.Span.End, arch.Length, graduation)
            + Note(arch.Top, Readout.Length(arch.Length).Sized(20d) + "  Span\n" + Readout.Of($"Rise  {Readout.Length(arch.Rise)}")
                + arch.Ring.Map(static ring => Readout.Of($"   Depth  {Readout.Length(ring.Depth)}")).IfNone(static () => new Readout()));

    private static Option<(Vector3d Axis, double Angle)> Turned(Plane original, Plane moved)
        => Quaternion.Rotation(original, moved).GetRotation(out double angle, out Vector3d axis)
            && double.Ieee754Remainder(angle, double.Tau) is var shortest && double.Abs(shortest) > RhinoMath.SqrtEpsilon && !axis.IsTiny()
                ? Some((axis, shortest)) : None;

    private static Widget Sweep(Arch before, Arch moved, Vector3d axis, double turn, RhinoViewport viewport, Seq<Graduation> graduation) {
        Point3d original = before.Span.Frame.Origin;
        Vector3d shift = moved.Span.Frame.Origin - original;
        Vector3d planar = shift - shift * axis * axis;
        Point3d pivot = original + (planar + Vector3d.CrossProduct(axis, planar) / double.Tan(turn / 2d)) / 2d;
        Plane originalFrame = before.Span.Frame;
        Vector3d radial = Seq(original - pivot, originalFrame.XAxis, originalFrame.YAxis, originalFrame.ZAxis)
            .Map(direction => direction - direction * axis * axis).Find(direction => direction.Length > RhinoMath.SqrtEpsilon).IfNone(Vector3d.Zero);
        Plane plane = new(pivot, radial, Vector3d.CrossProduct(axis, radial));
        double radius = double.Max(before.Length / 2d, before.Top.DistanceTo(original)) + original.DistanceTo(pivot);
        double low = double.Min(0d, turn);
        double high = double.Max(0d, turn);
        double margin = double.Min(double.DegreesToRadians(28d), before.Length / (2d * radius));
        Point3d At(double radians) => plane.PointAt(radius * double.Cos(radians), radius * double.Sin(radians));
        Interval extent = new(low - margin, high + margin);
        Track sweep = Track.Along(new Arc(new Circle(plane, radius), extent)) with { From = extent.T0, To = extent.T1 };
        (string kind, double repeat) = (axis.IsParallelTo(originalFrame.XAxis), axis.IsParallelTo(Vector3d.ZAxis)) switch {
            (not 0, _) => ("Tilt", moved.Span.Tilt.IfNone(0d) - before.Span.Tilt.IfNone(0d)),
            (_, not 0) => ("Turn", double.Ieee754Remainder(moved.Span.Heading - before.Span.Heading, double.Tau)),
            _ => ("Rotate", double.Abs(turn)),
        };
        Point3d end = At(turn);
        Point2d centerScreen = viewport.WorldToClient(pivot);
        Point2d endScreen = viewport.WorldToClient(end);
        Point3d label = centerScreen.IsValid && endScreen.IsValid && centerScreen.DistanceTo(endScreen) > 18d ? end : moved.Top;
        return GuideDrawing.Trace(new Primitive.Ruler(sweep, graduation) {
            Facing = RulerFacing.In(plane), Side = RulerSide.Right, Major = 7d, Medium = 7d, Minor = 3d, Ends = false,
        }, s_ink.Faded(0.65d))
            + GuideDrawing.Trace(new Primitive.Sector(plane, 0d, radius, low, high), s_active with { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.075d) })
            + GuideDrawing.Trace(new Primitive.Sector(plane, radius, low, high), s_active with { Width = Some<Scalar>(2d) })
            + GuideDrawing.Trace(new Primitive.Path(pivot, At(0d)), s_trace)
            + GuideDrawing.Trace(new Primitive.Path(pivot, end), s_active)
            + Note(label, Readout.Angle(repeat).Sized(20d) + $"  {kind}");
    }

    private static Widget Clearance(ArchState state, Arch moved, Tolerances tolerances) {
        double parallel = double.Cos(tolerances.Angle);
        Seq<Arch> neighbors = state.Beside.Map(static row => row.Bay);
        static Point3d Bearing(Arch arch, bool right)
            => arch.Section.Map(section => arch.Facing.PointAt(section.Outer(right ? 2d : 0d).Real * arch.Length, -arch.Stilt))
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
            Readout readout = double.Abs(pair.Distance) <= tolerances.Absolute ? "Bearings meet"
                : (Readout)(overlap ? "Bearing overlap  " : "Clear between bearings  ") + Readout.Length(double.Abs(pair.Distance));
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
