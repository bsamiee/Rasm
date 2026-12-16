using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record PointerCapture {
    private PointerCapture(Seq<Key> owner, Seq<Key> hit) => (Owner, Hit) = (owner, hit);

    internal Seq<Key> Owner { get; }
    internal Seq<Key> Hit { get; }

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Part part => part.Released + part.Track.Cancelled(),
            Handle or Pane => [],
        };

    internal bool Owned(HitMap map, Seq<PaneFrame> frames)
        => this switch {
            Part part => map.EnabledPartAt(part.Owner).IsSome,
            Handle handle => map.ScrollerAt(handle.Owner).IsSome,
            Pane grip => grip.Owner.Head.Exists(pane => frames.Exists(frame => frame.Pane == pane)),
        };

    internal sealed record Part(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit) {
        internal bool Opened { get; init; }
        internal Seq<IO<Unit>> Released { get; init; }

        internal static Reply Began(Gesture.Press press, HitTarget aim, IO<Unit> activate)
            => new([], Some(new Track(_ => Began(press, aim, activate),
                gesture => gesture is Gesture.Press up && (up.At == press.From || up.Dragged.IsNone) && aim.Owner.Bounds.Contains(up.At) ? [activate] : [],
                static () => [])));

        internal static Option<IO<Unit>> Activation(Gesture.Press press, HitTarget aim)
            => press.Clicks is not 2 ? None : aim.Owner.Part switch {
                Parts.Part.Press button => button.Activated.Map(run => run(aim.Owner.Bounds)),
                Parts.Part.Choose choose => from run in choose.Activated
                                            from tile in choose.Tiles(aim.Owner.Layout).Find(tile => aim.Hit.StartsWith(tile.Layout.Path))
                                            select run(tile.Key),
                Parts.Part.Drag or Parts.Part.Navigate or Parts.Part.Trace or Parts.Part.Select or Parts.Part.Enter or Parts.Part.Chord or Parts.Part.Browse => None,
            };
    }

    internal sealed record Handle(Seq<Key> Owner, SKPoint From, float Start) : PointerCapture(Owner, Owner);

    internal sealed record Pane(Seq<Key> Owner, SKPoint From, PaneFrame Start, Option<UnitPoint> Edge) : PointerCapture(Owner, Owner) {
        internal SKRect Frame { get; init; } = Start.Frame;

        internal UnitPoint At => new(Share(Frame.Left - Start.Room.Left, Start.Room.Width - Frame.Width), Share(Frame.Top - Start.Room.Top, Start.Room.Height - Frame.Height));

        internal Option<float> Width => Edge.Map(_ => Frame.Width);

        internal CursorShape Cursor => Edge.Match(Some: static _ => CursorShape.Resizing(PhysicalAxis.Horizontal), None: static () => CursorShape.Move);

        internal Pane Dragged(SKPoint at, float least)
            => this with {
                Frame = Edge.Map(edge => (float)edge.X switch {
                    < 0.5f => new SKRect(float.Min(Start.Frame.Left + at.X - From.X, Start.Frame.Right - least), Start.Frame.Top, Start.Frame.Right, Start.Frame.Bottom),
                    _ => new SKRect(Start.Frame.Left, Start.Frame.Top, float.Max(Start.Frame.Right + at.X - From.X, Start.Frame.Left + least), Start.Frame.Bottom),
                })
                    .IfNone(() => SKRect.Create(Start.Frame.Location + (at - From), Start.Frame.Size)),
            };

        private static Fraction Share(float offset, float room)
            => room switch {
                > 0f => Fraction.Clamped(offset / room),
                _ => Fraction.MinValue,
            };
    }
}

