using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser) {
    public Vector2 Tilt { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Tilt);
}

[SmartEnum]
public sealed partial class CursorShape {
    public static readonly CursorShape Default = new();
    public static readonly CursorShape Pointer = new();
    public static readonly CursorShape Text = new();
    public static readonly CursorShape Crosshair = new();
    public static readonly CursorShape Move = new();
    public static readonly CursorShape Grab = new();
    public static readonly CursorShape Grabbing = new();
    public static readonly CursorShape ColumnResize = new();
    public static readonly CursorShape RowResize = new();
    public static readonly CursorShape NotAllowed = new();

    public static CursorShape Resizing(PhysicalAxis along) => along.Map(horizontal: ColumnResize, vertical: RowResize);
}

internal sealed record Pointers {
    internal static Pointers Idle { get; } = new();

    internal Option<(Key Pane, SKPoint At)> Pointer { get; init; }
    internal Option<PointerCapture> Capture { get; init; }
    internal Option<Latch> Latch { get; init; }
    internal Seq<Seq<Key>> Hover { get; init; }
    internal Option<Nearest> Nearest { get; init; }
    internal HashMap<Seq<Key>, (float Distance, float Travelled, NodaTime.Duration Start, TimingCurve Curve)> Coasts { get; init; }
    internal Option<(Seq<Key> Owner, float Velocity, NodaTime.Duration At)> Flung { get; init; }
    internal Option<(Seq<Key> Node, View Content)> Help { get; init; }
    internal Option<Seq<Key>> HelpDismissed { get; init; }
    internal Option<(Seq<Key> Node, Error Reason)> Refusal { get; init; }
    internal CursorShape Cursor { get; init; } = CursorShape.Default;

    internal Option<Seq<Key>> Pressed => Capture.Map(static capture => capture.Hit);
    internal Option<PointerCapture.Tracking> Tracking => Capture.Bind(static capture => Optional(capture as PointerCapture.Tracking));
    internal Option<PointerCapture.Pane> Grip => Capture.Bind(static capture => Optional(capture as PointerCapture.Pane));
    internal Option<Track> ActiveTrack => Tracking.Map(static tracking => tracking.Track);

    // --- [TRANSITIONS]

    internal Pointers Pointed(Option<(Key Pane, SKPoint At)> pointer)
        => pointer == Pointer ? this : this with { Pointer = pointer, Latch = Latch.Filter(static latch => latch.Live) };

    internal (Pointers Next, Seq<IO<Unit>> Effects) Uncaptured
        => Capture.Map(capture => (Next: this with { Capture = None }, Effects: capture.Cancelled)).IfNone((Next: this, Effects: Seq<IO<Unit>>()));

    internal (Pointers Next, Seq<IO<Unit>> Effects) Unlatched
        => (this with { Latch = None, Flung = None, Coasts = [] }, Latch.Map(static latch => latch.Cancelled).IfNone([]));

    internal (Pointers Next, Seq<IO<Unit>> Effects) Pruned(HitMap map, Option<TextSession> entering) {
        Option<PointerCapture> captured = Capture.Filter(held => held.Owned(map, entering));
        Option<Latch> latched = Latch.Filter(held => held.Owned(map));
        return (this with {
            Capture = captured,
            Latch = latched,
            Flung = Flung.Filter(held => Scrolls(held.Owner)),
            Coasts = Coasts.IsEmpty ? Coasts : Coasts.Filter((owner, _) => Scrolls(owner)),
            Refusal = Refusal.Filter(held => held.Node.Head.Exists(pane => !map.Inert(pane)) && map.Node(held.Node).Exists(static node => node.Drop.IsSome)),
        },
            Capture.Filter(_ => captured.IsNone).Map(static held => held.Cancelled).IfNone([]) + Latch.Filter(_ => latched.IsNone).Map(static held => held.Cancelled).IfNone([]));

        bool Scrolls(Seq<Key> owner) => owner.Head.Exists(pane => !map.Inert(pane)) && map.ScrollerAt(owner).IsSome;
    }

