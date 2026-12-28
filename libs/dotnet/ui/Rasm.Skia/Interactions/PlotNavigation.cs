using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Brush(Bound<PlotPlane> Value) {
    public View Drawn(PlotPlane plane) {
        PlotPlane brush = Value.Value.IfNone(plane);
        Grips<PlotPlane> ends = Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end))));
        return new Interaction.Drag<PlotPlane>(Value, ends with {
            Placed = ends.Placed.Map<Func<PlotPlane, Vector2, Option<Key>, KeyModifiers, Option<(PlotPlane Value, Key Key)>>>(place => (current, at, nearest, modifiers) => (
                from bands in Some(current.Dimensions.Choose(held => plane.Ruler(held.Along).Bands.Map(axis => (held.Along, Axis: axis))).Strict())
                where !bands.IsEmpty && !modifiers.HasFlag(KeyModifiers.Shift)
                from banded in bands.FoldM(current, (held, band) => band.Axis.BandAt(band.Along.Of(at)).Bind(range => held.WithDomain(band.Along, range))).As()
                select (Value: banded, Key: (Key)new Key.Ordinal(1u))) || place(current, at, nearest, modifiers)),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = StyleRole.Selection }).Grown();
    }

    private static Lens<PlotPlane, Vector2> End(PlotPlane plane, PhysicalAxis along, Lens<AxisRange, float> end)
        => Lens<PlotPlane, Vector2>.New(
            brush => along.With(plane.Center, brush.Dimension(along).Map(axis => end.Get(axis.Domain)).IfNone(along.Of(plane.Center))),
            to => brush => brush.Dimension(along)
                .Bind(axis => brush.WithDomain(along, end.Set(plane.Ruler(along).Bands.Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));
}

internal sealed record PlotWindow(Interaction.Navigate Navigate, PlotPlane Plane) {
    internal PlotPlane Rest => Navigate.Plane.Default.IfNone(Plane);

    internal Seq<(PhysicalAxis Along, Axis Axis)> Movable => Plane.Dimensions.Filter(held => Navigate.Free.Contains(held.Along));

    internal Option<PlotPlane> Reset => Showing(Rest);

    internal Option<PlotPlane> Showing(PlotPlane next) => Selected(next).Bind(Contained);

    internal Option<PlotPlane> Stepped(int notches) => Zoomed(Plane.Center, Math.Pow((float)Navigate.Notch, notches)).Bind(Contained);

    internal Option<PlotPlane> Zoomed(Vector2 about, double factor)
        => from rooms in Movable.Traverse(free => Room(free)).As()
           let range = rooms.Fold((Least: 0d, Most: double.PositiveInfinity),
               static (limits, room) => (double.Max(limits.Least, room.Least), double.Min(limits.Most, room.Most)))
           where !rooms.IsEmpty && range.Least <= range.Most && factor >= 0d
           let held = (float)double.Clamp(factor, range.Least, range.Most)
           from plane in held is 1f ? Some(Plane) : Plane.Scaled(about, about, Navigate.Free.Fold(Vector2.One, (factors, along) => along.With(factors, held)))
           select plane;

    internal Option<PlotPlane> Fitted(Figure.Region box)
        => from targets in Some(Movable
               .Choose(free => free.Along.Map(horizontal: box.First, vertical: box.Second).Map(target => (Free: free, Target: target))).Strict())
           where !targets.IsEmpty
           from centered in Plane.Shifted(targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid - target.Free.Axis.Domain.Mid)))
           from zoomed in (this with { Plane = centered }).Zoomed(
               targets.Fold(centered.Center, static (held, target) => target.Free.Along.With(held, target.Target.Mid)),
               targets.Map(static target => Math.Abs((double)target.Target.Span / target.Free.Axis.Domain.Span)).Max(0d))
           select zoomed;

    internal Option<PlotPlane> Selected(PlotPlane next)
        => Plane.Over((along, axis) => !Navigate.Free.Contains(along) ? Some(axis) :
            from target in next.Dimension(along)
            from room in Room((along, axis))
            let range = target.Domain
            let limits = room.Bounds.IfNone(range)
            let first = float.Clamp(range.From, limits.Low, limits.High)
            let last = float.Clamp(range.To, limits.Low, limits.High)
            let ratio = Math.Abs(((double)last - first) / axis.Domain.Span)
            let scale = double.Clamp(ratio, room.Least, room.Most)
            let span = Math.CopySign(scale * MathF.Abs(axis.Domain.Span), range.Span)
            from domain in (scale.Equals(ratio) ? AxisRange.Validated(first, last)
                : first.Equals(axis.Domain.From) ? AxisRange.Validated(first, (float)(first + span)) : AxisRange.Validated((float)(last - span), last)).ToOption()
            from changed in domain == range ? Some(target) : target.WithDomain(domain)
            select changed);

    internal Option<PlotPlane> Contained(PlotPlane plane)
        => Navigate.Bounds.Map(bounds => plane.Over((along, axis) => bounds.Dimension(along).Filter(_ => Navigate.Free.Contains(along))
            .Match(Some: limit => Clamped(axis, limit.Domain), None: () => Some(axis)))).IfNone(Some(plane));

    private static Option<Axis> Clamped(Axis axis, AxisRange limit) {
        AxisRange current = axis.Domain;
        double width = Math.Min((double)limit.High - limit.Low, (double)current.High - current.Low);
        double low = Math.Max(limit.Low, Math.Min(current.Low, limit.High - width));
        double high = low + width;
        return current.Low >= limit.Low && current.High <= limit.High ? Some(axis)
            : (current.From < current.To ? AxisRange.Validated((float)low, (float)high) : AxisRange.Validated((float)high, (float)low))
                .ToOption().Bind(axis.WithDomain);
    }

    internal Option<(double Least, double Most, Option<AxisRange> Bounds)> Room((PhysicalAxis Along, Axis Axis) held)
        => from rest in Rest.Dimension(held.Along)
           let span = Math.Abs((double)held.Axis.Domain.To - held.Axis.Domain.From)
           let ratio = span / Math.Abs((double)rest.Domain.To - rest.Domain.From)
           let least = double.Max(0d, Navigate.Magnification.Least) / ratio
           let limits = Navigate.Bounds.Bind(bounds => bounds.Dimension(held.Along)).Map(static bound => bound.Domain)
           let most = double.Min(Navigate.Magnification.Most / ratio, limits.Map(bound => Math.Abs((double)bound.To - bound.From) / span).IfNone(double.PositiveInfinity))
           where double.IsFinite(least) && most > 0d && least <= most
           select (least, most, limits);
}

