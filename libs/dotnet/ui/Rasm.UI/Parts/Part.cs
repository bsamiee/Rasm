using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {

    // --- [GESTURES]

    internal Option<Reply> Began(Gesture gesture, HitTarget aim)
        => this switch {
            Press press => gesture is Gesture.Press ? Some(new Reply([], Some(press.Holding(aim.Owner.Bounds)))) : None,
            Choose choose => gesture is Gesture.Press press ? choose.Grasped(press, aim) : None,
            Drag drag => drag.Grasped(gesture, aim),
            Navigate navigate => navigate.Grasped(gesture, aim),
            Trace trace => gesture is Gesture.Press press ? trace.Traced(press, aim) : None,
            Select select => gesture is Gesture.Press press ? select.Spanned(press, aim) : None,
            Enter enter => gesture is Gesture.Press ? Some(enter.Opened(aim)) : None,
            Chord or Browse => gesture is Gesture.Press ? Some(new Reply([], None)) : None,
        };

    internal Option<Reply> Performed(Gesture gesture, HitTarget aim)
        => this switch {
            Press press => gesture is Gesture.Perform perform ? press.Acted(perform.Act, aim.Owner.Bounds).Map(static effect => new Reply([effect], None)) : None,
            Choose choose => gesture is Gesture.Perform perform ? choose.Acted(perform, aim) : None,
            Drag drag => drag.Acted(gesture, aim),
            Navigate navigate => navigate.Acted(gesture, aim),
            Trace => None,
            Select select => gesture is Gesture.Perform { Act: var act } && act == Act.SelectAll ? select.Whole(aim) : None,
            Enter enter => enter.Edited(gesture, aim),
            Chord chord => chord.Recorded(gesture),
            Browse => gesture is Gesture.Perform { Act.Activates: true } ? Some(new Reply([], None)) : None,
        };

    internal HashSet<Seq<Key>> Offers(LayoutNode owner)
        => this switch {
            Choose choose => toHashSet(owner.Path.Cons(choose.Tiles(owner).Map(static tile => tile.Layout.Path))),
            Drag drag => drag.Offered(owner),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => [owner.Path],
        };

    internal Option<Seq<Key>> Revealed(LayoutNode layout)
        => this switch {
            Choose choose => choose.Led(layout),
            Drag drag => drag.Led(layout),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => None,
        };

    internal Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => this switch {
            Choose choose => choose.Reported(before, after),
            Press or Drag or Navigate or Trace or Select or Enter or Chord or Browse => [],
        };

    // --- [CASES]

    public sealed record Press(Func<SKRect, IO<Unit>> Run) : Part {
        public Option<NodaTime.Duration> Repeats { get; init; }
        public Option<Func<SKRect, IO<Unit>>> Secondary { get; init; }
        public Option<IO<Unit>> Reset { get; init; }
        public Option<IO<Unit>> Delete { get; init; }

        internal Track Holding(SKRect bounds)
            => new(_ => new Reply([], Some(Holding(bounds))),
                gesture => gesture is Gesture.Press press && bounds.Contains(press.At) ? [Run(bounds)] : [],
                static () => []);

        internal Option<IO<Unit>> Acted(Act act, SKRect bounds)
            => act.SwitchPartially(
                (Press: this, Bounds: bounds),
                @default: static (_, _) => Option<IO<Unit>>.None,
                press: static held => Some(held.Press.Run(held.Bounds)),
                confirm: static held => Some(held.Press.Run(held.Bounds)),
                showMenu: static held => held.Press.Secondary.Map(secondary => secondary(held.Bounds)),
                reset: static held => held.Press.Reset,
                delete: static held => held.Press.Delete);
    }

    public abstract record Drag : Part {
        private protected Drag() { }

        internal abstract Option<Reply> Grasped(Gesture gesture, HitTarget aim);

        internal abstract Option<Reply> Acted(Gesture gesture, HitTarget aim);

        internal abstract HashSet<Seq<Key>> Offered(LayoutNode owner);

        internal abstract Option<Seq<Key>> Led(LayoutNode layout);
    }

    public sealed record Drag<T>(Bound<T> Value, Grips<T> Grips) : Drag where T : notnull {

        // --- [STATE]

        private static readonly Key s_ground = new Key.Named("ground");
        private static readonly Key s_layer = new Key.Named("grips");

        public Option<Bound<Selection>> Chosen { get; init; }
        public Option<Marquee> Marquee { get; init; }
        public Option<CursorShape> Ground { get; init; }
        public Func<Key, Vector2, View> Face { get; init; } = static (_, _) => new View.Layers { Style = new(StyleRole.Handle) };
        public Option<float> Gearing { get; init; }
        public Option<Factor> Fine { get; init; }
        public Func<Key, Option<Vector2>> Span { get; init; } = static _ => None;
        public bool Snaps { get; init; }

        private Selection Selected => Selection.Of(Chosen);

        // --- [DRAWING]

        public View Drawn(PlotPlane plane, params Seq<View> ground)
            => new View.Layers(
                new View.Plotted(plane, ground.Map(node => new Pinned(plane.Center, Changed(node)))) { Key = s_ground }.Grown(),
                new View.Plotted(plane, Value.Value.Map(Grips.Read).IfNone([]).Map(grip => new Pinned(grip.At, Spoken(Changed(Face(grip.Key, grip.At)), grip, Selected.Holds(grip.Key), plane, plane.Dimensions is [var only] ? Some(only) : None)) {
                    Span = Span(grip.Key),
                })) { Key = s_layer }.Grown()) {
                Behavior = Behavior.None with { Part = this },
            };

        private View Changed(View node) => Value.Changed ? node.WithState(StyleState.Changed) : node;

        private static View Spoken(View node, Grip grip, bool chosen, PlotPlane plane, Option<PlaneAxis> track)
            => node with {
                Key = grip.Key,
                Style = node.Style with { Role = node.Style.Role | Some(StyleRole.Handle), States = chosen ? node.Style.States.TryAdd(StyleState.Chosen) : node.Style.States },
                Spoken = node.Spoken.Combine(Accessible.Derived with {
                    Role = track.IsSome ? AccessRole.Slider : AccessRole.Handle,
                    Value = track.Map<AccessValue>(axis => new AccessValue.Ranged(axis.Axis, axis.Along.Of(grip.At))).IfNone(() => new AccessValue.Point(plane, grip.At)),
                    Orientation = track.Map(static axis => axis.Along),
                }),
            };

        // --- [GESTURES]

        internal override Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => from current in Value.Value
               from frame in Framed(aim)
               from tracking in gesture switch {
                   Gesture.Press press => Pressing(current, press, aim, frame),
                   Gesture.Scroll or Gesture.Rotate => Moving(current, aim, frame),
                   Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
               }
               from reply in tracking.Began(gesture)
               select reply;

        internal override Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => from current in Value.Value
               from frame in Framed(aim)
               from reply in gesture switch {
                   Gesture.Scroll scroll => Moving(current, aim, frame).Bind(tracking => tracking.Stepped(scroll)),
                   Gesture.Perform perform => Commanded(current, perform, aim, frame),
                   Gesture.Press or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing => None,
               }
               select reply;

        internal override HashSet<Seq<Key>> Offered(LayoutNode owner)
            => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == Some(s_layer)).Map(static layer => layer.Children.Map(static grip => grip.Path)).IfNone([])));

        internal override Option<Seq<Key>> Led(LayoutNode layout) => Selected.Lead.Map(lead => layout.Path.Add(s_layer).Add(lead));

        private Option<Reply> Commanded(T current, Gesture.Perform perform, HitTarget aim, PlotFrame frame)
            => perform.Act.SwitchPartially(
                (Drag: this, Current: current, Aim: aim, Frame: frame, perform.Modifiers),
                @default: static (held, act) => act.Toward.Bind(toward =>
                    toward.Granularity == Granularity.Step && held.Frame.Plane.Dimensions is [var only] && only.Along == toward.Along
                        ? held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, toward.Sign * held.Frame.Sign(toward.Along))
                        : held.Drag.Nudged(held.Current, held.Aim, held.Modifiers, grip => toward.Granularity.Distance(Extent(held.Aim, grip.Key), held.Aim.Owner.Layout.Styled(StyleRole.Grid)[StyleLength.Spacing]).Match(
                            Some: stride => held.Frame.Stepped(grip.At, toward.Along, toward.Sign * held.Frame.Sign(toward.Along), stride),
                            None: () => held.Frame.Ended(grip.At, toward.Along, toward.Sign)))),
                increment: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, 1),
                decrement: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, -1),
                reset: static held => held.Drag.Stepped(held.Current, start => held.Drag.Value.Default.Map(rest => start with { Value = rest })),
                delete: static held => held.Drag.Stepped(held.Current, start => held.Drag.Grips.Removed(start.Value, held.Drag.Removable(held.Current, held.Aim)).Map(changed => Rebuilt(start, changed))),
                selectAll: static held => held.Drag.Chosen.Filter(static chosen => chosen.Settable)
                    .Bind(_ => held.Drag.Stepped(held.Current, start => Some(start with { Selection = start.Selection.All(held.Drag.Grips.Read(start.Value).Map(static grip => grip.Key)) }))));

        // --- [TRACKING]

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)> Tracking((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) origin, CursorShape cursor)
            => new(origin,
                Seq(Receiver<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)>.Of(static held => held.Value, Value.Edited, origin))
                + Chosen.Filter(static chosen => chosen.Settable).Map(chosen => Receiver<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)>.Of(static held => held.Selection, chosen.Edited, origin)).ToSeq(),
                cursor) {
                Detent = static held => held.Detent,
                Preview = static held => held.Outline,
            };

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Origin(T current) => (current, Selected, None, None);

        private Option<Reply> Stepped(T current, Func<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline), Option<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)>> next)
            => Tracking(Origin(current), CursorShape.Default).Stepped(next);

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)> Pressed(T current, CursorShape cursor, Func<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline), Gesture.Press, (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)> step)
            => Tracking(Origin(current), cursor) with { Step = (start, gesture) => gesture is Gesture.Press press ? Some(step(start, press)) : None };

        private Option<Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)>> Pressing(T current, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => HitKey(aim).Match(
                Some: key => (from rest in Value.Default.Filter(_ => press.Clicks >= 2)
                              from grip in Grips.Read(rest).Find(grip => grip.Key == key)
                              select Pressed(current, DragCursor(frame), (start, _) => Moved(start, [grip], press.Modifiers)))
                    || Some(Dragging(DragCursor(frame), current, current, key, aim, frame)),
                None: () => Value.Default.Filter(_ => press.Clicks >= 2).Map(rest => Pressed(current, Ground.IfNone(DragCursor(frame)), (start, _) => start with { Value = rest }))
                    || Marquee.Filter(_ => Chosen.Exists(static chosen => chosen.Settable)).Map(marquee => Enclosing(current, marquee, frame))
                    || (from target in frame.At(press.From)
                        from placed in Grips.Placed(current, target, Nearest(Grips.Read(current), target, frame))
                        select Dragging(Ground.IfNone(DragCursor(frame)), current, placed.Value, placed.Key, aim, frame)));

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)> Enclosing(T current, Marquee marquee, PlotFrame frame)
            => Pressed(current, CursorShape.Crosshair, (start, press) => start with {
                Selection = marquee.Enclosed(start.Selection, Grips.Read(current).Map(static grip => grip.Key), press, Tiles(Grips.Read(current), frame)),
                Outline = marquee.Outlined(frame, press),
            });

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)> Dragging(CursorShape cursor, T current, T grasped, Key key, HitTarget aim, PlotFrame frame)
            => Pressed(current, cursor, (origin, press) => Grasping(
                (Spread(grasped, key, press, aim).IfNone(grasped), origin.Selection.Pressed(Grips.Read(grasped).Map(static grip => grip.Key), key, press.Modifiers, press.Clicked), None, None),
                press, key, aim, frame));

        private Option<T> Spread(T grasped, Key key, Gesture.Press press, HitTarget aim)
            => press.Scrolled.Y is 0f ? None : Grips.Spread(grasped, key, press.Scrolled.Y / Extent(aim, key));

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Grasping((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Gesture.Press press, Key key, HitTarget aim, PlotFrame frame)
            => press.Dragged.IsSome ? Dragged(start, press, key, Grips.Read(start.Value), aim, frame) : start;

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Dragged((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Gesture.Press press, Key key, Seq<Grip> read, HitTarget aim, PlotFrame frame) {
            Vector2 travel = (press.Modifiers.HasFlag(KeyModifiers.Option) ? Fine.Map(static fine => (float)fine).IfNone((float)Gear.Fine.Factor) : 1f) * Gearing
                .Map(gearing => frame.Plane.Dimensions.Fold(Vector2.Zero, (moved, free) => free.Along.With(moved, free.Along.Of((Vector2)(press.At - press.From)) * gearing * frame.Sign(free.Along))))
                .IfNone(() => frame.Delta(press.From, press.At).IfNone(Vector2.Zero));
            return Targeted(start, press, key, read.Filter(grip => start.Selection.Holds(key) ? start.Selection.Holds(grip.Key) : grip.Key == key).Map(grip => grip with { At = Snapped(frame.Plane.Constrained(grip.At + travel), press, aim, frame) }),
                read.Filter(grip => start.Selection.Holds(key) ? !start.Selection.Holds(grip.Key) : grip.Key != key), aim, frame);
        }

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Targeted((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Gesture.Press press, Key key, Seq<Grip> targets, Seq<Grip> still, HitTarget aim, PlotFrame frame)
            => (Grips.DraggedOut && !SKRect.Inflate(frame.Box, Style(aim, key)[StyleLength.Reach], Style(aim, key)[StyleLength.Reach]).Contains(press.At) ? Grips.Removed(start.Value, [key]) : None)
                .Map(changed => Rebuilt(start, changed))
                .IfNone(() => Detented(start, press, targets, press.Modifiers.HasFlag(KeyModifiers.Option) || targets is not [var only]
                    ? None
                    : Snap(only.At, (Value.Default.Map(Grips.Read).IfNone([]) + still).Map(static grip => grip.At), Style(aim, key)[StyleLength.Reach], frame)));

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Detented((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Gesture.Press press, Seq<Grip> targets, Option<Vector2> detent)
            => Moved(start, detent.Map(to => targets.Map(target => target with { At = to })).IfNone(targets), press.Modifiers) with { Detent = detent };

        private static Option<Vector2> Snap(Vector2 at, Seq<Vector2> detents, float reach, PlotFrame frame) => frame.Nearest(at, detents, reach).Bind(index => detents.At(index));

        private Vector2 Snapped(Vector2 at, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => press.Modifiers.HasFlag(KeyModifiers.Shift) == Snaps
                ? at
                : frame.Plane.Dimensions.Fold(at, (held, free) => frame.Stepped(held, free.Along, 0, aim.Owner.Layout.Styled(StyleRole.Grid)[StyleLength.Spacing]));

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Moved((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Seq<Grip> targets, KeyModifiers modifiers)
            => Rebuilt(start, Grips.Moved(start.Value, targets, modifiers));

        private Option<Tracking<(T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline)>> Moving(T current, HitTarget aim, PlotFrame frame)
            => from grip in Aimed(current, aim)
               where !aim.Owner.Path.Init.Inits.Exists(prefix => aim.Tree.Index.Find(prefix).Exists(static node => node.View.Behavior.Part.Exists(static part => part is Navigate)))
               select Tracking(Origin(current), DragCursor(frame)) with {
                   Step = (start, gesture) => gesture switch {
                       Gesture.Scroll scroll => Some(Scrolled(start, grip, scroll, frame, Extent(aim, grip.Key))),
                       Gesture.Rotate rotate => frame.Plane.Rotated(grip.At, rotate.Rotation).Map(to => Moved(start, [grip with { At = to }], rotate.Modifiers)),
                       Gesture.Press or Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
                   },
               };

        private (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Scrolled((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, Grip grip, Gesture.Scroll scroll, PlotFrame frame, float notch)
            => frame.Plane.Dimensions
                .Map(free => (free.Along, Count: (int)short.CreateSaturating((frame.Plane.Dimensions.Count > 1 ? free.Along : scroll.Along).Of(scroll.DeviceDelta) / notch)))
                .Filter(static step => step.Count is not 0) switch {
                    { IsEmpty: true } => start,
                    var steps => Moved(start, [grip with { At = steps.Fold(grip.At, (moved, step) => frame.Stepped(moved, step.Along, step.Count, notch)) }], scroll.Modifiers),
                };

        private Option<Reply> Nudged(T current, HitTarget aim, KeyModifiers modifiers, Func<Grip, Vector2> move)
            => Aimed(current, aim).Bind(grip => Stepped(current, start => Some(Moved(start, [grip with { At = move(grip) }], modifiers))));

        private Option<Reply> Incrementing(T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers, int sign)
            => Aimed(current, aim).Bind(grip => Stepped(current, start => Grips.Incremented(start.Value, grip.Key, sign).Map(value => start with { Value = value })))
                || Nudged(current, aim, modifiers, grip => frame.Stepped(grip.At, PhysicalAxis.Horizontal, sign, Extent(aim, grip.Key)));

        // --- [READS]

        private static (T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) Rebuilt((T Value, Selection Selection, Option<Vector2> Detent, Option<Figure> Outline) start, (T Value, HashMap<Key, Option<Key>> Renames) changed)
            => (changed.Value, start.Selection.Renamed(changed.Renames), start.Detent, start.Outline);

        private Seq<Key> Removable(T current, HitTarget aim)
            => Grips.Read(current).Map(static grip => grip.Key).Filter(Selected.Holds) switch {
                { IsEmpty: true } => Aimed(current, aim).Map(static grip => grip.Key).ToSeq(),
                var chosen => chosen,
            };

        private static Seq<Key> Layer(HitTarget aim) => aim.Owner.Layout.Path.Add(s_layer);

        private static RoleStyle Style(HitTarget aim, Key key)
            => aim.Tree.Index.Find(Layer(aim).Add(key)).Map(static node => node.Style).IfNone(() => aim.Owner.Layout.Styled(StyleRole.Handle));

        private static float Extent(HitTarget aim, Key key) => Style(aim, key)[StyleLength.Extent];

        private static Option<PlotFrame> Framed(HitTarget aim) => aim.Tree.Index.Find(Layer(aim)).Bind(plot => plot.Plotted(aim.Owner.Bounds.Location + plot.Frame.Location));

        private static Option<Key> HitKey(HitTarget aim) => aim.Hit.StartsWith(Layer(aim)) ? aim.Hit.At(Layer(aim).Count) : None;

        private static CursorShape DragCursor(PlotFrame frame) => frame.Plane is PlotPlane.Track track ? CursorShape.Resizing(track.Along) : CursorShape.Move;

        private static Seq<(Key Key, SKRect Frame)> Tiles(Seq<Grip> read, PlotFrame frame)
            => toSeq(read.Zip(frame.Points(read.Map(static grip => grip.At)), static (grip, at) => (grip.Key, SKRect.Create(at, SKSize.Empty)))).Strict();

        private Option<Grip> Aimed(T current, HitTarget aim) => Picked(Grips.Read(current), aim);

        private Option<Grip> Picked(Seq<Grip> read, HitTarget aim)
            => (HitKey(aim) || Selected.Lead || (read is [var only] ? Some(only.Key) : None)).Bind(key => read.Find(grip => grip.Key == key));

        private static Option<Key> Nearest(Seq<Grip> read, Vector2 target, PlotFrame frame)
            => frame.Nearest(target, read.Map(static grip => grip.At), float.PositiveInfinity).Bind(index => read.At(index)).Map(static grip => grip.Key);
    }

    public sealed record Navigate(Bound<PlotPlane> Plane) : Part {
        public HashSet<PhysicalAxis> Free { get; init; } = toHashSet(PhysicalAxis.Items);
        public Option<PlotPlane> Bounds { get; init; }
        public bool Boxed { get; init; }
        public (float Least, float Most) Magnification { get; init; } = (0f, float.PositiveInfinity);
        public Option<Vector2> Natural { get; init; }
        public Factor Notch { get; init; } = new(1.2f);

        // --- [DRAWING]

        public View Zooms
            => new View.Flex(PhysicalAxis.Horizontal, Seq<(StyleRole Glyph, Option<Part> Part)>(
                    (StyleRole.Add, Some(Stepped(-1))),
                    (StyleRole.Subtract, Some(Stepped(1))),
                    (StyleRole.Revert, Plane.Default.Filter(rest => Plane.Value != Some(rest)).Map(rest => (Part)new Press(_ => Plane.Write(EditPhase.Commit, rest)))))
                .Map(static zoom => (View)new View.Layers(new View.Layers { Style = new(zoom.Glyph) }) {
                    Style = new(StyleRole.Button) { States = zoom.Part.IsSome ? [StyleState.Borderless] : [StyleState.Borderless, StyleState.Disabled] },
                    Behavior = Behavior.None with { Part = zoom.Part },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                })) {
                Style = new(StyleRole.Hud),
            };

        public View Overview(params Seq<View> content)
            => (Plane.Default || Plane.Value).Match(
                Some: rest => (View)new View.Plotted(rest, content.Add(new Brush(Plane).Drawn(rest)).Map(node => new Pinned(rest.Center, node))) {
                    Style = new(StyleRole.Well),
                    BoxSizing = BoxSizing.Content with { Aspect = rest.Proportion },
                },
                None: static () => new View.Layers());

        public Part Stepped(int notches)
            => new Press(_ => Plane.Value.Bind(view => Zoomed(view, view.Center, MathF.Pow((float)Notch, notches))).Map(plane => Plane.Write(EditPhase.Commit, plane)).IfNone(unitIO));

        // --- [GESTURES]

        internal Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => (gesture switch {
                Gesture.Press { Clicks: >= 2 } => aim.Frame.Map(frame => Tracking(frame, (start, next) => next is Gesture.Press ? Cycled(frame, start) : None)),
                Gesture.Press when Boxed => aim.Frame.Map(Boxing),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => aim.Frame.Map(frame => Panning(frame, Extent(aim))),
            }).Bind(tracking => tracking.Began(gesture));

        internal Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => from frame in aim.Frame
               from move in gesture switch {
                   Gesture.Scroll wheel => Wheeled(frame, wheel, Extent(aim), notch: true),
                   Gesture.Perform perform => Commanded(perform, frame, new SKPoint(aim.Owner.Bounds.MidX, aim.Owner.Bounds.MidY), Extent(aim)),
                   Gesture.Press or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing => None,
               }
               from reply in Tracking(frame, (start, _) => move(start)).Stepped(gesture)
               select reply;

        private Option<Func<PlotPlane, Option<PlotPlane>>> Commanded(Gesture.Perform perform, PlotFrame frame, SKPoint center, float extent)
            => perform.Act.SwitchPartially(
                (Navigate: this, Frame: frame, Center: center, Extent: extent, Fine: perform.Modifiers.HasFlag(KeyModifiers.Option) ? (float)Gear.Fine.Factor : 1f),
                @default: static (held, act) => act.Toward.Map<Func<PlotPlane, Option<PlotPlane>>>(toward => start => toward.Granularity.Distance(held.Extent, held.Frame.Pixels(toward.Along)).Match(
                    Some: distance => held.Navigate.Panned(held.Frame, start, held.Center + (SKPoint)(toward.Along.With(Vector2.Zero, toward.Sign) * distance), held.Center),
                    None: () => from bound in held.Navigate.Bounds.Bind(bounds => bounds.Dimension(toward.Along))
                                from axis in start.Dimension(toward.Along)
                                where held.Navigate.Free.Contains(toward.Along)
                                from plane in start.Shifted(toward.Along.With(Vector2.Zero, toward.Sign * held.Frame.Sign(toward.Along) > 0 ? bound.Domain.High - axis.Domain.High : bound.Domain.Low - axis.Domain.Low))
                                select plane)),
                increment: static held => Some(held.Navigate.Notched(held.Frame, held.Center, -held.Fine)),
                decrement: static held => Some(held.Navigate.Notched(held.Frame, held.Center, held.Fine)),
                reset: static held => Some<Func<PlotPlane, Option<PlotPlane>>>(start => held.Navigate.Cycled(held.Frame, start)));

        // --- [TRACKING]

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Tracking(PlotFrame frame, Func<PlotPlane, Gesture, Option<PlotPlane>> step)
            => new((frame.Plane, None), [Receiver<(PlotPlane Plane, Option<Figure.Region> Box)>.Of(static view => view.Plane, Plane.Edited, (frame.Plane, None))], CursorShape.Grab) {
                Step = (start, gesture) => step(start.Plane, gesture).Bind(plane => Bounded(frame, plane)).Map(static plane => (plane, Option<Figure.Region>.None)),
            };

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Boxing(PlotFrame frame)
            => Tracking(frame, static (_, _) => None) with {
                Cursor = CursorShape.Crosshair,
                Step = (start, gesture) => gesture is Gesture.Press press
                    ? Some(start with { Box = press.Enclosed(frame).Map(box => box with { First = box.First.Filter(_ => Free.Contains(PhysicalAxis.Horizontal)), Second = box.Second.Filter(_ => Free.Contains(PhysicalAxis.Vertical)) }) })
                    : None,
                Released = view => view.Box.Bind(box => Fitted(frame, view.Plane, box)).Map(static plane => (plane, Option<Figure.Region>.None)).IfNone(view),
                Preview = static view => view.Box.Map(static box => (Figure)box),
            };

        private Tracking<(PlotPlane Plane, Option<Figure.Region> Box)> Panning(PlotFrame frame, float extent)
            => Tracking(frame, (start, gesture) => gesture switch {
                Gesture.Press press => Panned(frame, start, press.From, press.At),
                Gesture.Scroll slid => Wheeled(frame, slid, extent, notch: false).Bind(move => move(start)),
                Gesture.Magnify pinched => frame.At(pinched.About).Bind(about => Zoomed(start, about, 1f / (1f + pinched.Magnification))),
                Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
            });

        // --- [MOVES]

        private Option<Func<PlotPlane, Option<PlotPlane>>> Wheeled(PlotFrame frame, Gesture.Scroll scroll, float extent, bool notch)
            => (Zooms: scroll.Modifiers.HasFlag(KeyModifiers.Primary) || (notch && scroll.Along == PhysicalAxis.Vertical && Free.Contains(scroll.Along)), Pans: Free.Contains(scroll.Along)) switch {
                (true, _) => Some(Notched(frame, scroll.At, -scroll.Along.Of(scroll.DeviceDelta) / extent)),
                (false, true) => Some<Func<PlotPlane, Option<PlotPlane>>>(start => Panned(frame, start, scroll.At, scroll.At + (SKPoint)scroll.Delta)),
                (false, false) => None,
            };

        private Option<PlotPlane> Panned(PlotFrame frame, PlotPlane start, SKPoint from, SKPoint to)
            => frame.Delta(from, to).Bind(travel => start.Shifted(-Free.Fold(Vector2.Zero, (held, along) => along.With(held, along.Of(travel)))));

        private Option<PlotPlane> Zoomed(PlotPlane start, Vector2 about, float factor)
            => from rooms in start.Dimensions.Filter(free => Free.Contains(free.Along)).Traverse(free => Room(start, free)).As()
               let least = rooms.Map(static room => room.Least).Max(0f)
               let most = rooms.Map(static room => room.Most).Min(float.PositiveInfinity)
               where least <= most
               let held = float.Clamp(factor, least, most)
               from plane in held.CompareTo(1f) is 0 ? Some(start) : start.Scaled(about, about, Free.Fold(Vector2.One, (factors, along) => along.With(factors, held)))
               select plane;

        private Func<PlotPlane, Option<PlotPlane>> Notched(PlotFrame frame, SKPoint about, float notches)
            => start => frame.At(about).Bind(at => Zoomed(start, at, MathF.Pow((float)Notch, notches)));

        private Option<PlotPlane> Fitted(PlotFrame frame, PlotPlane start, Figure.Region box)
            => Framed(frame, start, start.Dimensions.Map(free => (Free: free, Target: free.Along.Map(horizontal: box.First, vertical: box.Second).IfNone(free.Axis.Domain))).Strict());

        private Option<PlotPlane> Framed(PlotFrame frame, PlotPlane start, Seq<(PlaneAxis Free, AxisRange Target)> targets)
            => from centered in start.Shifted(targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid - target.Free.Axis.Domain.Mid)))
               from zoomed in Zoomed(centered, targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid)), targets.Map(static target => MathF.Abs(target.Target.Span / target.Free.Axis.Domain.Span)).Max(0f))
               from plane in Bounded(frame, zoomed)
               select plane;

        private Option<PlotPlane> Cycled(PlotFrame frame, PlotPlane start)
            => start != Rest(start)
                ? Some(Rest(start))
                : from natural in Natural
                  from factors in start.Dimensions.Filter(free => Free.Contains(free.Along))
                      .Traverse(free => Room(start, free).Map(room => (free.Along, Factor: float.Clamp(frame.Pixels(free.Along) * free.Along.Of(natural) / MathF.Abs(free.Axis.Domain.Span), room.Least, room.Most)))).As()
                  from plane in start.Scaled(start.Center, start.Center, factors.Fold(Vector2.One, static (held, factor) => factor.Along.With(held, factor.Factor)))
                  select plane;

        private Option<PlotPlane> Bounded(PlotFrame frame, PlotPlane plane)
            => Bounds.Map(bounds => plane.Dimensions.Fold(Vector2.Zero, (delta, held) => bounds.Dimension(held.Along).Map(bound => held.Along.With(delta, float.Max(bound.Domain.Low - held.Axis.Domain.Low, 0f) + float.Min(bound.Domain.High - held.Axis.Domain.High, 0f))).IfNone(delta)))
                .Filter(static excess => excess != Vector2.Zero)
                .Match(Some: plane.Shifted, None: () => Some(plane))
                .Filter(held => (frame with { Plane = held }).Resolves);

        // --- [READS]

        private PlotPlane Rest(PlotPlane current) => Plane.Default.IfNone(current);

        private static float Extent(HitTarget aim) => aim.Owner.Layout.Styled(StyleRole.Handle)[StyleLength.Extent];

        private Option<(float Least, float Most)> Room(PlotPlane start, PlaneAxis held)
            => from rest in Rest(start).Dimension(held.Along)
               let span = MathF.Abs(held.Axis.Domain.Span)
               let ratio = span / MathF.Abs(rest.Domain.Span)
               let least = Magnification.Least / ratio
               let most = float.Min(Magnification.Most / ratio, Bounds.Bind(bounds => bounds.Dimension(held.Along)).Map(bound => MathF.Abs(bound.Domain.Span) / span).IfNone(float.PositiveInfinity))
               where least <= most
               select (least, most);
    }

    public sealed record Trace(Func<Seq<StrokePoint>, EditPhase, IO<Unit>> Drawn) : Part {
        public bool Closed { get; init; }

        internal Option<Reply> Traced(Gesture.Press press, HitTarget aim)
            => aim.Frame.Bind(frame => new Tracking<Seq<StrokePoint>>([], [new(static (before, after) => before == after, edit => edit.Change([]).ToOption().Map(points => Drawn(points, edit.Phase)))], CursorShape.Crosshair) {
                Step = (_, next) => next is Gesture.Press traced ? Some(traced.Trail.Choose(point => frame.At(new SKPoint(point.At.X, point.At.Y)).Map(at => point with { At = at }))) : None,
                Released = points => Closed && points is [var first, _, _, ..] ? points.Add(first) : points,
            }.Began(press));
    }

    public sealed record Select(Bound<TextSelection> Selection) : Part {
        internal Option<Reply> Spanned(Gesture.Press press, HitTarget aim)
            => aim.Owner.Layout.TextNode.Bind(text => (Spanning(text) with {
                Step = (_, next) => next is Gesture.Press moved
                    ? Some(Ranged(text, press.Clicks, Caret(text, aim.Owner.Bounds.Location, press.From), Caret(text, aim.Owner.Bounds.Location, moved.At)))
                    : None,
            }).Began(press));

        internal Option<Reply> Whole(HitTarget aim) => aim.Owner.Layout.TextNode.Bind(text => Spanning(text).Stepped(_ => Some(Whole(text))));

        private Tracking<TextSelection> Spanning(LayoutNode.Text text) => Spanning(Selection.Value.IfNone(() => new TextSelection(text.Written.Content, 0, 0)));

        private Tracking<TextSelection> Spanning(TextSelection start) => new(start, [Receiver<TextSelection>.Of(static held => held, Selection.Edited, start)], CursorShape.Text);

        private static TextSelection Ranged(LayoutNode.Text text, int clicks, int anchor, int at)
            => clicks switch {
                <= 1 => new TextSelection(text.Written.Content, anchor, at),
                2 => Worded(text, toSeq(text.Typeset.Source.WordBoundaryIndicies).Map(text.Typeset.Source.CodePointToCharacterIndex), int.Min(anchor, at), int.Max(anchor, at)),
                _ => Whole(text),
            };

        private static TextSelection Worded(LayoutNode.Text text, Seq<int> stops, int low, int high)
            => new(text.Written.Content, stops.TakeWhile(stop => stop <= low).Last.IfNone(0), stops.Find(stop => stop > high).IfNone(text.Written.Content.Length));

        private static TextSelection Whole(LayoutNode.Text text) => new(text.Written.Content, 0, text.Written.Content.Length);

        private static int Caret(LayoutNode.Text text, SKPoint origin, SKPoint at)
            => text.Typeset.Source.CodePointToCharacterIndex(text.Typeset.HitTest(new SKPoint(at.X - origin.X - text.Origin.X, at.Y - origin.Y - text.Origin.Y)).ClosestCodePointIndex);
    }

    public sealed record Enter(Bound<string> Text, TextRules Rules) : Part {
        public Option<Bound<TextSelection>> Selection { get; init; }

        internal Reply Opened(HitTarget aim) => Session(aim, Current, [Text.Write(EditPhase.Begin, Current.Text)]);

        internal Option<Reply> Edited(Gesture gesture, HitTarget aim)
            => gesture switch {
                Gesture.Typed typed => Some(Written(aim, typed.Replaced.Map(range => new TextSelection(Current.Text, range.Start, range.End)).IfNone(Current).Inserted(typed.Text))),
                Gesture.Composing composing => Some(Session(aim, Current.Composed(composing.Marked, composing.Caret), [])),
                Gesture.Perform perform => perform.Act.SwitchPartially(
                    (Enter: this, Aim: aim),
                    @default: static (_, _) => Option<Reply>.None,
                    confirm: static held => held.Enter.Rules.Lines > 1
                        ? Some(held.Enter.Written(held.Aim, held.Enter.Current.Inserted("\n")))
                        : Some(new Reply([held.Enter.Text.Write(EditPhase.Commit, held.Enter.Current.Text)], None)),
                    cancel: static held => Some(new Reply([held.Enter.Text.Write(EditPhase.Cancel, held.Enter.Current.Text)], None)),
                    selectAll: static held => Some(held.Enter.Session(held.Aim, held.Enter.Current with { Anchor = 0, Focus = held.Enter.Current.Text.Length }, []))),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate => None,
            };

        private TextSelection Current
            => Selection.Bind(static selection => selection.Value).Filter(selection => Text.Value == Some(selection.Text))
                .IfNone(() => Text.Value.Map(static text => new TextSelection(text, text.Length, text.Length)).IfNone(() => new TextSelection("", 0, 0)));

        private Reply Written(HitTarget aim, TextSelection next)
            => Rules.Length.Exists(most => next.Text.Length > most) ? Session(aim, Current, []) : Session(aim, next, [Text.Write(EditPhase.Preview, next.Text)]);

        private Reply Session(HitTarget aim, TextSelection selection, Seq<IO<Unit>> effects)
            => new(effects + Selection.Map(bound => bound.Write(EditPhase.Preview, selection)).ToSeq(),
                Some(new Track(_ => Session(aim, selection, []), static _ => [], () => [Text.Write(EditPhase.Commit, selection.Text)]) {
                    Cursor = CursorShape.Text,
                    Entering = new TextSession(aim.Tree.Pane, new Key.Path(aim.Owner.Path), selection, Rules) {
                        Bounds = (start, end) => aim.Owner.Layout.TextNode
                            .Map(text => Placed(SKRect.Union(text.Typeset.Caret(start), text.Typeset.Caret(end)), aim.Owner.Bounds.Location + text.Origin)).IfNone(aim.Owner.Bounds),
                    },
                }));

        private static SKRect Placed(SKRect span, SKPoint origin) => SKRect.Create(origin.X + span.Left, origin.Y + span.Top, span.Width, span.Height);
    }

    public sealed record Chord(Bound<Shortcut> Value) : Part {
        internal Option<Reply> Recorded(Gesture gesture)
            => gesture switch {
                Gesture.Perform perform when perform.Act == Act.Cancel => Some(new Reply(Dropped, None)),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
            };

        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded)
            => Recording(recorded.Map(held => Appended(held, stroke)).IfNone(stroke));

        private Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        private (Shortcut.Pressed Chord, Reply Reply) Recording(Shortcut.Pressed chord)
            => (chord, new Reply([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(chord).Reply, _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped))));

        private static Shortcut.Pressed Appended(Shortcut.Pressed held, Shortcut.Pressed stroke)
            => held with { Then = held.Then.Map(next => Appended(next, stroke)).IfNone(stroke) };
    }

    public sealed record Browse(FileRules Rules, Option<string> Current, Func<string, IO<Unit>> Chosen) : Part;
}