    internal Pointers Flinging(Scroller scroller, float offset, NodaTime.Duration now)
        => this with {
            Flung = Some((scroller.Owner, Flung.Filter(held => held.Owner == scroller.Owner && held.At < now)
                .Map(held => offset / (float)(now - held.At).TotalSeconds).IfNone(0f), now)),
        };

    internal Pointers Coasting(HashMap<Key, PaneTree> trees, NodaTime.Duration now)
        => (from flung in Flung
            from tree in flung.Owner.Head.Bind(trees.Find)
            from layout in tree.Index.Find(flung.Owner)
            let curve = Tweens.Timed(layout).Throw
            from start in curve.At(NodaTime.Duration.Zero)
            from left in curve.At(now - flung.At)
            let distance = (float)(flung.Velocity * left.Rate / (start.Rate * start.Rate))
            where float.IsFinite(distance) && distance is not 0f
            select this with { Coasts = Coasts.AddOrUpdate(flung.Owner, (distance, 0f, now, curve)), Flung = None })
            .IfNone(() => this with { Flung = None });

    internal Pointers Stopped(Func<Seq<Key>, bool> scroll)
        => this with {
            Coasts = Coasts.Filter((owner, _) => !scroll(owner)),
            Flung = Flung.Filter(flung => !scroll(flung.Owner)),
            Latch = Latch.Filter(latch => latch is not Latch.Scroll { Owner: var owner } || !scroll(owner)),
        };

    internal Pointers Dismissed => this with { Help = None, Refusal = None };

    internal (Pointers Next, Dispatch Dispatch) Dropped(HitMap map, Key pane, InputEvent.Drop drop)
        => (drop.Phase == EditPhase.Cancel ? None : Accepted(map.Drops(pane, drop.At, None), drop.Transfer)).Match(
            Some: result => result.Answer.Match(
                Succ: effect => (this with { Refusal = None }, Dispatch.Empty with { Effects = drop.Phase == EditPhase.Commit ? [effect] : [], Taken = true }),
                Fail: error => (this with { Refusal = Some((result.Path, error)) }, Dispatch.Empty)),
            None: () => (this with { Refusal = None }, Dispatch.Empty));

    internal Pointers Hovering(StageLayout laid, StageLayout was, Pointers prior) {
        HitMap map = laid.Map;
        return was.Map.SameGeometry(map) && prior.Pointer == Pointer && prior.Capture == Capture ? this : this with {
            Hover = Pointer.Map(at => map.Hit(at.Pane, at.At).Filter(Accepted)).IfNone([]),
        };

        bool Accepted(Seq<Key> hit) => Pressed.Match(
            Some: pressing => hit == pressing || (Tracking.Exists(static tracking => tracking.Lifted.IsSome)
                && hit.Inits.Exists(prefix => map.Node(prefix).Exists(static layout => layout.Drop.IsSome))),
            None: () => Thumb(map, hit).IsSome || hit.Inits.Exists(prefix => map.InteractionAt(prefix).IsSome
                || map.Triggers.Exists(view => view.Anchor == prefix) || map.Node(prefix).Exists(static layout => layout.View.Hovers)));
    }

    internal Pointers Nearing(StageLayout laid, StageLayout was, Pointers prior, Option<Seq<Key>> focused) {
        HitMap map = laid.Map;
        Option<Nearest> retained = Nearest.Filter(near => near.Plot.Head.Exists(pane => !map.Inert(pane)) && map.Node(near.Plot).Exists(static layout => layout.View is View.Plotted));
        return this with {
            Nearest = (prior.Pointer == Pointer, was.Map.SameGeometry(map)) switch {
                (true, true) => retained.Filter(near => near.Position.IsSome || focused == Some(near.Plot)),
                _ => retained.Filter(near => prior.Pointer == Pointer && near.Position.IsNone && focused == Some(near.Plot))
                    || (from at in Pointer
                        from tree in map.Presented(at.Pane)
                        where !map.Inert(tree.Pane)
                        from near in tree.Pointing.Filter(layout => tree.Visible(layout.Path).Exists(shown => shown.Contains(at.At)))
                            .Choose(layout => map.Nearest(layout.Path, at.At)).Head
                        select near),
            },
        };
    }

