using System.Globalization;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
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
    private static readonly WidgetStyle s_active = s_ink with { Stroke = Some<WidgetPaint>(GuideDrawing.Mint), Width = Some<Scalar>(1.65d) };

    private static Readout Angle(double radians) => new(new ReadoutRun.Value(radians, new Notation.Angle { Places = 1 }));

    private static WidgetPart Line(Primitive path, WidgetStyle style) => new(path) { Role = WidgetRole.Trace, Style = style };

    private static WidgetPart Note(Point3d point, Readout words)
        => new(new Primitive.Label(words, point) { Places = [new(new Vector2d(0d, 37d)), .. LabelPlace.Beside], Priority = 30 }) {
            Role = WidgetRole.Measure,
            Style = new WidgetStyle {
                Ink = Some<WidgetPaint>(GuideDrawing.Ink), FontSize = Some<Scalar>(13d), Reveal = WidgetReveal.Always,
                Fill = WidgetStyleSheet.Tint(new ColorBinding.Inherit(new ThemeKey.Ground(), []), 0.65d),
            },
        };

    // --- [CHANGES]

    public static TimingCurve Leaving { get; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(1150d), Easing.Validated(0.5d, 0d, 0.75d, 0d).ThrowIfFail());

    public static Widget Echo(ArchState before, ArchState after)
        => Changes(before, after).Find(row => after.Relatives.IsNone && row.When(before, after))
            .Map(row => Echoed(before, after, row.Name, row.Value, row.At)).IfNone(Widget.Empty);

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
            (static (a, b) => Apart(a.Span, b.Span), "Span", static state => Readout.Length(state.Span), state => left ? state.Arch.Span.Start : state.Arch.Span.End),
            (static (a, b) => (a.Arch.Span.Frame.XAxis - b.Arch.Span.Frame.XAxis).Length > RhinoMath.SqrtEpsilon, "Turn", static state => Angle(state.Heading), Arm),
            (static (a, b) => Apart(a.Arch.Span.Frame.Origin.DistanceTo(b.Arch.Span.Frame.Origin), 0d), "Move",
                state => Readout.Length(origin.DistanceTo(state.Arch.Span.Frame.Origin)), static state => state.Arch.Span.Frame.Origin),
            (static (a, b) => a.Tilt != b.Tilt, "Tilt", static state => Angle(state.Tilt), Top),
            (static (a, b) => a.Type != b.Type, "Profile", static state => Readout.Of($"{state.Type.Title}  {Readout.Length(state.Rise)}"), Top),
            (static (a, b) => a.Lobes != b.Lobes, "Lobes", static state => state.Lobes.ToString(CultureInfo.CurrentCulture), Top),
            (static (a, b) => a.Crown != b.Crown, "Crown", static state => Item.Named(unit, state.Crown).Name, Top),
            (static (a, b) => a.Rise != b.Rise, "Rise", static state => Readout.Length(state.Rise), Top),
            (static (a, b) => a.Arch.Stilt != b.Arch.Stilt, "Stilt", static state => Readout.Length(state.Arch.Stilt),
                static state => state.Arch.Facing.PointAt(-state.Span / 2d, 0d)),
            (static (a, b) => a.Ring != b.Ring, "Ring", static state => state.Arch.Ring.IsNone ? "Line" : Readout.Length(state.Ring), Edge),
            (static (a, b) => a.Stone.Foot != b.Stone.Foot, "Foot", static state => Readout.Length(state.Stone.Foot),
                static state => state.Arch.Facing.PointAt(state.Span / 2d + state.Stone.Foot, 0d)),
            (static (a, b) => a.Bays != b.Bays, "Bays", static state => state.Bays.ToString(CultureInfo.CurrentCulture), End),
            (static (a, b) => a.Pier != b.Pier, "Pier", static state => Readout.Length(state.Pier), End),
            (static (a, b) => a.Depth != b.Depth, "Depth", static state => Readout.Length(state.Depth), Back),
            (static (a, b) => a.Stone.LeftJamb != b.Stone.LeftJamb, "Splay", static state => Angle(state.Stone.LeftJamb),
                static state => state.Arch.Deep(state.Depth) * state.Arch.Span.Start),
            (static (a, b) => a.Stone.RightJamb != b.Stone.RightJamb, "Splay", static state => Angle(state.Stone.RightJamb), Back),
            (static (a, b) => a.Stone.Slope != b.Stone.Slope, "Abutment", static state => Angle(state.Stone.Slope), Arm),
            (static (a, b) => a.Stone.Keystone != b.Stone.Keystone || a.Stone.KeyProjection != b.Stone.KeyProjection, "Keystone",
                static state => state.Stone.Keystone ? Readout.Length(state.Stone.KeyProjection) : "Off", Edge),
            (static (a, b) => a.Stone.KeyWidth != b.Stone.KeyWidth, "Key width", static state => string.Create(CultureInfo.CurrentCulture, $"{state.Stone.KeyWidth:0.##} ×"), Edge),
            (static (a, b) => a.Stone.Count != b.Stone.Count, "Stones", static state => state.Stone.Count.ToString(CultureInfo.CurrentCulture), Edge),
            (static (a, b) => a.Stone.Joint != b.Stone.Joint, "Joint", static state => Readout.Length(state.Stone.Joint), Edge),
        ];
    }

    private static Widget Echoed(ArchState before, ArchState after, string name, Func<ArchState, Readout> value, Func<ArchState, Point3d> at) {
        (Point3d from, Point3d to) = (at(before), at(after));
        WidgetPart anchor = WidgetPart.Anchored(to);
        Scalar apart = from.DistanceTo(to) >= 7d * new Scalar.PointAt(anchor);
        return anchor
            + Note(to, Readout.Of($"{name}   {value(before)}   →   ")
                + new Readout(value(after).Runs.Map(static run => run with { Weight = Font.FontWeight.Semibold, Accent = 1d }).Strict()))
            + (Line(new Primitive.Path(before.Arch.Contour.Map(static point => (ScalarPoint)point)), s_trace) with { Shown = Some(apart) })
            + (Line(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active) with { Shown = Some(apart) })
            + (Line(new Primitive.Path(from), s_ink with { Extent = Some<Scalar>(7d) }) with { Shown = Some(apart) });
    }

    // --- [GROUND]

    public static Widget Transforming(WidgetState<ArchState> widget, Transform transform, RhinoViewport viewport) {
        ArchState state = widget.Value;
        Arch before = state.Arch;
        return FrameChange.Of(before.Span.Frame, transform).Bind(before.Moved).Map(moved => {
            Point3d origin = before.Span.Frame.Origin;
            Point3d here = moved.Span.Frame.Origin;
            Vector3d shift = here - origin;
            double turn = double.Ieee754Remainder(moved.Span.Heading - before.Span.Heading, double.Tau);
            Widget ground = ArchParts.Contour(before, s_trace)
                + Line(new Primitive.Path(before.Span.Start, before.Span.End), s_trace)
                + Line(new Primitive.Path(moved.Span.Start, moved.Span.End), s_active)
                + Note(origin, "Where it stood");
            Widget motion = double.Abs(turn) > RhinoMath.SqrtEpsilon
                ? Sweep(before, moved, turn)
                : shift.IsTiny() ? Widget.Empty
                : Space.Model.Read(viewport.ParentView.Document).Map<Widget>(units =>
                    Line(new Primitive.Ruler(new Rail(new Primitive.Path(origin, here), 0d, shift.Length), Graduation.Linear(units)) {
                        TickSpacing = 12d, Spacing = 56d, Ends = false,
                    }, s_ink)).IfFail(Widget.Empty)
                    + Line(new Primitive.Path(origin, here) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active)
                    + Note(here, Readout.Length(shift.Length).Sized(20d) + "  Move\n"
                        + Readout.Of($"X  {Readout.Length(moved.Span.Start.X)}   Y  {Readout.Length(moved.Span.Start.Y)}   Z  {Readout.Length(moved.Span.Start.Z)}"))
                    + Clearance(state, moved);
            return ground + motion + new ArchDetail(state.With(moved), viewport).Moved(before, widget);
        }).IfFail(Widget.Empty);
    }

    private static Widget Sweep(Arch before, Arch moved, double turn) {
        Point3d original = before.Span.Frame.Origin;
        Vector3d shift = moved.Span.Frame.Origin - original;
        Point3d pivot = original + (shift + Vector3d.CrossProduct(Vector3d.ZAxis, shift) / double.Tan(turn / 2d)) / 2d;
        Plane plane = Plane.WorldXY with { Origin = pivot };
        double start = double.Atan2(before.Span.Frame.XAxis.Y, before.Span.Frame.XAxis.X);
        double finish = start + turn;
        double radius = before.Length * 0.55d + original.DistanceTo(pivot);
        double low = double.Min(start, finish);
        double high = double.Max(start, finish);
        double margin = double.DegreesToRadians(28d);
        Point3d At(double radians) => plane.PointAt(radius * double.Cos(radians), radius * double.Sin(radians));
        Interval extent = new(low - margin, high + margin);
        Rail sweep = new(new ArcCurve(new Arc(new Circle(plane, radius), extent)), extent.T0, extent.T1);
        return Line(new Primitive.Ruler(sweep, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees)) {
            Facing = new RulerFacing.In(plane), Side = RulerSide.Right, Major = 7d, Medium = 7d, Minor = 3d, Ends = false,
        }, s_ink with { Opacity = Some<Scalar>(0.65d) })
            + Line(new Primitive.Sector(plane, 0d, radius, low, high), s_active with { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(GuideDrawing.Mint, 0.075d) })
            + Line(new Primitive.Sector(plane, radius, low, high), s_active with { Width = Some<Scalar>(2d) })
            + Line(new Primitive.Path(pivot, At(start)), s_trace)
            + Line(new Primitive.Path(pivot, At(finish)), s_active)
            + Note(At(finish), Angle(turn).Sized(20d) + "  Turn\nFrom X   " + Angle((finish + double.Tau) % double.Tau));
    }

    private static Widget Clearance(ArchState state, Arch moved) {
        Plane frame = moved.Span.Frame;
        static double Half(Arch arch) => arch.Length / 2d + arch.Ring.Map(static ring => ring.Foot).IfNone(0d);
        double tolerance = 0.01d * state.Metre;
        return toSeq(state.Beside.Filter(other => double.Abs(other.Span.Frame.XAxis * frame.XAxis) >= 0.999d)
            .Map(other => (Neighbor: other, Delta: other.Span.Frame.Origin - frame.Origin))
            .Filter(row => double.Abs(row.Delta * frame.YAxis) <= tolerance && double.Abs(row.Delta * frame.ZAxis) <= tolerance)
            .Map(row => (Offset: row.Delta * frame.XAxis, Gap: double.Abs(row.Delta * frame.XAxis) - Half(row.Neighbor) - Half(moved)))
            .OrderBy(static pair => pair.Gap)).Head.Filter(pair => pair.Gap <= moved.Length).Map(pair => {
                Vector3d direction = frame.XAxis * double.Sign(pair.Offset);
                Point3d start = frame.Origin + direction * Half(moved);
                Point3d end = start + direction * pair.Gap;
                WidgetStyle style = pair.Gap < 0d ? s_ink with { Stroke = Some<WidgetPaint>(GuideDrawing.Fault) } : s_ink;
                return Line(new Primitive.Path(start, end), style)
                    + Note(start + (end - start) / 2d, (Readout)(pair.Gap < 0d ? "Overlap  " : "Clear  ") + Readout.Length(double.Abs(pair.Gap)));
            }).IfNone(Widget.Empty);
    }
}