internal closed record Latch {
    private Latch(Seq<Key> owner) => Owner = owner;

    internal Seq<Key> Owner { get; }

    internal bool Live
        => this switch {
            Part { Active.IsSome: var live } => live,
            Scroll { Active.IsSome: var live } => live,
        };

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Part { Active: var active } => active.Map(static live => live.Track.Cancelled()).IfNone([]),
            Scroll => [],
        };

    internal bool Owned(HitMap map)
        => this switch {
            Part part => map.EnabledPartAt(part.Owner).IsSome,
            Scroll scroll => map.ScrollerAt(scroll.Owner).IsSome,
        };

    internal Latch Rested
        => this switch {
            Part part => part with { Active = None },
            Scroll scroll => scroll with { Active = None },
        };

    internal sealed record Part(Seq<Key> Owner, Option<(Gesture Gesture, Track Track)> Active) : Latch(Owner);

    internal sealed record Scroll(Seq<Key> Owner, Option<Gesture.Scroll> Active) : Latch(Owner);
}

internal sealed record Pointers {

    // --- [STATE]

    internal static Pointers Idle { get; } = new();

    internal Option<(Key Pane, SKPoint At)> Pointer { get; init; }
    internal Option<PointerCapture> Capture { get; init; }
    internal Option<Latch> Latch { get; init; }
    internal Seq<Seq<Key>> Hover { get; init; }
    internal Option<Nearest> Nearest { get; init; }
    internal HashMap<Seq<Key>, (float From, float Distance, NodaTime.Duration Start, TimingCurve Curve)> Coasts { get; init; }
    internal Option<(Seq<Key> Owner, float Velocity, NodaTime.Duration At)> Flung { get; init; }
    internal Option<(Seq<Key> Node, View Content)> Help { get; init; }
    internal Option<(Seq<Key> Node, Error Reason)> Refusal { get; init; }
    internal CursorShape Cursor { get; init; } = CursorShape.Default;

    // --- [DERIVED]

    internal Option<Seq<Key>> Pressed => Capture.Map(static capture => capture.Hit);

    internal Option<PointerCapture.Part> Part
        => Capture.Bind(static capture => capture switch {
            PointerCapture.Part part => Some(part),
            PointerCapture.Handle or PointerCapture.Pane => Option<PointerCapture.Part>.None,
        });

    internal Option<PointerCapture.Pane> Grip
        => Capture.Bind(static capture => capture switch {
            PointerCapture.Pane grip => Some(grip),
            PointerCapture.Part or PointerCapture.Handle => Option<PointerCapture.Pane>.None,
        });

    internal Option<Track> ActiveTrack => Part.Map(static part => part.Track);

    internal Option<SKPoint> At(Key pane) => Pointer.Filter(held => held.Pane == pane).Map(static held => held.At);

    // --- [TRANSITIONS]

    internal Pointers Pointed(Option<(Key Pane, SKPoint At)> pointer)
        => this with {
            Pointer = pointer,
            Latch = (pointer == Pointer) switch {
                true => Latch,
                false => Latch.Filter(static latch => latch.Live),
            },
        };

    internal (Pointers Next, Seq<IO<Unit>> Effects) Uncaptured
        => Capture.Map(capture => (Next: this with { Capture = None }, Effects: capture.Cancelled)).IfNone((Next: this, Effects: Seq<IO<Unit>>()));

    internal (Pointers Next, Seq<IO<Unit>> Effects) Unlatched
        => Latch.Map(latch => (Next: this with { Latch = latch.Rested }, Effects: latch.Cancelled)).IfNone((Next: this, Effects: Seq<IO<Unit>>()));

    internal (Pointers Next, Seq<IO<Unit>> Effects) Pruned(HitMap map, Seq<PaneFrame> frames) {
        Option<PointerCapture> captured = Capture.Filter(held => held.Owned(map, frames));
        Option<Latch> latched = Latch.Filter(held => held.Owned(map));
        return (this with { Capture = captured, Latch = latched },
            Capture.Filter(_ => captured.IsNone).Map(static held => held.Cancelled).IfNone([]) + Latch.Filter(_ => latched.IsNone).Map(static held => held.Cancelled).IfNone([]));
    }