    // --- [WATCHING]

    internal Seq<IO<Unit>> Watching(StageLayout laid, StageLayout was, Pointers prior) {
        return was.Map.SameGeometry(laid.Map) && prior.Hover == Hover && prior.Pointer == Pointer && prior.Nearest == Nearest ? [] : Ordered();

        Seq<IO<Unit>> Ordered() {
            Seq<HoverState> previous = prior.Observed(was.Map).Strict();
            Seq<HoverState> current = Observed(laid.Map).Strict();
            HashMap<Seq<Key>, HoverState> before = toHashMap(previous.Map(static state => (state.Layout.Path, state)));
            HashSet<Seq<Key>> remaining = toHashSet(current.Map(static state => state.Layout.Path));
            (Seq<HoverState> active, Seq<HoverState> inactive) = current.Partition(Active);
            return previous.Filter(state => !remaining.Contains(state.Layout.Path)).Bind(static state => Watched(state, None))
                + (inactive + toSeq(active.OrderBy(static state => state.Layout.Path.Count))).Bind(state => Watched(before.Find(state.Layout.Path), state));
        }

        static bool Active(HoverState state)
            => state.Near.IsSome || state.Hover.Exists(path => path.StartsWith(state.Layout.Path));
    }

    internal Seq<IO<Unit>> Leaving(StageLayout laid)
        => Observed(laid.Map).Bind(static state => Watched(state, None));

    private Seq<HoverState> Observed(HitMap map)
        => map.Panes.Choose(pane => map.Presented(pane.Tree.Pane)).Bind(tree => tree.Watching.Filter(static layout =>
                layout.View is View.Plotted { Hovered.IsSome: true } or View.Plotted { Pointed.IsSome: true }
                || layout.View.Behavior.Interaction.Exists(static part => part is Interaction.Choose { Hovered.IsSome: true } or Interaction.Choose { Viewed.IsSome: true }))
            .Map(layout => new HoverState(tree, layout, Hover, At(tree.Pane), Nearest)));

    private static Seq<IO<Unit>> Watched(Option<HoverState> before, Option<HoverState> after) {
        return Changed(static state => from tiles in ChoiceTiles.Of(state.Layout)
                                       from report in tiles.Choose.Hovered
                                       select (report, state.Hover.Choose(tiles.Under).Head.Map(static tile => tile.Key)))
            + (from state in after
               where !before.Exists(held => ReferenceEquals(held.Tree, state.Tree))
               from tiles in ChoiceTiles.Of(state.Layout)
               from report in tiles.Choose.Viewed
               let seen = tiles.Seen(state.Tree)
               where before.Bind(static held => ChoiceTiles.Of(held.Layout).Filter(static prior => prior.Choose.Viewed.IsSome).Map(prior => prior.Seen(held.Tree))) != Some(seen)
               select report(seen)).ToSeq()
            + Changed(static state => state.Layout.View.Case<View.Plotted>().Bind(static plot => plot.Hovered).Map(report => (report, state.Plotted)))
            + Changed(static state => state.Layout.View.Case<View.Plotted>().Bind(static plot => plot.Pointed).Map(report => (report, state.Near)));

        Seq<IO<Unit>> Changed<T>(Func<HoverState, Option<(Func<Option<T>, IO<Unit>> Report, Option<T> Value)>> read) where T : notnull {
            Option<(Func<Option<T>, IO<Unit>> Report, Option<T> Value)> prior = before.Bind(read);
            Option<(Func<Option<T>, IO<Unit>> Report, Option<T> Value)> next = after.Bind(read);
            Option<T> value = next.Bind(static held => held.Value);
            return value == prior.Bind(static held => held.Value) ? [] : (next || prior).Map(held => held.Report(value)).ToSeq();
        }
    }