internal sealed record PlotNavigation(Interaction.Navigate Navigate, PlotFrame Frame, float Extent) {
    private PlotWindow Window => new(Navigate, Frame.Plane);

    internal CursorShape Cursor => Navigate.Boxed ? CursorShape.Crosshair : CursorShape.Grab;

    internal Option<Reply> Began(Gesture gesture)
        => gesture is Gesture.Press { Clicks: < 2 } && Navigate.Boxed ? Boxing().Began(gesture) : Moving(discrete: false).Began(gesture);

    internal Option<Reply> Performed(Gesture gesture) => Moving(discrete: true).Stepped(gesture);

    // --- [TRACKING]

    private Tracking<PlotPlane> Moving(bool discrete)
        => new(Frame.Plane, [Tracking<PlotPlane>.Observe(identity, Navigate.Plane.Write)], CursorShape.Grab) {
            Step = (_, _, gesture) => Moved(gesture, discrete).Bind(Resolved),
        };

    private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Boxing() {
        return new((Frame.Plane, None), [Tracking<(PlotPlane Plane, Option<Figure.Region> Box)>.Observe(static view => view.Plane, Navigate.Plane.Write)], CursorShape.Crosshair) {
            Step = (start, _, gesture) => gesture is Gesture.Press press ? Some(start with { Box = press.Enclosed(Frame).Bind(Freed) }) : None,
            Released = view => view.Box.Bind(Window.Fitted).Bind(Resolved).Map(static plane => (plane, Option<Figure.Region>.None)).IfNone(view),
            Preview = static view => view.Box.Map(static box => (Figure)box),
        };

        Option<Figure.Region> Freed(Figure.Region box)
            => Some(box with {
                First = box.First.Filter(_ => Navigate.Free.Contains(PhysicalAxis.Horizontal)),
                Second = box.Second.Filter(_ => Navigate.Free.Contains(PhysicalAxis.Vertical)),
            }).Filter(static held => held.First.IsSome || held.Second.IsSome);
    }

    private Option<PlotPlane> Resolved(PlotPlane plane) => Window.Contained(plane).Filter(held => (Frame with { Plane = held }).Resolves);

    // --- [MOVES]

