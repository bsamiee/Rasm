using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public sealed record Navigate(Bound<PlotPlane> Plane) : Part {
        public HashSet<PhysicalAxis> Free { get; init; } = toHashSet(PhysicalAxis.Items);
        public Option<PlotPlane> Bounds { get; init; }
        public bool Boxed { get; init; }
        public (float Least, float Most) Magnification { get; init; } = (0f, float.PositiveInfinity);
        public Option<Vector2> Natural { get; init; }
        public Factor Notch { get; init; } = new(1.2f);

        // --- [DRAWING]

        private Bound<PlotPlane> Selection
            => Plane with {
                Edited = edit => edit.From(Plane.Value).ToOption().Bind(next => Selected(Plane.Value.IfNone(next), next)).Bind(Contained)
                    .Map(plane => Plane.Write(edit.Phase, plane)).IfNone(unitIO),
            };

        public View Zooms
            => new View.Flex(PhysicalAxis.Horizontal, Seq<(StyleRole Glyph, Option<Part> Part)>(
                    (StyleRole.Add, Some(Stepped(-1))),
                    (StyleRole.Subtract, Some(Stepped(1))),
                    (StyleRole.Revert, Plane.Default.Filter(rest => Plane.Value != Some(rest)).Map(_ => (Part)new Press(_ => Selection.Reset))))
                .Map(static zoom => (View)new View.Layers(new View.Layers { Style = new(zoom.Glyph) }) {
                    Style = new(StyleRole.Button) { States = zoom.Part.IsSome ? [StyleState.Borderless] : [StyleState.Borderless, StyleState.Disabled] },
                    Behavior = Behavior.None with { Part = zoom.Part },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                })) {
                Style = new(StyleRole.Hud),
            };

        public View Overview(params Seq<View> content)
            => (Plane.Default || Plane.Value).Match(
                Some: rest => (View)new View.Plotted(rest, content.Add(new Brush(Selection).Drawn(rest)).Map(node => new Pinned(rest.Center, node))) {
                    Style = new(StyleRole.Well),
                    BoxSizing = BoxSizing.Content with { Aspect = rest.Proportion },
                },
                None: static () => new View.Layers());

        public Part Stepped(int notches)
            => new Press(_ => Plane.Value.Bind(view => Zoomed(view, view.Center, MathF.Pow((float)Notch, notches))).Bind(Contained)
                .Map(plane => Plane.Write(EditPhase.Commit, plane)).IfNone(unitIO));

        // --- [GESTURES]

        internal Option<CursorShape> HoverCursor(HitTarget aim, SKPoint at, KeyModifiers modifiers)
            => aim.Frame.Map(_ => Boxed ? CursorShape.Crosshair : CursorShape.Grab);

        internal Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => (gesture switch {
                Gesture.Press { Clicks: >= 2 } => aim.Frame.Map(frame => Tracking(frame, (start, next) => next is Gesture.Press ? Cycled(frame, start) : None)),
                Gesture.Press when Boxed => aim.Frame.Map(Boxing),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform
                    or Gesture.Typed or Gesture.Composing or Gesture.EditText => aim.Frame.Map(frame => Panning(frame, Extent(aim))),
            }).Bind(tracking => tracking.Began(gesture));

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => aim.Frame.Bind(frame => Tracking(frame, (start, next) => next switch {
                Gesture.Scroll wheel => Wheeled(frame, start, wheel, Extent(aim), EditPhase.Step),
                Gesture.Perform perform => Commanded(frame, start, perform, new SKPoint(aim.Owner.Bounds.MidX, aim.Owner.Bounds.MidY), Extent(aim)),
                Gesture.Press or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
            }).Stepped(gesture));

        private Option<PlotPlane> Commanded(PlotFrame frame, PlotPlane start, Gesture.Perform perform, SKPoint center, float extent)
            => perform.Act.SwitchPartially(
                (Navigate: this, Frame: frame, Start: start, Center: center, Extent: extent, Fine: perform.Modifiers.HasFlag(KeyModifiers.Option) ? (float)Gear.Fine.Factor : 1f),
                @default: static (held, act) => act.Toward.Bind(toward => toward.Granularity.Distance(held.Extent, held.Frame.Pixels(toward.Along)).Match(
                    Some: distance => held.Navigate.Panned(held.Frame, held.Start, held.Center + (SKPoint)(toward.Along.With(Vector2.Zero, toward.Sign) * distance), held.Center),
                    None: () => from bound in held.Navigate.Bounds.Bind(bounds => bounds.Dimension(toward.Along))
                                from axis in held.Start.Dimension(toward.Along)
                                where held.Navigate.Free.Contains(toward.Along)
                                let towardHigh = held.Frame.Sign(toward) == MathF.Sign(axis.Domain.Span)
                                let delta = towardHigh ? bound.Domain.High - axis.Domain.High : bound.Domain.Low - axis.Domain.Low
                                from plane in held.Start.Shifted(toward.Along.With(Vector2.Zero, delta))
                                select plane)),
                increment: static held => held.Navigate.Notched(held.Frame, held.Start, held.Center, -held.Fine),
                decrement: static held => held.Navigate.Notched(held.Frame, held.Start, held.Center, held.Fine),
                reset: static held => held.Navigate.Cycled(held.Frame, held.Start));

        // --- [TRACKING]

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Tracking(PlotFrame frame, Func<PlotPlane, Gesture, Option<PlotPlane>> step)
            => new((frame.Plane, None), [Tracking<(PlotPlane Plane, Option<Figure.Region> Box)>.Observe(static view => view.Plane, Plane.Write)], CursorShape.Grab) {
                Step = (start, gesture) => step(start.Plane, gesture).Bind(plane => Bounded(frame, plane)).Map(static plane => (plane, Option<Figure.Region>.None)),
            };

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Boxing(PlotFrame frame)
            => Tracking(frame, static (_, _) => None) with {
                Cursor = CursorShape.Crosshair,
                Step = (start, gesture) => gesture is Gesture.Press press
                    ? Some(start with {
                        Box = press.Enclosed(frame).Map(box => box with {
                            First = box.First.Filter(_ => Free.Contains(PhysicalAxis.Horizontal)),
                            Second = box.Second.Filter(_ => Free.Contains(PhysicalAxis.Vertical)),
                        }),
                    })
                    : None,
                Released = view => view.Box.Bind(box => Fitted(frame, view.Plane, box)).Map(static plane => (plane, Option<Figure.Region>.None)).IfNone(view),
                Preview = static view => view.Box.Map(static box => (Figure)box),
            };

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Panning(PlotFrame frame, float extent)
            => Tracking(frame, (start, gesture) => gesture switch {
                Gesture.Press press => Panned(frame, start, press.From, press.At),
                Gesture.Scroll slid => Wheeled(frame, start, slid, extent, EditPhase.Preview),
                Gesture.Magnify pinched => frame.At(pinched.About).Bind(about => Zoomed(start, about, 1f / (1f + pinched.Magnification))),
                Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
            });

        // --- [MOVES]

        private Option<PlotPlane> Wheeled(PlotFrame frame, PlotPlane start, Gesture.Scroll scroll, float extent, EditPhase phase) {
            PhysicalAxis along = scroll.Along;
            bool free = Free.Contains(along);
            bool zooms = scroll.Modifiers.HasFlag(KeyModifiers.Primary) || (phase == EditPhase.Step && along == PhysicalAxis.Vertical && free);
            return (zooms, free, extent) switch {
                (true, _, > 0f) => Notched(frame, start, scroll.At, -along.Of(scroll.DeviceDelta) / extent),
                (false, true, _) => Panned(frame, start, scroll.At, scroll.At + (SKPoint)scroll.Delta),
                _ => None,
            };
        }

        private Option<PlotPlane> Panned(PlotFrame frame, PlotPlane start, SKPoint from, SKPoint to)
            => frame.Delta(from, to).Bind(travel => start.Shifted(-Free.Fold(Vector2.Zero, (held, along) => along.With(held, along.Of(travel)))));

        private Option<PlotPlane> Zoomed(PlotPlane start, Vector2 about, float factor)
            => from rooms in start.Dimensions.Filter(free => Free.Contains(free.Along)).Traverse(free => Room(start, free)).As()
               let range = rooms.Fold((Least: 0f, Most: float.PositiveInfinity),
                   static (limits, room) => (float.Max(limits.Least, room.Least), float.Min(limits.Most, room.Most)))
               where range.Least <= range.Most
               let held = float.Clamp(factor, range.Least, range.Most)
               from plane in held.CompareTo(1f) is 0 ? Some(start) : start.Scaled(about, about, Free.Fold(Vector2.One, (factors, along) => along.With(factors, held)))
               select plane;

        private Option<PlotPlane> Notched(PlotFrame frame, PlotPlane start, SKPoint about, float notches) => frame.At(about).Bind(at => Zoomed(start, at, MathF.Pow((float)Notch, notches)));

        private Option<PlotPlane> Fitted(PlotFrame frame, PlotPlane start, Figure.Region box)
            => start.Dimensions.Choose(free => free.Along.Map(horizontal: box.First, vertical: box.Second).Map(target => (Free: free, Target: target))).Strict() switch {
                { IsEmpty: true } => None,
                var targets => from centered in start.Shifted(targets.Fold(Vector2.Zero, static (held, target) =>
                                   target.Free.Along.With(held, target.Target.Mid - target.Free.Axis.Domain.Mid)))
                               from zoomed in Zoomed(centered, targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid)),
                                   targets.Map(static target => MathF.Abs(target.Target.Span / target.Free.Axis.Domain.Span)).Max(0f))
                               from plane in Bounded(frame, zoomed)
                               select plane,
            };

        private Option<PlotPlane> Cycled(PlotFrame frame, PlotPlane start) {
            PlotPlane rest = Rest(start);
            return start != rest
                ? Selected(start, rest)
                : from natural in Natural
                  from factors in start.Dimensions.Filter(free => Free.Contains(free.Along))
                      .Traverse(free => Room(start, free).Map(room => (free.Along, Factor: float.Clamp(frame.Pixels(free.Along)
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
                let ratio = MathF.Abs((last - first) / axis.Domain.Span)
                let scale = float.Clamp(ratio, room.Least, room.Most)
                let span = MathF.CopySign(scale * MathF.Abs(axis.Domain.Span), range.Span)
                from domain in (scale.Equals(ratio) ? AxisRange.Validated(first, last)
                    : first.Equals(axis.Domain.From) ? AxisRange.Validated(first, first + span) : AxisRange.Validated(last - span, last)).ToOption()
                from changed in domain == range ? Some(target) : target.WithDomain(domain)
                select changed);

        private Option<PlotPlane> Bounded(PlotFrame frame, PlotPlane plane) => Contained(plane).Filter(held => (frame with { Plane = held }).Resolves);

        private Option<PlotPlane> Contained(PlotPlane plane)
            => Bounds.Map(bounds => plane.Dimensions.Filter(held => Free.Contains(held.Along)).Fold(Vector2.Zero,
                (delta, held) => bounds.Dimension(held.Along).Map(bound => held.Along.With(delta,
                    float.Max(bound.Domain.Low - held.Axis.Domain.Low, 0f) + float.Min(bound.Domain.High - held.Axis.Domain.High, 0f))).IfNone(delta)))
                .Filter(static excess => excess != Vector2.Zero)
                .Match(Some: plane.Shifted, None: () => Some(plane));

        // --- [READS]

        private PlotPlane Rest(PlotPlane current) => Plane.Default.IfNone(current);

        private static float Extent(HitTarget aim) => aim.Owner.Layout.Styled(StyleRole.Handle)[StyleLength.Extent];

        private Option<(float Least, float Most, Option<AxisRange> Bounds)> Room(PlotPlane start, (PhysicalAxis Along, Axis Axis) held)
            => from rest in Rest(start).Dimension(held.Along)
               let span = MathF.Abs(held.Axis.Domain.Span)
               let ratio = span / MathF.Abs(rest.Domain.Span)
               let least = Magnification.Least / ratio
               let limits = Bounds.Bind(bounds => bounds.Dimension(held.Along)).Map(static bound => bound.Domain)
               let most = float.Min(Magnification.Most / ratio, limits.Map(bound => MathF.Abs(bound.Span) / span).IfNone(float.PositiveInfinity))
               where least <= most
               select (least, most, limits);
    }
}