    // --- [QUERIES]

    internal Option<Seq<Key>> Holding(HitMap map)
        => from tracking in Tracking
           where tracking.Rested || tracking.Press.Dragged.IsSome
           from owner in map.EnabledInteractionAt(tracking.Owner)
           where owner.Interaction.Edits
           select owner.Path.Inits.Rev().Choose(map.Node).Find(static layout => layout.View.StaysWhileHeld).Map(static layout => layout.Path).IfNone(owner.Path);

    internal Option<SKPoint> At(Key pane) => Pointer.Filter(held => held.Pane == pane).Map(static held => held.At);

    internal Option<(Seq<Key> Node, Error Reason)> Rejected(HitMap map)
        => Refusal || (from tracking in Tracking
                       from owner in map.InteractionAt(tracking.Owner)
                       from choose in Optional(owner.Interaction as Interaction.Choose)
                       from error in choose.Order.Bind(static order => order.Refused)
                       let target = new ChoiceTiles(choose, owner.Layout).Under(tracking.Hit)
                       select (Node: target.Map(static tile => tile.Layout.Path).IfNone(tracking.Hit), Reason: error));

    internal HashMap<Seq<Key>, View> Overlays(HitMap map)
        => toHashMap((from near in Nearest
                      from layout in map.Node(near.Plot)
                      from crosshair in layout.View.Case<View.Plotted>().Bind(static plotted => plotted.Crosshair)
                      select (near.Plot, crosshair(near))).ToSeq())
            .AddOrUpdateRange((from tracking in Tracking
                               from overlay in Previewed(map, tracking) || tracking.Track.Preview.Map(figure => Selected(map, tracking.Owner, figure))
                               select (tracking.Owner, overlay)).ToSeq());

    internal CursorShape Pointing(StageLayout laid)
        => Rejected(laid.Map).Match(
            Some: static _ => CursorShape.NotAllowed,
            None: () => Capture.Match(
                Some: static capture => capture switch {
                    PointerCapture.Tracking tracking => tracking.Track.Cursor,
                    PointerCapture.Handle => CursorShape.Default,
                    PointerCapture.Pane grip => grip.Cursor,
                },
                None: () => ((from at in Pointer
                              from held in laid.Movable(at.Pane)
                              where Edge(held.Frame, held.Tree, at.At).IsSome
                              select CursorShape.Resizing(PhysicalAxis.Horizontal))
                    || (from path in Hover.Head from at in Pointer select Prospective(laid.Map, path, at.At))).IfNone(CursorShape.Default)));

    internal static Option<Scroller> Thumb(HitMap map, Seq<Key> path) => map.ScrollerAt(path).Filter(scroller => scroller.Owner != path);

    internal static Option<UnitPoint> Edge(PaneFrame frame, PaneTree tree, SKPoint at) {
        float reach = tree.Content.Style[LengthProperty.Reach];
        return (at.X <= reach, at.X >= frame.Frame.Width - reach) switch {
            (true, _) => Some(UnitPoint.Leading),
            (false, true) => Some(UnitPoint.Trailing),
            (false, false) => None,
        };
    }

    internal static Option<View> Helped(StageLayout laid, Seq<Key> path)
        => from tree in path.Head.Bind(laid.Map.Presented)
           let above = path.Inits.Rev().Choose(tree.Index.Find).Strict()
           let shown = Seq(
               above.Choose(static layout => layout.View.Behavior.Help).Head
               || tree.Index.Find(path).Bind(static layout => layout.Preorder.Choose(static held =>
                   held.TextNode.Filter(static text => text.Typeset.Truncated).Map(static text => (View)new View.Text(text.Written.Content))).Head),
               above.Choose(static layout => layout.View.Accessibility.Shortcut).Head
                   .Map(shortcut => (View)new View.Text(shortcut.Spell(laid.Theme.Host.Modifiers, laid.Theme.Host.Format.Culture)) { Role = TypeRole.Note })).Somes()
           from view in shown switch {
               [] => None,
               [var only] => Some(only),
               _ => Some<View>(new View.Flex(PhysicalAxis.Vertical, shown)),
           }
           select view;