    internal Pointers Flinging(Scroller scroller, float offset, NodaTime.Duration now)
        => this with {
            Flung = Some((scroller.Owner, Flung.Filter(held => held.Owner == scroller.Owner && held.At < now).Map(held => offset / (float)(now - held.At).TotalSeconds).IfNone(0f), now)),
        };

    internal Pointers Coasting(HashMap<Key, PaneTree> trees, NodaTime.Duration now)
        => (from flung in Flung
            from tree in flung.Owner.Head.Bind(trees.Find)
            from scroller in tree.ScrollerAt(flung.Owner)
            from layout in tree.Index.Find(flung.Owner)
            let curve = Tweens.Timed(layout).Throw
            from start in curve.At(NodaTime.Duration.Zero)
            from left in curve.At(now - flung.At)
            let distance = (float)(flung.Velocity * left.Rate / (start.Rate * start.Rate))
            where float.IsFinite(distance) && distance is not 0f
            select this with { Coasts = Coasts.AddOrUpdate(flung.Owner, (scroller.Value, distance, now, curve)), Flung = None })
            .IfNone(() => this with { Flung = None });

    internal Pointers Dismissed => this with { Help = None, Refusal = None };

    internal Option<(Seq<Key> Node, Error Reason)> Rejected(HitMap map)
        => Refusal || (from part in Part
                       from owner in map.PartAt(part.Owner)
                       from choose in Optional(owner.Part as Part.Choose)
                       from error in choose.Order.Bind(static order => order.Refused)
                       let target = choose.Tiles(owner.Layout).Find(tile => part.Hit.StartsWith(tile.Layout.Path))
                       select (Node: target.Map(static tile => tile.Layout.Path).IfNone(part.Hit), Reason: error));

    internal (Pointers Next, Turn Turn) Dropped(HitMap map, Key pane, InputEvent.Drop drop)
        => (drop.Phase == EditPhase.Cancel ? None : Accepted(map.Drops(pane, drop.At, None), drop.Transfer)).Match(
            Some: result => result.Answer.Match(
                Succ: effect => (this with { Refusal = None }, Turn.Empty with { Effects = drop.Phase == EditPhase.Commit ? [effect] : [], Taken = true }),
                Fail: error => (this with { Refusal = Some((result.Path, error)) }, Turn.Empty)),
            None: () => (this with { Refusal = None }, Turn.Empty));

    internal Pointers Hovering(StageLayout laid, StageLayout was, Pointers prior) {
        HitMap map = laid.Map;
        Seq<OpenedView> triggered = Openings.Triggered(map);
        Seq<Seq<Key>> hover = Pointer.Map(at => map.Hit(at.Pane, at.At)).Map(hits => Pressed.Match(
            Some: pressing => hits.Filter(hit => hit == pressing || (ActiveTrack.Exists(static track => track.Lifted.IsSome)
                && hit.Inits.Exists(prefix => map.Node(prefix).Exists(static layout => layout.View.Behavior.Drop.IsSome)))),
            None: () => hits.Filter(hit => Thumb(map, hit).IsSome || hit.Inits.Exists(prefix => map.PartAt(prefix).IsSome || triggered.Exists(view => view.Anchor == prefix)
                || map.Node(prefix).Exists(static layout => layout.View.Hovers || layout.View.Behavior.Help.IsSome))))).IfNone([]);
        return (was.Trees == laid.Trees && prior.Pointer == Pointer && prior.Capture == Capture) switch {
            true => this,
            false => this with { Hover = hover, Help = Help.Filter(help => hover.Head == Some(help.Node)) },
        };
    }

    internal Pointers Nearing(StageLayout laid, StageLayout was, Pointers prior) {
        HitMap map = laid.Map;
        return this with {
            Nearest = (was.Trees == laid.Trees && prior.Pointer == Pointer) switch {
                true => Nearest.Filter(near => map.Node(near.Plot).Exists(static layout => layout.View is View.Plotted)),
                false => from at in Pointer
                         from tree in laid.Trees.Find(at.Pane)
                         where !map.Inert(tree.Pane)
                         from layout in tree.Pointing.Find(layout => tree.Visible(layout.Path).Exists(shown => shown.Contains(at.At)))
                         from near in map.Nearest(layout.Path, at.At)
                         select near,
            },
        };
    }