public readonly record struct StrokePoint(Vector2 At, NodaTime.Duration Time) {
    public Option<Stylus> Stylus { get; init; }
}

internal sealed record Tracking<TState>(TState Start, Seq<Receiver<TState>> Receivers, CursorShape Cursor) where TState : notnull {

    // --- [STATE]

    internal Func<TState, Gesture, Option<TState>> Step { get; init; } = static (_, _) => None;
    internal Func<TState, TState> Released { get; init; } = static state => state;
    internal Func<TState, Option<Vector2>> Detent { get; init; } = static _ => None;
    internal Func<TState, Option<Figure>> Preview { get; init; } = static _ => None;
    internal Func<TState, Option<IO<Transfer>>> Lifted { get; init; } = static _ => None;

    private TState Last { get; init; } = Start;
    private bool Dragging { get; init; }
    private Seq<(Receiver<TState> Receiver, bool Opened)> Held { get; init; } = Receivers.Map(static receiver => (receiver, false)).Strict();

    // --- [STEPS]

    internal Option<Reply> Began(Gesture first) => Step(Start, first).Map(state => Continued(state, Drags(first)));

    internal Option<Reply> Stepped(Gesture gesture) => Stepped(start => Step(start, gesture));

    internal Option<Reply> Stepped(Func<TState, Option<TState>> next)
        => next(Start).Map(state => new Reply(Receivers.Filter(receiver => !receiver.Same(Start, state)).Choose(receiver => receiver.Emit(Edit.To(EditPhase.Commit, state))), None));