    internal static Option<View> Previewed(HitMap map, PointerCapture.Tracking tracking)
        => from preview in tracking.Lifted.Bind(static lifted => lifted.Source.Preview)
           from held in tracking.Owner.Head.Bind(map.Presented).Bind(tree => tree.At(tracking.Owner))
           from local in held.Place.Local(tracking.Press.At)
           from at in held.Place.Plotted(held.Layout).Match(Some: plot => plot.At(local), None: () => Some((Vector2)(local - held.Frame.Location)))
           select preview(at);

    internal static Option<(Seq<Key> Path, Fin<IO<Unit>> Answer)> Accepted(
        Seq<(Seq<Key> Target, Drop Drop, Option<Key> Child, DropPosition Position)> targets, DataTransfer transfer, Seq<Key> held = default) {
        Seq<(Seq<Key> Path, Fin<IO<Unit>> Answer)> replies = targets.Map(target =>
            (target.Target, target.Drop.Own.Bind(own => own(held, target.Position)).IfNone(() => target.Drop.Accepted(transfer, target.Child, target.Position))));
        return replies.Find(reply => !Unfit(reply.Answer, transfer)) || replies.Head;
    }

    internal static Option<IO<Unit>> Received(HitMap map, Key pane, SKPoint at, (Seq<Key> Keys, Lift Source) lifted, Seq<Key> source)
        => from aimed in Aimed(map, pane, at)
           let targets = map.Drops(aimed.Pane, aimed.At, source)
           where !targets.IsEmpty
           select lifted.Source.Payload(lifted.Keys).Bind(transfer => Accepted(targets, transfer, lifted.Keys)
               .Filter(result => !Unfit(result.Answer, transfer)).Map(static result => IO.lift(result.Answer).Bind(identity)).IfNone(unitIO));

    internal static Option<(Key Pane, SKPoint At)> Aimed(HitMap map, Key pane, SKPoint at)
        => from point in Staged(map, pane, at)
           from target in map.Panes.Find(held => !map.Inert(held.Tree.Pane) && map.PresentedFrame(held.Tree.Pane).IfNone(held.Frame).Frame.Contains(point))
           let shown = map.PresentedFrame(target.Tree.Pane).IfNone(target.Frame)
           select (target.Tree.Pane, point - shown.Frame.Location);

    internal static Option<SKPoint> Staged(HitMap map, Key pane, SKPoint at) => map.PresentedFrame(pane).Map(frame => frame.Frame.Location + at);

    private static bool Unfit(Fin<IO<Unit>> answer, DataTransfer transfer)
        => answer.Match(Succ: static _ => false, Fail: error => Drop.Unfit(error, transfer));

    private static View Selected(HitMap map, Seq<Key> owner, Figure figure) {
        View.Mark mark = new(figure) { Style = StyleRole.Selection };
        return owner.Head.Bind(map.Presented).Bind(tree => tree.At(owner)).Bind(static held => held.Place.Plotted(held.Layout)).Map<View>(_ => mark)
            .IfNone(() => new View.Plotted(PlotPlane.Cartesian.Unit, new Positioned(Vector2.Zero, mark)).Grown());
    }

    private static CursorShape Prospective(HitMap map, Seq<Key> path, SKPoint pointer)
        => (Thumb(map, path).IsSome, path.Inits.Rev().Choose(map.InteractionAt).Head.Exists(static owner => !owner.Enabled)) switch {
            (true, _) => CursorShape.Default,
            (false, true) => CursorShape.NotAllowed,
            (false, false) => map.Owners(path).Choose(owner => owner.Path.Head.Bind(map.Presented)
                .Bind(tree => new HitTarget(tree, owner, path).Cursor(pointer)))
                .Head
                .IfNone(CursorShape.Default),
        };
}
