using System.Globalization;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [DRAWING] -------------------------------------------------------------------------

internal static class ArchMotion {
    private static readonly WidgetStyle s_ink = new() {
        Stroke = Some<WidgetPaint>(GuideDrawing.Ink), Width = Some<Scalar>(1.15d), Reveal = WidgetReveal.Always, HaloWidth = 0d,
    };

    private static readonly WidgetStyle s_trace = s_ink with { Dash = (4d, 4d), Opacity = Some<Scalar>(0.56d) };
    private static readonly WidgetStyle s_active = s_ink with { Stroke = Some<WidgetPaint>(GuideDrawing.Active), Width = Some<Scalar>(1.65d) };
    private static readonly ICache<(ArchShape From, ArchShape To), Seq<(System.Numerics.Complex From, System.Numerics.Complex To)>> s_correspondence =
        new ConcurrentLruBuilder<(ArchShape, ArchShape), Seq<(System.Numerics.Complex, System.Numerics.Complex)>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static WidgetPart Line(Primitive path, WidgetStyle style) => new(path) { Role = WidgetRole.Trace, Style = style };

    private static WidgetPart Note(Point3d point, Readout words)
        => new(new Primitive.Label(words, point) {
            Places = [new(new Vector2d(0d, 24d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 30,
        }) {
            Role = WidgetRole.Measure,
            Style = new WidgetStyle {
                Weight = Font.FontWeight.Normal, Reveal = WidgetReveal.Always,
            },
        };

    public static Widget Proposed(Arch before, Arch after, Scalar progress) {
        if (before == after)
            return Widget.Empty;

        Scalar share = progress.Max(0d).Min(1d);
        bool aligned = before.Shape != after.Shape && before.Span == after.Span && before.Row == after.Row && before.Up == after.Up;
        Scalar arrived = aligned ? share * share : share;
        WidgetStyle proposed = s_active with { OccludedOpacity = 0.72d };
        Widget witness = aligned ? ProfileTrace(before, after, share, proposed) : Widget.Empty;
        return ArchParts.Contour(before, s_trace with { Opacity = Some(0.56d * share) }).While(share)
            + witness
            + ArchParts.Preview(after,
                proposed with { Opacity = Some(arrived) },
                proposed with { Width = Some<Scalar>(1d), Opacity = Some(0.68d * arrived) },
                proposed with { Width = Some<Scalar>(1d), Dash = (3d, 3d), Opacity = Some(0.37d * arrived) }).While(arrived);
    }

    private static Widget ProfileTrace(Arch before, Arch after, Scalar share, WidgetStyle style) {
        Seq<(System.Numerics.Complex From, System.Numerics.Complex To)> profiles = s_correspondence.GetOrAdd((before.Shape, after.Shape), static shapes => {
            (ProfileLine from, ProfileLine to) = (shapes.From.Profile.Line, shapes.To.Profile.Line);
            return ProfileLine.Sampling(0d, 2d, from, to).Map(station => (from.At(station), to.At(station))).Strict();
        });
        Scalar trace = 4d * share * (1d - share);
        return Line(Primitive.Path.Between(profiles.Map(pair => (before.At(pair.From), after.At(pair.To))), share),
            style with { Dash = (4d, 3d), Opacity = Some(0.85d * trace) }).While(trace);
    }

    // --- [CHANGES]

    public static TimingCurve Leaving { get; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220d), Easing.EaseOut);

    public static Widget Echo(ArchState before, ArchState after)
        => before.Arch != after.Arch && after.Relatives.IsNone
            ? Changes(before, after).Find(row => row.When(before, after)).Map(row => Echoed(before, after, row.Name, row.Value, row.At)).IfNone(Widget.Empty)
            : Widget.Empty;

    private static Seq<(Func<ArchState, ArchState, bool> When, string Name, Func<ArchState, Readout> Value, Func<ArchState, Point3d> At)> Changes(
        ArchState before, ArchState after) {
        static Point3d Top(ArchState state) => state.Arch.Top;
        static Point3d Edge(ArchState state) => state.Arch.Section.Map(section => state.Arch.At(section.Outer(1d, section.Ring.KeyProjection))).IfNone(state.Arch.Top);
        static Point3d End(ArchState state) => state.Arch.Stood[^1].Span.End;
        static Point3d Back(ArchState state) => state.Arch.Deep(state.Depth) * state.Arch.Span.End;
        static Point3d Arm(ArchState state) => state.Arch.Span.At(0.95d);
        static bool Apart(double from, double to) => double.Abs(from - to) > RhinoMath.ZeroTolerance;
        bool left = before.Arch.Span.Start.DistanceTo(after.Arch.Span.Start) > before.Arch.Span.End.DistanceTo(after.Arch.Span.End);
        Point3d origin = before.Arch.Span.Frame.Origin;
        return [
            (static (a, b) => a.Arch.Wall != b.Arch.Wall, "Opening", static state => state.Arch.Wall.IsSome ? "Cut" : "Uncut", Back),
            (static (a, b) => a.Type != b.Type, "Profile", static state => Readout.Of($"{state.Type.Title}  {Readout.Length(state.Rise)}"), Top),
            (static (a, b) => a.Lobes != b.Lobes, "Lobes", static state => state.Lobes.ToString(CultureInfo.CurrentCulture), Top),
            (static (a, b) => a.Crown != b.Crown, "Crown", static state => Item.Named(unit, state.Crown).Name, Top),
            (static (a, b) => Apart(a.Span, b.Span), "Span", static state => Readout.Length(state.Span), state => left ? state.Arch.Span.Start : state.Arch.Span.End),
            (static (a, b) => a.Rise != b.Rise, "Rise", static state => Readout.Length(state.Rise), Top),
            (static (a, b) => a.Arch.Stilt != b.Arch.Stilt, "Stilt", static state => Readout.Length(state.Arch.Stilt),
                static state => state.Arch.Facing.PointAt(-state.Span / 2d, 0d)),
            (static (a, b) => a.Ring != b.Ring, "Ring", static state => state.Arch.Ring.IsNone ? "Line" : Readout.Length(state.Ring), Edge),
            (static (a, b) => a.Stone.Foot != b.Stone.Foot, "Foot", static state => Readout.Length(state.Stone.Foot),
                static state => state.Arch.Facing.PointAt(state.Span / 2d + state.Stone.Foot, 0d)),
            (static (a, b) => a.Bays != b.Bays, "Bays", static state => state.Bays.ToString(CultureInfo.CurrentCulture), End),
            (static (a, b) => a.Pier != b.Pier, "Pier", static state => Readout.Length(state.Pier), End),
            (static (a, b) => a.Depth != b.Depth, "Depth", static state => Readout.Length(state.Depth), Back),
            (static (a, b) => a.Stone.LeftJamb != b.Stone.LeftJamb, "Splay", static state => Readout.Angle(state.Stone.LeftJamb),
                static state => state.Arch.Deep(state.Depth) * state.Arch.Span.Start),
            (static (a, b) => a.Stone.RightJamb != b.Stone.RightJamb, "Splay", static state => Readout.Angle(state.Stone.RightJamb), Back),
            (static (a, b) => a.Stone.Slope != b.Stone.Slope, "Abutment", static state => Readout.Angle(state.Stone.Slope), Arm),
            (static (a, b) => a.Stone.Keystone != b.Stone.Keystone || a.Stone.KeyProjection != b.Stone.KeyProjection, "Keystone",
                static state => state.Stone.Keystone ? Readout.Length(state.Stone.KeyProjection) : "Off", Edge),
            (static (a, b) => a.Stone.KeyWidth != b.Stone.KeyWidth, "Key width", static state => string.Create(CultureInfo.CurrentCulture, $"{state.Stone.KeyWidth:0.##} ×"), Edge),
            (static (a, b) => a.Stone.Count != b.Stone.Count, "Stones", static state => state.Stone.Count.ToString(CultureInfo.CurrentCulture), Edge),
            (static (a, b) => a.Stone.Joint != b.Stone.Joint, "Joint", static state => Readout.Length(state.Stone.Joint), Edge),
            (static (a, b) => a.Stone.Corner != b.Stone.Corner, "Back", static state => Item.Named(unit, state.Stone.Corner).Name, Edge),
            (static (a, b) => (a.Arch.Span.Frame.XAxis - b.Arch.Span.Frame.XAxis).Length > RhinoMath.SqrtEpsilon, "Turn", static state => Readout.Angle(state.Heading), Arm),
            (static (a, b) => Apart(a.Tilt, b.Tilt), "Tilt", static state => Readout.Angle(state.Tilt), Top),
            (static (a, b) => Apart(a.Arch.Span.Frame.Origin.DistanceTo(b.Arch.Span.Frame.Origin), 0d), "Move",
                state => Readout.Length(origin.DistanceTo(state.Arch.Span.Frame.Origin)), static state => state.Arch.Span.Frame.Origin),
        ];
    }

    private static Widget Echoed(ArchState before, ArchState after, string name, Func<ArchState, Readout> value, Func<ArchState, Point3d> at) {
        (Point3d from, Point3d to) = (at(before), at(after));
        WidgetPart start = WidgetPart.Anchored(from);
        WidgetPart end = WidgetPart.Anchored(to);
        Scalar apart = ScalarPoint.OnScreen(start).Distance(ScalarPoint.OnScreen(end)) >= 7d;
        Widget trail = before.Arch.Shape == after.Arch.Shape && before.Arch.Span == after.Arch.Span && before.Arch.Row == after.Arch.Row
            && before.Arch.Ring.IsSome && after.Arch.Ring.IsSome
            && (before.Stone.Count, before.Stone.Joint, before.Stone.Keystone, before.Stone.KeyWidth)
                != (after.Stone.Count, after.Stone.Joint, after.Stone.Keystone, after.Stone.KeyWidth)
            ? ArchParts.Seams(before.Arch, s_trace) + ArchParts.Seams(after.Arch, s_active with { Opacity = Some<Scalar>(0.32d) })
            : before.Arch.Contour == after.Arch.Contour && before.Arch.Row == after.Arch.Row ? Widget.Empty : ArchParts.Contour(before.Arch, s_trace);
        return new Widget(start, end)
            + Note(to, Readout.Of($"{name}  {value(before)} → {value(after).Weighted(Font.FontWeight.Medium).Accented(1d)}"))
            + trail
            + (Line(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active) with { Shown = Some(apart) })
            + (Line(new Primitive.Path(from), s_ink with { Extent = Some<Scalar>(7d) }) with { Shown = Some(apart) });
    }

    // --- [GROUND]

    public static Widget Transforming(WidgetState<ArchState> widget, Transform transform, RhinoViewport viewport) {
        ArchState state = widget.Value;
        Arch before = state.Arch;
        return FrameChange.Of(before.Span.Frame, transform).Bind(change => before.Moved(transform).Map(moved => (change, moved)))
            .ToOption().Filter(result => result.moved != before).Map(result => {
            (FrameChange change, Arch moved) = result;
            Point3d origin = before.Span.Frame.Origin;
            Point3d here = moved.Span.Frame.Origin;
            Vector3d shift = here - origin;
            Widget ground = ArchParts.Contour(before, s_trace)
                + Line(new Primitive.Path(before.Span.Start, before.Span.End), s_trace)
                + Line(new Primitive.Path(moved.Span.Start, moved.Span.End), s_active);
            Widget motion = (change.Scale - new Vector3d(1d, 1d, 1d)).Length > RhinoMath.SqrtEpsilon
                ? Sized(moved, Graduation.Linear(widget.Units))
                : Turned(before.Span.Frame, moved.Span.Frame).Match(
                    Some: turn => Sweep(before, moved, turn.Axis, turn.Angle, viewport, Graduation.Angular(widget.Document))
                        + Travel(here - (shift * turn.Axis) * turn.Axis, here, Graduation.Linear(widget.Units)),
                    None: () => Travel(origin, here, Graduation.Linear(widget.Units)) + Clearance(state, moved, widget.Units.Tolerances));
            return ground + motion + new ArchDetail(state.With(moved), viewport).Moved(before, widget);
        }).IfNone(Widget.Empty);
    }

    private static Widget Travel(Point3d from, Point3d to, Seq<Graduation> graduation) {
        double length = from.DistanceTo(to);
        return length > RhinoMath.ZeroTolerance
            ? Ruler(from, to, length, graduation)
                + Line(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active)
                + Note(to, Readout.Length(length).Sized(20d) + "  Move\n"
                    + Readout.Of($"X  {Readout.Length(to.X)}   Y  {Readout.Length(to.Y)}   Z  {Readout.Length(to.Z)}"))
            : Widget.Empty;
    }

    private static WidgetPart Ruler(Point3d from, Point3d to, double length, Seq<Graduation> graduation)
        => Line(new Primitive.Ruler(new Rail(new Primitive.Path(from, to), 0d, length), graduation) {
            TickSpacing = 12d, Spacing = 56d, Ends = false,
        }, s_ink);

    private static Widget Sized(Arch arch, Seq<Graduation> graduation)
        => Ruler(arch.Span.Start, arch.Span.End, arch.Length, graduation)
            + Note(arch.Top, Readout.Length(arch.Length).Sized(20d) + "  Span\n" + Readout.Of($"Rise  {Readout.Length(arch.Rise)}")
                + arch.Ring.Map(ring => Readout.Of($"   Depth  {Readout.Length(ring.Depth)}")).IfNone(() => new Readout()));

    private static Option<(Vector3d Axis, double Angle)> Turned(Plane original, Plane moved)
        => Quaternion.Rotation(original, moved).GetRotation(out double angle, out Vector3d axis)
            && double.Ieee754Remainder(angle, double.Tau) is var shortest && double.Abs(shortest) > RhinoMath.SqrtEpsilon && !axis.IsTiny()
                ? Some((axis, shortest)) : None;

    private static Widget Sweep(Arch before, Arch moved, Vector3d axis, double turn, RhinoViewport viewport, Seq<Graduation> graduation) {
        Point3d original = before.Span.Frame.Origin;
        Vector3d shift = moved.Span.Frame.Origin - original;
        Vector3d planar = shift - (shift * axis) * axis;
        Point3d pivot = original + (planar + Vector3d.CrossProduct(axis, planar) / double.Tan(turn / 2d)) / 2d;
        Plane originalFrame = before.Span.Frame;
        Vector3d radial = Seq(original - pivot, originalFrame.XAxis, originalFrame.YAxis, originalFrame.ZAxis)
            .Map(direction => direction - (direction * axis) * axis).Find(direction => direction.Length > RhinoMath.SqrtEpsilon).IfNone(Vector3d.Zero);
        Plane plane = new(pivot, radial, Vector3d.CrossProduct(axis, radial));
        double radius = double.Max(before.Length / 2d, before.Top.DistanceTo(original)) + original.DistanceTo(pivot);
        double low = double.Min(0d, turn);
        double high = double.Max(0d, turn);
        double margin = double.Min(double.DegreesToRadians(28d), before.Length / (2d * radius));
        Point3d At(double radians) => plane.PointAt(radius * double.Cos(radians), radius * double.Sin(radians));
        Interval extent = new(low - margin, high + margin);
        int divisions = int.Max(2, (int)double.Ceiling(extent.Length / double.DegreesToRadians(2d)));
        Seq<ScalarPoint> stations = toSeq(Enumerable.Range(0, divisions + 1))
            .Map(index => (ScalarPoint)At(extent.ParameterAt((double)index / divisions))).Strict();
        Rail sweep = new(new Primitive.Path(stations), extent.T0, extent.T1) { ByLength = false };
        string kind = axis.IsParallelTo(originalFrame.XAxis) != 0 ? "Tilt" : axis.IsParallelTo(Vector3d.ZAxis) != 0 ? "Turn" : "Rotate";
        double repeat = kind == "Turn"
            ? double.Ieee754Remainder(moved.Span.Heading - before.Span.Heading, double.Tau)
            : kind == "Tilt" ? moved.Span.Tilt.IfNone(0d) - before.Span.Tilt.IfNone(0d) : double.Abs(turn);
        Point3d end = At(turn);
        Point2d centerScreen = viewport.WorldToClient(pivot);
        Point2d endScreen = viewport.WorldToClient(end);
        Point3d label = centerScreen.IsValid && endScreen.IsValid && centerScreen.DistanceTo(endScreen) > 18d ? end : moved.Top;
        return Line(new Primitive.Ruler(sweep, graduation) {
            Facing = new RulerFacing.In(plane), Side = RulerSide.Right, Major = 7d, Medium = 7d, Minor = 3d, Ends = false,
        }, s_ink with { Opacity = Some<Scalar>(0.65d) })
            + Line(new Primitive.Sector(plane, 0d, radius, low, high), s_active with { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.075d) })
            + Line(new Primitive.Sector(plane, radius, low, high), s_active with { Width = Some<Scalar>(2d) })
            + Line(new Primitive.Path(pivot, At(0d)), s_trace)
            + Line(new Primitive.Path(pivot, end), s_active)
            + Note(label, Readout.Angle(repeat).Sized(20d) + $"  {kind}");
    }

    private static Widget Clearance(ArchState state, Arch moved, Tolerances tolerances) {
        double parallel = double.Cos(tolerances.Angle);
        Seq<Arch> neighbors = state.Beside.Bind(static arch => arch.Stood).Strict();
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
        })).Fold(Option<(Point3d Start, Point3d End, double Distance)>.None, static (nearest, next) =>
            nearest.Exists(pair => pair.Distance <= next.Distance) ? nearest : Some(next)).Map(pair => {
                bool overlap = pair.Distance < -tolerances.Absolute;
                WidgetStyle style = overlap ? s_ink with { Stroke = Some<WidgetPaint>(GuideDrawing.Fault) } : s_ink;
                Readout readout = double.Abs(pair.Distance) <= tolerances.Absolute ? "Bearings meet"
                    : (Readout)(overlap ? "Bearing overlap  " : "Clear between bearings  ") + Readout.Length(double.Abs(pair.Distance));
                return Line(new Primitive.Path(pair.Start, pair.End), style) + Note(pair.Start + (pair.End - pair.Start) / 2d, readout);
            }).IfNone(Widget.Empty);

        static Option<(Point3d Start, Point3d End, double Distance)> Gap(Arch bay, Arch other, Plane frame, bool right, bool aligned) {
            Point3d start = Bearing(bay, right);
            Point3d end = Bearing(other, right != aligned);
            double gap = (end - start) * frame.XAxis * (right ? 1d : -1d);
            return gap <= bay.Length ? Some((start, end, gap)) : None;
        }
    }
}