    private Option<PlotPlane> Moved(Gesture gesture, bool discrete)
        => gesture switch {
            Gesture.Press { Clicks: >= 2 } press when !discrete => press.Clicked ? Cycled() : Some(Frame.Plane),
            Gesture.Press press when !discrete => Panned(press.From, press.At),
            Gesture.Perform perform when discrete => Commanded(perform),
            Gesture.Scroll scroll => Wheeled(scroll, discrete),
            Gesture.Magnify pinched => Frame.At(pinched.About).Bind(about => Window.Zoomed(about, 1d / pinched.Scale)),
            Gesture.Rotate rotate when Frame.Plane is PlotPlane.Polar polar && Navigate.Free.Contains(PhysicalAxis.Horizontal)
                => polar.Shifted(new Vector2((float)(-Math.IEEERemainder(rotate.Rotation, Math.Tau) / Math.Tau * polar.Angle.Domain.Span), 0f)),
            Gesture.Press or Gesture.Rotate or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
        };

    private Option<PlotPlane> Commanded(Gesture.Perform perform) {
        float fine = perform.Convention.Bypasses(perform.Modifiers) ? (float)StepSize.Fine.Factor : 1f;
        SKPoint center = Frame.Point(Frame.Plane.Center);
        return perform.Action.SwitchPartially(
            (Navigation: this, Center: center, Fine: fine),
            @default: static (held, act) => act.Toward.Bind(toward => held.Navigation.Directed(toward, held.Center, held.Fine)),
            increment: static held => held.Navigation.Notched(held.Center, -held.Fine),
            decrement: static held => held.Navigation.Notched(held.Center, held.Fine),
            reset: static held => held.Navigation.Cycled());
    }

    private Option<PlotPlane> Directed(Bearing toward, SKPoint center, float fine)
        => Frame.Plane.Dimension(toward.Along).Filter(_ => Navigate.Free.Contains(toward.Along)).Bind(axis =>
            toward.Granularity.Distance(Extent * fine, Frame.Pixels(toward.Along)).Match(
                Some: distance => Panned(center + (SKPoint)(toward.Along.With(Vector2.Zero, toward.Sign) * distance), center),
                None: () => Ended(toward, axis.Domain)));

    private Option<PlotPlane> Ended(Bearing toward, AxisRange domain)
        => Navigate.Bounds.Bind(bounds => bounds.Dimension(toward.Along)).Bind(bound => Frame.Plane.Shifted(toward.Along.With(Vector2.Zero,
            Frame.Sign(toward) == MathF.Sign(domain.Span) ? bound.Domain.High - domain.High : bound.Domain.Low - domain.Low)));

    private Option<PlotPlane> Wheeled(Gesture.Scroll scroll, bool discrete) {
        PhysicalAxis along = scroll.Along;
        bool free = Navigate.Free.Contains(along) && Frame.Plane.Dimension(along).IsSome;
        bool zooms = scroll.Convention.IsCommand(scroll.Modifiers) || (discrete && !scroll.Precise && along == PhysicalAxis.Vertical && free);
        return scroll.Delta == Vector2.Zero ? Some(Frame.Plane) : zooms
            ? Extent > 0f ? Notched(scroll.At, -(double)along.Of(scroll.DeviceDelta) / Extent) : None
            : free ? Panned(scroll.At, scroll.At + (SKPoint)scroll.Delta) : None;
    }

    private Option<PlotPlane> Panned(SKPoint from, SKPoint to)
        => Frame.Delta(from, to).Bind(travel => Frame.Plane.Shifted(-Navigate.Free.Fold(Vector2.Zero, (held, along) => along.With(held, along.Of(travel)))));

    private Option<PlotPlane> Notched(SKPoint about, double notches) => Frame.At(about).Bind(at => Window.Zoomed(at, Math.Pow((float)Navigate.Notch, notches)));

    private Option<PlotPlane> Cycled() {
        PlotWindow window = Window;
        return Frame.Plane != window.Rest ? window.Selected(window.Rest)
            : from natural in Navigate.Natural
              from factors in window.Movable
                  .Traverse(free => window.Room(free).Map(room => (free.Along, Factor: (float)double.Clamp((double)Frame.Pixels(free.Along)
                      * free.Along.Of(natural) / MathF.Abs(free.Axis.Domain.Span), room.Least, room.Most)))).As()
              from plane in Frame.Plane.Scaled(Frame.Plane.Center, Frame.Plane.Center, factors.Fold(Vector2.One, static (held, factor) => factor.Along.With(held, factor.Factor)))
              select plane;
    }
}