    internal Seq<IO<Unit>> Watching(StageLayout laid, StageLayout was, Pointers prior)
        => (was.Trees == laid.Trees && prior.Hover == Hover && prior.Pointer == Pointer && prior.Nearest == Nearest) switch {
            true => [],
            false => laid.Frames.Choose(frame => laid.Trees.Find(frame.Pane)).Bind(tree => tree.Watching.Bind(layout => Watched(
                from held in was.Trees.Find(tree.Pane)
                from before in held.Index.Find(layout.Path)
                select new HoverState(held, before, prior.Hover, prior.At(tree.Pane), prior.Nearest),
                new HoverState(tree, layout, Hover, At(tree.Pane), Nearest)))),
        };

    internal HashMap<Seq<Key>, View> Overlays(HitMap map)
        => toHashMap((from near in Nearest
                      from layout in map.Node(near.Plot)
                      from crosshair in layout.View.Case<View.Plotted>().Bind(static plotted => plotted.Crosshair)
                      select (near.Plot, crosshair(near))).ToSeq())
            .AddOrUpdateRange((from part in Part
                               from overlay in Previewed(map, part) | part.Track.Preview.Map(figure => Selected(map, part.Owner, figure))
                               select (part.Owner, overlay)).ToSeq());

    internal CursorShape Pointing(HitMap map, StageLayout laid, KeyModifiers modifiers)
        => Rejected(map).Match(
            Some: static _ => CursorShape.NotAllowed,
            None: () => Capture.Match(
                Some: static capture => capture switch {
                    PointerCapture.Part part => part.Track.Cursor,
                    PointerCapture.Handle => CursorShape.Default,
                    PointerCapture.Pane grip => grip.Cursor,
                },
                None: () => ((from at in Pointer
                              from held in laid.Movable(map, at.Pane)
                              where Edge(held.Frame, held.Tree, at.At).IsSome
                              select CursorShape.Resizing(PhysicalAxis.Horizontal))
                    | (from path in Hover.Head from at in Pointer select Prospective(map, path, at.At, modifiers))).IfNone(CursorShape.Default)));

    // --- [READS]

    internal static Option<Scroller> Thumb(HitMap map, Seq<Key> path) => map.ScrollerAt(path).Filter(scroller => scroller.Owner != path);

    internal static Option<UnitPoint> Edge(PaneFrame frame, PaneTree tree, SKPoint at) {
        float reach = tree.Layout.Style[StyleLength.Reach];
        return (at.X <= reach, at.X >= frame.Frame.Width - reach) switch {
            (true, _) => Some(UnitPoint.Leading),
            (false, true) => Some(UnitPoint.Trailing),
            (false, false) => None,
        };
    }

    internal static Option<View> Helped(HitMap map, Seq<Key> path)
        => from tree in map.Tree(path)
           let above = path.Inits.Rev().Choose(tree.Index.Find).Strict()
           let shown = Seq(
               above.Choose(static layout => layout.View.Behavior.Help).Head
               || tree.Index.Find(path).Bind(static layout => layout.Preorder.Choose(static held => held.TextNode.Filter(static text => text.Typeset.Truncated).Map(static text => (View)new View.Text(text.Written.Content))).Head),
               above.Choose(static layout => layout.View.Spoken.Shortcut).Head.Map(static shortcut => (View)new View.Text(shortcut.Spelled) { Role = TypeRole.Note })).Somes()
           from view in shown switch {
               [] => None,
               [var only] => Some(only),
               _ => Some<View>(new View.Flex(PhysicalAxis.Vertical, shown)),
           }
           select view;

