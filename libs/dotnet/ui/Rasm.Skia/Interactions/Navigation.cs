using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Interaction {
    public sealed record Navigate(Bound<PlotPlane> Plane) : Interaction {
        public HashSet<PhysicalAxis> Free { get; init; } = toHashSet(PhysicalAxis.Items);
        public Option<PlotPlane> Bounds { get; init; }
        public bool Boxed { get; init; }
        public (float Least, float Most) Magnification { get; init; } = (0f, float.PositiveInfinity);
        public Option<Vector2> Natural { get; init; }
        public Factor Notch { get; init; } = Factor.Create(1.2f);

        private bool CanMove => Plane.Settable && Plane.Value.Exists(plane => !Movable(plane).IsEmpty);

        // --- [DRAWING]

        private Bound<PlotPlane> Selection
            => Plane with {
                Settable = CanMove,
                Edited = edit => edit.Phase == EditPhase.Cancel ? Plane.Edited(edit)
                    : edit.From(Plane.Value).ToOption().Bind(next => Selected(Plane.Value.IfNone(next), next)).Bind(Contained)
                        .Map(plane => Plane.Write(edit.Phase, plane)).IfNone(unitIO),
            };

        public View Zooms
            => new View.Adaptive(context => {
                Messages words = Messages.Of(typeof(View).Assembly);
                CultureInfo culture = context.Format.Culture;
                return new View.Flex(PhysicalAxis.Horizontal, Seq<(StyleRole Glyph, string Label, Option<Interaction> Interaction)>(
                        (StyleRole.Add, words.Write(culture, "Zoom.In"), Button(SteppedPlane(-1))),
                        (StyleRole.Subtract, words.Write(culture, "Zoom.Out"), Button(SteppedPlane(1))),
                        (StyleRole.Revert, words.Write(culture, "Zoom.Reset"),
                            CanMove ? Plane.Restored.Map<Interaction>(effect => new Press(_ => effect))
                                || Button(Plane.Value.Bind(current => Selected(current, Rest(current))).Bind(Contained)) : None))
                    .Map(static control => (View)new View.Layers(new View.Layers { Style = new(control.Glyph) }) {
                        Style = new(StyleRole.Button) { States = control.Interaction.IsSome ? [StyleState.Borderless] : [StyleState.Borderless, StyleState.Disabled] },
                        Behavior = Behavior.None with { Interaction = control.Interaction },
                        Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = control.Label },
                    })) {
                    Style = StyleRole.Hud,
                    Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Label = words.Write(culture, "Zoom"), Orientation = PhysicalAxis.Horizontal },
                };

                Option<Interaction> Button(Option<PlotPlane> next)
                    => next.Filter(plane => Plane.Value != Some(plane)).Map<Interaction>(plane => new Press(_ => Plane.Write(EditPhase.Commit, plane)));
            });

        public View Overview(params Seq<View> content)
            => (Plane.Default || Plane.Value).Match(
                Some: rest => (View)new View.Plotted(rest, content.Add(new Brush(Selection).Drawn(rest)).Map(node => new Positioned(rest.Center, node))) {
                    Style = StyleRole.Well,
                    BoxSizing = BoxSizing.Content with { Aspect = rest.Proportion },
                },
                None: static () => new View.Layers());

        public Interaction Stepped(int notches)
            => new Press(_ => SteppedPlane(notches).Map(plane => Plane.Write(EditPhase.Commit, plane)).IfNone(unitIO));

        private Option<PlotPlane> SteppedPlane(int notches)
            => CanMove ? Plane.Value.Bind(view => Zoomed(view, view.Center, Math.Pow((float)Notch, notches)).Bind(Contained).Filter(next => next != view)) : None;

        // --- [GESTURES]

        internal Option<CursorShape> HoverCursor(HitTarget aim)
            => CanMove ? aim.Frame.Map(_ => Boxed ? CursorShape.Crosshair : CursorShape.Grab) : None;

        internal Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => CanMove ? aim.Frame.Bind(frame => gesture is Gesture.Press { Clicks: < 2 } && Boxed
                ? Boxing(frame).Began(gesture) : Tracking(frame, Extent(aim), discrete: false).Began(gesture)) : None;

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => CanMove ? aim.Frame.Bind(frame => Tracking(frame, Extent(aim), discrete: true).Stepped(gesture)) : None;

        private Option<PlotPlane> Commanded(PlotFrame frame, PlotPlane start, Gesture.Perform perform, SKPoint center, float extent)
            => perform.Action.SwitchPartially(
                (Navigate: this, Frame: frame, Start: start, Center: center, Extent: extent, Fine: perform.Convention.Bypasses(perform.Modifiers) ? (float)StepSize.Fine.Factor : 1f),
                @default: static (held, act) => act.Toward.Filter(toward => held.Navigate.Free.Contains(toward.Along) && held.Start.Dimension(toward.Along).IsSome).Bind(toward =>
                    toward.Granularity.Distance(held.Extent * held.Fine, held.Frame.Pixels(toward.Along)).Match(
                        Some: distance => held.Navigate.Panned(held.Frame, held.Start, held.Center + (SKPoint)(toward.Along.With(Vector2.Zero, toward.Sign) * distance), held.Center),
                        None: () => from bound in held.Navigate.Bounds.Bind(bounds => bounds.Dimension(toward.Along))
                                    from axis in held.Start.Dimension(toward.Along)
                                    let towardHigh = held.Frame.Sign(toward) == MathF.Sign(axis.Domain.Span)
                                    let delta = towardHigh ? bound.Domain.High - axis.Domain.High : bound.Domain.Low - axis.Domain.Low
                                    from plane in held.Start.Shifted(toward.Along.With(Vector2.Zero, delta))
                                    select plane)),
                increment: static held => held.Navigate.Notched(held.Frame, held.Start, held.Center, -held.Fine),
                decrement: static held => held.Navigate.Notched(held.Frame, held.Start, held.Center, held.Fine),
                reset: static held => held.Navigate.Cycled(held.Frame, held.Start));

        // --- [TRACKING]

        private Tracking<PlotPlane> Tracking(PlotFrame frame, float extent, bool discrete)
            => new(frame.Plane, [Tracking<PlotPlane>.Observe(identity, Plane.Write)], CursorShape.Grab) {
                Step = (start, _, gesture) => Moved(frame, start, gesture, extent, discrete).Bind(plane => Bounded(frame, plane)),
            };

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Boxing(PlotFrame frame)
            => new((frame.Plane, None), [Tracking<(PlotPlane Plane, Option<Figure.Region> Box)>.Observe(static view => view.Plane, Plane.Write)], CursorShape.Crosshair) {
                Step = (start, _, gesture) => gesture is Gesture.Press press
                    ? Some(start with {
                        Box = press.Enclosed(frame).Map(box => box with {
                            First = box.First.Filter(_ => Free.Contains(PhysicalAxis.Horizontal)),
                            Second = box.Second.Filter(_ => Free.Contains(PhysicalAxis.Vertical)),
                        }).Filter(static box => box.First.IsSome || box.Second.IsSome),
                    })
                    : None,
                Released = view => view.Box.Bind(box => Fitted(frame, view.Plane, box)).Map(static plane => (plane, Option<Figure.Region>.None)).IfNone(view),
                Preview = static view => view.Box.Map(static box => (Figure)box),
            };

        // --- [MOVES]

        private Option<PlotPlane> Moved(PlotFrame frame, PlotPlane start, Gesture gesture, float extent, bool discrete)
            => gesture switch {
                Gesture.Press { Clicks: >= 2 } press when !discrete => press.Clicked ? Cycled(frame, start) : Some(start),
                Gesture.Press press when !discrete => Panned(frame, start, press.From, press.At),
                Gesture.Perform perform when discrete => Commanded(frame, start, perform, frame.Point(start.Center), extent),
                Gesture.Scroll scroll => Wheeled(frame, start, scroll, extent, discrete),
                Gesture.Magnify pinched => frame.At(pinched.About).Bind(about => Zoomed(start, about, 1d / pinched.Scale)),
                Gesture.Rotate rotate when start is PlotPlane.Polar polar && Free.Contains(PhysicalAxis.Horizontal)
                    => start.Shifted(new Vector2((float)(-Math.IEEERemainder(rotate.Rotation, Math.Tau) / Math.Tau * polar.Angle.Domain.Span), 0f)),
                Gesture.Press or Gesture.Rotate or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
            };

        private Option<PlotPlane> Wheeled(PlotFrame frame, PlotPlane start, Gesture.Scroll scroll, float extent, bool discrete) {
            PhysicalAxis along = scroll.Along;
            bool free = Free.Contains(along) && start.Dimension(along).IsSome;
            bool zooms = scroll.Convention.IsCommand(scroll.Modifiers) || (discrete && !scroll.Precise && along == PhysicalAxis.Vertical && free);
            return scroll.Delta == Vector2.Zero ? Some(start) : zooms
                ? extent > 0f ? Notched(frame, start, scroll.At, -(double)along.Of(scroll.DeviceDelta) / extent) : None
                : free ? Panned(frame, start, scroll.At, scroll.At + (SKPoint)scroll.Delta) : None;
        }

        private Option<PlotPlane> Panned(PlotFrame frame, PlotPlane start, SKPoint from, SKPoint to)
            => frame.Delta(from, to).Bind(travel => start.Shifted(-Free.Fold(Vector2.Zero, (held, along) => along.With(held, along.Of(travel)))));

        private Option<PlotPlane> Zoomed(PlotPlane start, Vector2 about, double factor)
            => from rooms in Movable(start).Traverse(free => Room(start, free)).As()
               let range = rooms.Fold((Least: 0d, Most: double.PositiveInfinity),
                   static (limits, room) => (double.Max(limits.Least, room.Least), double.Min(limits.Most, room.Most)))
               where !rooms.IsEmpty && range.Least <= range.Most && factor >= 0d
               let held = (float)double.Clamp(factor, range.Least, range.Most)
               from plane in held is 1f ? Some(start) : start.Scaled(about, about, Free.Fold(Vector2.One, (factors, along) => along.With(factors, held)))
               select plane;

        private Option<PlotPlane> Notched(PlotFrame frame, PlotPlane start, SKPoint about, double notches) => frame.At(about).Bind(at => Zoomed(start, at, Math.Pow((float)Notch, notches)));

        private Option<PlotPlane> Fitted(PlotFrame frame, PlotPlane start, Figure.Region box)
            => from targets in Some(Movable(start)
                   .Choose(free => free.Along.Map(horizontal: box.First, vertical: box.Second).Map(target => (Free: free, Target: target))).Strict())
               where !targets.IsEmpty
               let shift = targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid - target.Free.Axis.Domain.Mid))
               from centered in start.Shifted(shift)
               let center = targets.Fold(centered.Center, static (held, target) => target.Free.Along.With(held, target.Target.Mid))
               from zoomed in Zoomed(centered, center, targets.Map(static target => Math.Abs((double)target.Target.Span / target.Free.Axis.Domain.Span)).Max(0d))
               from plane in Bounded(frame, zoomed)
               select plane;

        private Option<PlotPlane> Cycled(PlotFrame frame, PlotPlane start) {
            PlotPlane rest = Rest(start);
            return start != rest
                ? Selected(start, rest)
                : from natural in Natural
                  from factors in Movable(start)
                      .Traverse(free => Room(start, free).Map(room => (free.Along, Factor: (float)double.Clamp((double)frame.Pixels(free.Along)
                          * free.Along.Of(natural) / MathF.Abs(free.Axis.Domain.Span), room.Least, room.Most)))).As()
                  from plane in start.Scaled(start.Center, start.Center, factors.Fold(Vector2.One, static (held, factor) => factor.Along.With(held, factor.Factor)))
                  select plane;
        }

        private Option<PlotPlane> Selected(PlotPlane start, PlotPlane next)
            => start.Over((along, axis) => !Free.Contains(along) ? Some(axis) :
                from target in next.Dimension(along)
                from room in Room(start, (along, axis))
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

        private Option<PlotPlane> Bounded(PlotFrame frame, PlotPlane plane) => Contained(plane).Filter(held => (frame with { Plane = held }).Resolves);

        private Option<PlotPlane> Contained(PlotPlane plane)
            => Bounds.Match(Some: bounds => plane.Over((along, axis) => Free.Contains(along)
                ? bounds.Dimension(along).Match(Some: limit => Clamped(axis, limit.Domain), None: () => Some(axis)) : Some(axis)), None: () => Some(plane));

        private static Option<Axis> Clamped(Axis axis, AxisRange limit) {
            AxisRange current = axis.Domain;
            double width = Math.Min((double)limit.High - limit.Low, (double)current.High - current.Low);
            double low = Math.Max(limit.Low, Math.Min(current.Low, limit.High - width));
            double high = low + width;
            return current.Low >= limit.Low && current.High <= limit.High ? Some(axis)
                : (current.From < current.To ? AxisRange.Validated((float)low, (float)high) : AxisRange.Validated((float)high, (float)low))
                    .ToOption().Bind(axis.WithDomain);
        }

        // --- [READS]

        private Seq<(PhysicalAxis Along, Axis Axis)> Movable(PlotPlane plane) => plane.Dimensions.Filter(held => Free.Contains(held.Along));

        private PlotPlane Rest(PlotPlane current) => Plane.Default.IfNone(current);

        private static float Extent(HitTarget aim) => aim.Owner.Layout.Styled(StyleRole.Handle)[LengthProperty.Extent];

        private Option<(double Least, double Most, Option<AxisRange> Bounds)> Room(PlotPlane start, (PhysicalAxis Along, Axis Axis) held)
            => from rest in Rest(start).Dimension(held.Along)
               let span = Math.Abs((double)held.Axis.Domain.To - held.Axis.Domain.From)
               let reference = Math.Abs((double)rest.Domain.To - rest.Domain.From)
               let ratio = span / reference
               let least = double.Max(0d, Magnification.Least) / ratio
               let limits = Bounds.Bind(bounds => bounds.Dimension(held.Along)).Map(static bound => bound.Domain)
               let most = double.Min(Magnification.Most / ratio, limits.Map(bound => Math.Abs((double)bound.To - bound.From) / span).IfNone(double.PositiveInfinity))
               where double.IsFinite(least) && most > 0d && least <= most
               select (least, most, limits);
    }
}