    private Reply Continued(TState state, bool dragging)
        => Advanced(Held.Map(held => Opened(held, held.Receiver.Same(Last, state) ? None : held.Receiver.Emit(Edit.To(held.Opened ? EditPhase.Preview : EditPhase.Begin, state)))).Strict(), state, dragging);

    private Reply Advanced(Seq<(Receiver<TState> Receiver, bool Opened, Option<IO<Unit>> Effect)> moved, TState state, bool dragging)
        => new(moved.Choose(static held => held.Effect), Some((this with { Last = state, Dragging = dragging, Held = moved.Map(static held => (held.Receiver, held.Opened)).Strict() }).Track));

    private static (Receiver<TState> Receiver, bool Opened, Option<IO<Unit>> Effect) Opened((Receiver<TState> Receiver, bool Opened) held, Option<IO<Unit>> effect)
        => (held.Receiver, held.Opened || effect.IsSome, effect);

    private Track Track
        => new(gesture => Step(Start, gesture).Match(Some: state => Continued(state, Drags(gesture)), None: () => Continued(Last, Dragging)),
            gesture => Ended(Released(Step(Start, gesture).IfNone(Last))),
            () => Held.Filter(static held => held.Opened).Choose(held => held.Receiver.Emit(Edit.To(EditPhase.Cancel, Start)))) {
            Cursor = Dragging && Cursor == CursorShape.Grab ? CursorShape.Grabbing : Cursor,
            Detent = Detent(Last),
            Preview = Preview(Last),
            Lifted = Dragging ? Lifted(Last) : None,
        };

    private Seq<IO<Unit>> Ended(TState state)
        => Held.Choose(held => (Changed: !held.Receiver.Same(Start, state), held.Opened) switch {
            (true, _) => held.Receiver.Emit(Edit.To(EditPhase.Commit, state)),
            (false, true) => held.Receiver.Emit(Edit.To(EditPhase.Cancel, Start)),
            (false, false) => None,
        });

    private static bool Drags(Gesture gesture) => gesture is Gesture.Press { Dragged.IsSome: true };
}

internal sealed record Receiver<TState>(Func<TState, TState, bool> Same, Func<Edit<TState>, Option<IO<Unit>>> Emit) where TState : notnull {
    internal static Receiver<TState> Of<TOut>(Func<TState, TOut> project, Func<Edit<TOut>, IO<Unit>> edited, TState start) where TOut : notnull
        => new((before, after) => EqDefault<TOut>.Equals(project(before), project(after)),
            edit => edit.Change(start).ToOption().Map(state => edited(Edit.To(edit.Phase, project(state)))));
}