    internal static Option<View> Previewed(HitMap map, PointerCapture.Part part)
        => from lifting in part.Track.Lifted
           from tree in map.Tree(part.Owner)
           from held in tree.At(part.Owner)
           from lift in held.Layout.View.Behavior.Lift
           from preview in lift.Preview
           from local in held.Place.Local(part.Press.At)
           from at in held.Place.Plotted(held.Layout).Match(Some: plot => plot.At(local), None: () => Some((Vector2)(local - held.Frame.Location)))
           select preview(at);

    internal static Option<(Seq<Key> Path, Fin<IO<Unit>> Answer)> Accepted(
        Seq<(Seq<Key> Target, Drop Drop, Option<Key> Child, Placement Placement)> targets, Transfer transfer) {
        Seq<(Seq<Key> Path, Fin<IO<Unit>> Answer)> replies = targets.Map(target =>
            (target.Target, target.Drop.Accepted(transfer, target.Child, target.Placement)));
        return replies.Find(reply => reply.Answer.Match(Succ: static _ => true,
            Fail: error => error is not { Count: 1, Head: Fault<UIReason> fault } || fault.Reason != Some(UIReason.Unfit) || !ReferenceEquals(fault.Subject, transfer))) || replies.Head;
    }

    internal static Option<IO<Unit>> Received(HitMap map, Key pane, SKPoint at, IO<Transfer> lifted, Option<Seq<Key>> source)
        => from aimed in Aimed(map, pane, at)
           let targets = map.Drops(aimed.Pane, aimed.At, source)
           where !targets.IsEmpty
           select lifted.Bind(transfer => Accepted(targets, transfer).Map(static result => IO.lift(result.Answer).Bind(identity)).IfNone(unitIO));

    internal static Option<(Key Pane, SKPoint At)> Aimed(HitMap map, Key pane, SKPoint at)
        => from point in Staged(map, pane, at)
           from target in map.Panes.Find(held => !map.Inert(held.Tree.Pane) && held.Frame.Frame.Contains(point))
           select (target.Tree.Pane, point - target.Frame.Frame.Location);

    internal static Option<SKPoint> Staged(HitMap map, Key pane, SKPoint at) => map.Frame(pane).Map(frame => frame.Frame.Location + at);

    private static Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => after.Layout.View.Behavior.Part.Map(part => part.Watched(before.Filter(static held => held.Layout.View.Behavior.Part.IsSome), after)).IfNone([])
            + after.Layout.View.Case<View.Plotted>().ToSeq().Bind(plot =>
                (from hovered in plot.Hovered let at = after.Plotted where before.Bind(static was => was.Plotted) != at select hovered(at)).ToSeq()
                + (from pointed in plot.Pointed let near = after.Near where before.Bind(static was => was.Near) != near select pointed(near)).ToSeq());

    private static View Selected(HitMap map, Seq<Key> owner, Figure figure) {
        View.Mark mark = new(figure) { Style = new Look(StyleRole.Selection) };
        return map.Tree(owner).Bind(tree => tree.At(owner)).Bind(static held => held.Place.Plotted(held.Layout)).Map<View>(_ => mark)
            .IfNone(() => new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(Vector2.Zero, mark) { Span = Vector2.One }).Grown());
    }

    private static CursorShape Prospective(HitMap map, Seq<Key> path, SKPoint pointer, KeyModifiers modifiers)
        => (Thumb(map, path).IsSome, path.Inits.Rev().Choose(map.PartAt).Head.Exists(static owner => !owner.Enabled)) switch {
            (true, _) => CursorShape.Default,
            (false, true) => CursorShape.NotAllowed,
            (false, false) => map.Owners(path).Choose(owner => map.Tree(owner.Path).Bind(tree => owner.Part.Began(new Gesture.Press(pointer, None, PointerButton.Primary, 1) { Modifiers = modifiers }, new HitTarget(tree, owner, path))))
                .Map(static reply => reply.Track.Map(static track => track.Cursor).IfNone(CursorShape.Default))
                .Head
                .IfNone(CursorShape.Default),
        };
}
