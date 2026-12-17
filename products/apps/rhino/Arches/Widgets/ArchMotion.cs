using System.Globalization;
using Arches.Profiles;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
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

    public static Widget Echo(ArchState before, ArchState after) {
        Arch a = before.Arch;
        Arch b = after.Arch;
        if (a == b)
            return Widget.Empty;

        static Point3d Edge(ArchState state) => state.Arch.Section.Map(section => state.Arch.At(section.Outer(1d, section.Ring.KeyProjection))).IfNone(state.Arch.Top);
        static Point3d End(ArchState state) => state.Arch.Stood[^1].Span.End;
        static Point3d Back(ArchState state) => state.Arch.Deep(state.Depth) * state.Arch.Span.End;
        static Point3d Arm(ArchState state) => state.Arch.Span.At(0.95d);
        Widget Change(string name, Func<ArchState, Readout> value, Func<ArchState, Point3d>? at = null) {
            Point3d from = at?.Invoke(before) ?? a.Top;
            Point3d to = at?.Invoke(after) ?? b.Top;
            Readout lead = Readout.Of($"{name}   {value(before)}   →   ");
            Readout result = new(value(after).Runs.Map(static run => run with { Weight = Font.FontWeight.Semibold, Accent = 1d }));
            WidgetPart anchor = WidgetPart.Anchored(to);
            Scalar longEnough = from.DistanceTo(to) >= 7d * new Scalar.PointAt(anchor);
            return anchor + Note(to, lead + result)
                + (Line(new Primitive.Path(a.Contour.Map(static point => (ScalarPoint)point)), s_trace) with { Shown = Some(longEnough) })
                + (Line(new Primitive.Path(from, to) { End = DimensionStyle.ArrowType.SolidTriangle }, s_active) with { Shown = Some(longEnough) })
                + (Line(new Primitive.Path(from), s_ink with { Extent = Some<Scalar>(7d) }) with { Shown = Some(longEnough) });
        }

        bool left = a.Span.Start.DistanceTo(b.Span.Start) > a.Span.End.DistanceTo(b.Span.End);
        return (before.Stone, after.Stone) switch {
            _ when a.Wall != b.Wall => Change("Opening", static s => s.Arch.Wall.IsSome ? "Cut" : "Uncut", Back),
            _ when double.Abs(before.Span - after.Span) > RhinoMath.ZeroTolerance
                => Change("Span", static s => Readout.Length(s.Span), s => left ? s.Arch.Span.Start : s.Arch.Span.End),
            _ when (a.Span.Frame.XAxis - b.Span.Frame.XAxis).Length > RhinoMath.SqrtEpsilon => Change("Turn", static s => Angle(s.Heading), Arm),
            _ when a.Span.Frame.Origin.DistanceTo(b.Span.Frame.Origin) > RhinoMath.ZeroTolerance =>
                Change("Move", s => Readout.Length(a.Span.Frame.Origin.DistanceTo(s.Arch.Span.Frame.Origin)), static s => s.Arch.Span.Frame.Origin),
            _ when before.Tilt != after.Tilt => Change("Tilt", static s => Angle(s.Tilt)),
            _ when before.Type != after.Type => Change("Profile", static s => Readout.Of($"{s.Type.Title}  {Readout.Length(s.Rise)}")),
            _ when before.Lobes != after.Lobes => Change("Lobes", static s => s.Lobes.ToString(CultureInfo.CurrentCulture)),
            _ when before.Crown != after.Crown => Change("Crown", static s => s.Crown == ArchCrown.Pointed ? "Pointed" : "Round"),
            _ when before.Rise != after.Rise => Change("Rise", static s => Readout.Length(s.Rise)),
            _ when a.Stilt != b.Stilt => Change("Stilt", static s => Readout.Length(s.Arch.Stilt), static s => s.Arch.Facing.PointAt(-s.Span / 2d, 0d)),
            _ when before.Ring != after.Ring => Change("Ring", static s => s.Arch.Ring.IsNone ? "Line" : Readout.Length(s.Ring), Edge),
            (var old, var next) when old.Foot != next.Foot
                => Change("Foot", static s => Readout.Length(s.Stone.Foot), static s => s.Arch.Facing.PointAt(s.Span / 2d + s.Stone.Foot, 0d)),
            _ when before.Bays != after.Bays => Change("Bays", static s => s.Bays.ToString(CultureInfo.CurrentCulture), End),
            _ when before.Pier != after.Pier => Change("Pier", static s => Readout.Length(s.Pier), End),
            _ when before.Depth != after.Depth => Change("Depth", static s => Readout.Length(s.Depth), Back),
            (var old, var next) when old.LeftJamb != next.LeftJamb => Change("Splay", static s => Angle(s.Stone.LeftJamb), static s => s.Arch.Deep(s.Depth) * s.Arch.Span.Start),
            (var old, var next) when old.RightJamb != next.RightJamb => Change("Splay", static s => Angle(s.Stone.RightJamb), Back),
            (var old, var next) when old.Slope != next.Slope => Change("Abutment", static s => Angle(s.Stone.Slope), Arm),
            (var old, var next) when old.Keystone != next.Keystone || old.KeyProjection != next.KeyProjection =>
                Change("Keystone", static s => s.Stone.Keystone ? Readout.Length(s.Stone.KeyProjection) : "Off", Edge),
            (var old, var next) when old.KeyWidth != next.KeyWidth
                => Change("Key width", static s => string.Create(CultureInfo.CurrentCulture, $"{s.Stone.KeyWidth:0.##} ×"), Edge),
            (var old, var next) when old.Count != next.Count => Change("Stones", static s => s.Stone.Count.ToString(CultureInfo.CurrentCulture), Edge),
            (var old, var next) when old.Joint != next.Joint => Change("Joint", static s => Readout.Length(s.Stone.Joint), Edge),
            _ => Widget.Empty,
        };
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
