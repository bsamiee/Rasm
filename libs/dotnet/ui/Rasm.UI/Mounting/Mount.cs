using System.Globalization;
using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaneContent(Key Pane, Place Place, Tier Tier, View Content) {
    public Sizing Height { get; init; } = Sizing.Content;
    public Sizing Width { get; init; } = Sizing.Content;
    public Option<Entrance> Entrance { get; init; }
    public bool Captured { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
}

public sealed record Mount {

    // --- [STATE]

    private static readonly Seq<Func<Mount, Mount, NodaTime.Duration, Mount>> s_steps = [
        static (next, prior, now) => next.Opening(prior, now),
        static (next, prior, _) => next.Laid.Trees.Values.ToSeq().Filter(tree => !prior.Laid.Trees.Find(tree.Pane).Exists(was => ReferenceEquals(was, tree)))
            .Fold(next, (held, tree) => held.Arranging(held.Laid.Applied(tree.Revealed(prior.Laid.Trees.Find(tree.Pane))))),
        static (next, prior, _) => next.Arranging(next.Laid.Listing(prior.Laid, next.Live)),
        static (next, prior, _) => next.Routed(next.Pointers.Pruned(next.Laid.Map, next.Laid.Frames)) with { Keys = next.Keys.Pruned(next.Laid.Map, prior.Laid.Map) },
        static (next, prior, _) => next.Layering(prior),
        static (next, _, _) => {
            (Keyboard keys, Seq<IO<Unit>> effects) = next.Keys.Committed;
            return (next with { Keys = keys }).WithEffects(effects);
        },
        static (next, prior, _) => next with { Pointers = next.Pointers.Hovering(next.Laid, prior.Laid, prior.Pointers) },
        static (next, prior, _) => next with { Pointers = next.Pointers.Nearing(next.Laid, prior.Laid, prior.Pointers) },
        static (next, prior, _) => prior.Laid.Trees == next.Laid.Trees && prior.Pointers.Nearest == next.Pointers.Nearest && prior.Pointers.Capture.IsNone && next.Pointers.Capture.IsNone
            ? next : next.Arranging(next.Laid.Overlaid(next.Pointers.Overlays(next.Laid.Map))),
        static (next, prior, _) => next.WithEffects(next.Pointers.Watching(next.Laid, prior.Laid, prior.Pointers)),
        static (next, prior, now) => next.Tweening(prior, now),
    ];

    private Mount(StageLayout laid) => Laid = laid;

    public Waits Waits { get; init; } = new();
    public Seq<MountedPane> Panes { get; private init; }

    internal StageLayout Laid { get; init; }
    internal Pointers Pointers { get; init; } = Pointers.Idle;
    internal Keyboard Keys { get; init; } = Keyboard.Idle;
    private Timers Timers { get; init; } = Timers.Idle;
    private Turn Turn { get; init; } = Turn.Empty;

    // --- [DERIVED]

    public Stage Stage => Laid.Stage;

    public SolvedTheme Theme => Laid.Theme;

    public HashMap<Key, AccessibilityTree> Spoken => Laid.Spoken;

    public Option<Key> Focused => Keys.Focused.Map(static path => (Key)new Key.Path(path));

    internal Seq<IO<Unit>> Released => Begun.Unheld(Laid.Map).Cancel().Turn.Effects + Keys.Recording.Map(static recording => recording.Track.Cancelled()).IfNone([]);

    public Option<Key> Hovered => Pointers.Hover.Head.Map(static path => (Key)new Key.Path(path));

    public Option<Key> Captured => Pointers.Capture.Map(static capture => (Key)new Key.Path(capture.Owner));

    private bool Cycles => Laid.Stage.Window || !Laid.Frames.Exists(static frame => frame.Plane == PanePlane.Docked);

    private Func<StageLayout, HashSet<LiveState>> Live => laid => Active(laid).Union(Within(laid));

    // --- [TRANSITIONS]

    public static Mount Over(Stage stage, SolvedTheme theme, Shaping shaping) => new(new StageLayout(stage, theme, shaping));

    public Fin<(Mount Next, Output Output)> Show(Seq<PaneContent> panes, NodaTime.Duration now)
        => from _ in guard<Error>(toHashSet(panes.Map(static content => content.Pane)).Count == panes.Count, () => Fault.Of(UIReason.Repeated, panes.Map(static content => content.Pane))).ToFin()
           from arranged in (Begun with { Laid = Laid with { Contents = panes } }).Arranged(now)
           select Completed(arranged, now);

    public (Mount Next, Output Output) Receive(Key pane, InputEvent input, NodaTime.Duration now) => Completed(Begun.Dispatched(pane, input, now), now);

    public (Mount Next, Output Output) Measured(Stage stage, SolvedTheme theme, NodaTime.Duration now) {
        Mount staged = Begun with { Laid = Laid with { Stage = stage, Theme = theme, Shaping = ReferenceEquals(theme.Host, Theme.Host) ? Laid.Shaping : theme.Host.Shaping } };
        Mount settled = (Laid.Stage.Activity, stage.Activity) switch {
            (var was, var next) when was == Activity.Hidden && next != Activity.Hidden
                => staged with {
                    Laid = staged.Laid with { Tweens = Tweens.Idle, Closing = [], Trees = staged.Laid.Trees.RemoveRange(staged.Laid.Closing.Keys), Flights = [] },
                    Pointers = staged.Pointers with { Coasts = [] },
                },
            (var was, var next) when was == Activity.Active && next != Activity.Active
                => staged.Cancel().Then(static held => (held with { Keys = held.Keys with { Pending = None } }).Unheld(held.Laid.Map)),
            _ => staged,
        };
        return Completed(settled.Arranged(now).IfFail(settled), now);
    }

    public (Mount Next, Output Output) Advance(NodaTime.Duration now) => Completed(Begun.Elapsed(now), now);

    public (Mount Next, Output Output) Focus(Option<Key> node, NodaTime.Duration now) => Completed(Begun.Refocused(node.Bind(Laid.Resolved), traversed: true), now);

    public (Mount Next, Output Output) Animating(Key pane, HashSet<Key> nodes, NodaTime.Duration now) => Completed(Begun with { Laid = Laid.Animating(pane, nodes) }, now);

    public Option<SKSize> Preferred(Key pane, SKSize offered) => Laid.Preferred(pane, offered);

    private Fin<Mount> Arranged(NodaTime.Duration now) => Laid.Arranged(Pointers, Live, now).Map(Arranging);

    // --- [DISPATCH]

    private Mount Dispatched(Key pane, InputEvent input, NodaTime.Duration now)
        => input switch {
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin && pointer.Button == PointerButton.Secondary
                => Pointed(pane, Some(pointer.At), pointer.Modifiers).Then(next => next.Targeted(pane, new InputEvent.Perform(Act.ShowMenu, new Target.At(pointer.At)) { Modifiers = pointer.Modifiers }).IfNone(next)),
            InputEvent.Pointer pointer when Pointers.Part.Exists(part => part.Press.Button != pointer.Button) => this,
            InputEvent.Pointer pointer => pointer.Phase.Switch(
                (Mount: this, Pane: pane, Pointer: pointer, Now: now),
                begin: static held => held.Mount.Pointed(held.Pane, Some(held.Pointer.At), held.Pointer.Modifiers)
                    .Then(static next => next.Routed((next.Pointers with { Coasts = [] }).Uncaptured))
                    .Then(next => next.Pressed(held.Pane, held.Pointer, held.Now)),
                preview: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                step: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                commit: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                cancel: static held => held.Mount.Cancel()),
            InputEvent.Hover hover => Pointed(pane, hover.At, hover.Modifiers),
            InputEvent.Scroll scroll => Streamed(pane, (scroll.Phase == EditPhase.Step && scroll.Coasting) switch {
                true => EditPhase.Preview,
                false => scroll.Phase,
            }, scroll.At, new Gesture.Scroll(scroll.At, scroll.Delta) { Modifiers = scroll.Modifiers, IsDirectionInvertedFromDevice = scroll.IsDirectionInvertedFromDevice }, scroll.Modifiers,
                scroll.Precise switch {
                    true => static (scroller, delta) => scroller.Axis.Of(Wheel(scroller, delta)),
                    false => static (scroller, delta) => scroller.Axis.Of(Wheel(scroller, delta)) * scroller.Step,
                }, now),
            InputEvent.Magnify magnify => Streamed(pane, magnify.Phase, magnify.At, new Gesture.Magnify(magnify.At, magnify.Amount) { Modifiers = magnify.Modifiers }, magnify.Modifiers,
                static (scroller, delta) => scroller.Axis.Of(delta), now),
            InputEvent.Rotate rotate => Streamed(pane, rotate.Phase, rotate.At, new Gesture.Rotate(rotate.At, rotate.Radians) { Modifiers = rotate.Modifiers }, rotate.Modifiers,
                static (scroller, delta) => scroller.Axis.Of(delta), now),
            InputEvent.Pressed pressed => Keyed(pane, pressed, now),
            InputEvent.Released released => Unpressed(released),
            InputEvent.Composed composed => Typed(new Gesture.Composing(composed.Marked, composed.Caret) { Modifiers = composed.Modifiers }),
            InputEvent.Inserted inserted => (Keys.Entering.IsSome ? Option<Mount>.None : Numbered(inserted.Text, inserted.Modifiers, now))
                .IfNone(() => Typed(new Gesture.Typed(inserted.Text, inserted.Replaced) { Modifiers = inserted.Modifiers })),
            InputEvent.Unfocused => (this with { Keys = Keys with { Focus = None, Entering = None, Pending = None } }).Unheld(Laid.Map).Cancel(),
            InputEvent.Drop drop => Pointed(pane, Some(drop.At), drop.Modifiers).Then(next => next.Dropped(pane, drop)),
            InputEvent.Perform perform => (perform.Act == Act.Cancel && Pointers.Capture.IsSome) switch {
                true => Routed(Pointers.Uncaptured),
                false => Targeted(pane, perform).IfNone(this),
            },
            InputEvent.Pasted pasted => Pasted(pasted.Transfer),
            InputEvent.Picked picked => Browsed(picked),
        };

    private Mount Cancel() => Routed(Pointers.Uncaptured).Then(static next => next.Unlatched());

    private Mount Pointed(Key pane, Option<SKPoint> at, KeyModifiers modifiers) {
        Mount held = Remodified(modifiers);
        return held with { Pointers = held.Pointers.Pointed(at.Map(point => (pane, point))) };
    }

    private Mount Changed(Reconciliation next)
        => Laid.Trees.Find(next.Tree.Pane).Exists(held => ReferenceEquals(held, next.Tree)) switch {
            true => this,
            false => Arranging(Laid.Applied(next)).Handled,
        };

    private Mount Replied(Reply reply, Func<Mount, Option<Track>, Mount> routed)
        => routed(this with { Keys = Keys.Entered(reply.Track) }, reply.Track).WithEffects(reply.Effects).Handled;

    private Option<Mount> Performed(HitMap map, PartOwner owner, Seq<Key> over, Gesture gesture)
        => (owner.Part, gesture) switch {
            (Part.Browse browse, Gesture.Perform { Act.Activates: true }) => owner.Path.Head.Map(pane => Requested(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            (Part, Gesture) => from tree in map.Tree(owner.Path)
                               from reply in Keys.Editing(owner).Performed(gesture, new HitTarget(tree, owner, over))
                               select (this with { Keys = Keys.Entered(reply.Track) })
                                   .Ran(Some(owner.Path).Filter(_ => gesture is Gesture.Perform { Act.Activates: true }), reply.Effects)
                                   .Copied(gesture, reply)
                                   .Handled
                                   .Then(next => gesture switch {
                                       Gesture.Perform { Act.Activates: true } => next.Picked(map, owner.Path),
                                       Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => next,
                                   }),
        };

    private Mount Copied(Gesture gesture, Reply reply)
        => gesture switch {
            Gesture.Perform { Act: var act } when act == Act.Copy || act == Act.Cut => reply.Track.Bind(static track => track.Lifted).Map(lifted => Lifting(lifted.Map(static PaneChange (transfer) => new PaneChange.Copied(transfer)))).IfNone(this),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => this,
        };

    private Option<Mount> Chained(HitMap map, Seq<(PartOwner Owner, Seq<Key> Hit)> chain, Option<Seq<Key>> over, Act act, Option<SKPoint> at, Func<PartOwner, Seq<Key>, Option<Mount>> ask) {
        Seq<OpenedView> triggered = Openings.Triggered(map);
        return over.Bind(target => (from prefix in target.Inits.Rev()
                                    where map.Node(prefix).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))
                                    from held in triggered.Filter(view => view.Anchor == prefix)
                                    where held.Acts.Exists(opens => opens == act)
                                    select (View: held, Depth: prefix.Count)).Head).Match(
            Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth).Choose(link => ask(link.Owner, link.Hit)).Head || Some(Toggled(map, anchored.View, at)),
            None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
    }

    // --- [POINTERS]

    private Mount Stroked(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now)
        => Pointers.Capture.Match(
            Some: _ => Moved(pane, pointer, now),
            None: () => Pointed(pane, Some(pointer.At), pointer.Modifiers));

    private Mount Tracked(PointerCapture.Part part, Reply reply)
        => Replied(reply.Track.IsSome ? reply : reply with { Effects = reply.Effects + part.Released },
            (held, track) => held with { Pointers = held.Pointers with { Capture = track.Map(live => (PointerCapture)(part with { Track = live })) } });

    private Mount Pressed(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        SKPoint at = pointer.At;
        Mount dismissed = this with { Pointers = Pointers.Dismissed };
        return Laid.Openings.Layers(map).Filter(static held => held.Dismisses).Rev().TakeWhile(held => !(held.Pane == pane
                || ((held.Acts.IsEmpty || held.Acts.Exists(static act => act == Act.Press)) && map.Tree(held.Anchor).Exists(tree => tree.Pane == pane && tree.Frame(held.Anchor).Exists(frame => frame.Contains(at)))))) switch {
            { IsEmpty: true } => dismissed.Engaged(map, pane, pointer, now).IfNone(dismissed),
                    var outside when outside.Exists(static held => held.Opening.Tier == Tier.Modal) => dismissed.Closed(outside).Handled,
                    var outside => dismissed.Closed(outside).Handled.Then(next => next.Engaged(map, pane, pointer, now).IfNone(next)),
                };
    }

    private Option<Mount> Engaged(HitMap map, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        SKPoint at = pointer.At;
        Seq<Seq<Key>> hits = map.Hit(pane, at);
        Gesture.Press press = new(at, None, pointer.Button, pointer.Clicks) {
            Modifiers = pointer.Modifiers,
            Trail = [new StrokePoint(new Vector2(at.X, at.Y), now) { Stylus = pointer.Stylus }],
        };
        Option<(PaneFrame Frame, PaneTree Tree)> movable = Laid.Movable(map, pane).Filter(_ => pointer.Button == PointerButton.Primary);
        return movable.Bind(held => Pointers.Edge(held.Frame, held.Tree, at).Map(edge => Grabbed(pane, held.Frame, at, Some(edge))))
            || (from top in hits.Head
                from scroller in Pointers.Thumb(map, top)
                select (this with { Pointers = Pointers with { Capture = new PointerCapture.Handle(top, at, scroller.Value) } }).Handled)
            || Chained(map, map.Chain(hits), hits.Head, Act.Press, Pointers.Staged(map, pane, at), (owner, over) => PressBegan(map, owner, over, press))
            || movable.Map(held => Grabbed(pane, held.Frame, at, None));
    }

    private Mount Grabbed(Key pane, PaneFrame frame, SKPoint at, Option<UnitPoint> edge)
        => (this with { Pointers = Pointers with { Capture = new PointerCapture.Pane(Seq(pane), frame.Frame.Location + at, frame, edge) } }).Handled;

    private Option<Mount> PressBegan(HitMap map, PartOwner owner, Seq<Key> over, Gesture.Press press)
        => owner.Part switch {
            Part.Browse browse => owner.Path.Head.Map(pane => Refocused(Element(map, owner.Path, over), traversed: false)
                .Requested(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            Part.Press or Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Select or Part.Enter or Part.Chord
                => from tree in map.Tree(owner.Path)
                   let aim = new HitTarget(tree, owner, over)
                   let held = owner.Part is Part.Press button ? button.Held : Option<Func<bool, IO<Unit>>>.None
                   from reply in PointerCapture.Part.Activation(press, aim).Map(run => PointerCapture.Part.Began(press, aim, run)) || owner.Part.Began(press, aim)
                   select Refocused(Element(map, owner.Path, over), traversed: false)
                       .Replied(reply with { Effects = held.Map(run => run(true)).ToSeq() + reply.Effects }, (next, track) => next with {
                           Pointers = next.Pointers with {
                               Capture = track.Map(live => (PointerCapture)new PointerCapture.Part(owner.Path, over, press, live) {
                                   Released = held.Map(run => run(false)).ToSeq(),
                               }),
                           },
                       }),
        };

    private Mount Moved(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        Mount held = (pointer.Phase == EditPhase.Commit) switch {
            true => this with { Pointers = Pointers with { Capture = None } },
            false => this,
        };
        return Pointers.Capture.Map(capture => capture switch {
            PointerCapture.Part part => held.Dragged(pane, part, pointer, now),
            PointerCapture.Handle handle => held.Slid(handle, pointer.At),
            PointerCapture.Pane grip => held.Shifted(pane, grip, pointer, now),
        }).IfNone(this);
    }

    private Mount Shifted(Key pane, PointerCapture.Pane grip, InputEvent.Pointer pointer, NodaTime.Duration now) {
        PointerCapture.Pane moved = Pointers.Staged(Laid.Map, pane, pointer.At)
            .Map(at => grip.Dragged(at, grip.Owner.Head.Bind(Laid.Trees.Find).Map(static tree => tree.Layout.Least.Value).IfNone(0f)))
            .IfNone(grip);
        return (pointer.Phase == EditPhase.Commit) switch {
            true => Kept(moved).Handled,
            false => (this with { Pointers = Pointers with { Capture = moved } }).Arranged(now).IfFail(this).Handled,
        };
    }

    private Mount Kept(PointerCapture.Pane grip)
        => (from pane in grip.Owner.Head
            from content in Laid.Asked.Find(pane)
            from floating in content.Place switch {
                Place.Floating held => Some(held),
                Place.Panel or Place.Beside or Place.Pointer or Place.Modal => Option<Place.Floating>.None,
            }
            let kept = content with {
                Place = floating with { At = grip.At },
                Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new Metric.Points(width))).IfNone(content.Width),
            }
            select (this with { Laid = Laid with { Contents = Laid.Contents.Map(held => held.Pane == pane ? kept : held), Asked = Laid.Asked.SetItem(pane, kept) } })
                .WithEffects([content.Relaid(layout => layout with {
                    Moved = layout.Moved.AddOrUpdate(pane, grip.At),
                    Sized = grip.Width.Fold(layout.Sized, (sized, width) => sized.AddOrUpdate(pane, width)),
                })]))
            .IfNone(this);

    private Mount Dragged(Key pane, PointerCapture.Part part, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        float slop = map.Node(part.Owner).Map(static layout => layout.Style[StyleLength.Slop]).IfNone(0f);
        Gesture.Press press = part.Press.Updated(pointer.At, pointer.Stylus, slop, now) with { Modifiers = pointer.Modifiers, Ended = pointer.Phase == EditPhase.Commit };
        return press switch {
            { Ended: true } => Ran(Some(part.Owner), part.Opened switch {
                true => part.Cancelled,
                false => part.Released + part.Track.Released(press),
            } + part.Track.Lifted.Bind(lifted => Pointers.Received(map, pane, press.At, lifted, Some(part.Owner))).ToSeq()).Handled
                .Then(next => press.Dragged.Match(Some: _ => next, None: () => next.Picked(map, part.Owner))),
            var same when same == part.Press => Handled,
            _ => Tracked(part with { Press = press }, part.Track.Moved(press)).Then(next => next.Exited(map, pane, press, now).IfNone(next)),
        };
    }

    private Option<Mount> Exited(HitMap map, Key pane, Gesture.Press press, NodaTime.Duration now)
        => from part in Pointers.Part
           from lifted in part.Track.Lifted
           where Pointers.Aimed(map, pane, press.At).IsNone
           let preview = Pointers.Previewed(map, part).Map(view => Laid.Painted(pane, view, now))
           select (this with { Pointers = Pointers with { Capture = None } }).WithEffects(part.Released + part.Track.Released(press))
               .Lifting(lifted.Map(PaneChange (transfer) => new PaneChange.Lifted(pane, transfer, press.At) { Preview = preview }));

    private Mount Slid(PointerCapture.Handle handle, SKPoint at)
        => (from tree in handle.Owner.Head.Bind(Laid.Trees.Find)
            from scroller in tree.ScrollerAt(handle.Owner)
            select Changed(tree.Adjust(scroller.Owner, _ => handle.Start + scroller.ThumbRatio * scroller.Axis.Of(at - handle.From)))).IfNone(this).Handled;

    private Mount Dropped(Key pane, InputEvent.Drop drop) {
        (Pointers pointers, Turn turn) = Pointers.Dropped(Laid.Map, pane, drop);
        return this with { Pointers = pointers, Turn = Turn.Combine(turn) };
    }

    // --- [STREAMS]

    private Mount Streamed(Key pane, EditPhase phase, SKPoint at, Gesture increment, KeyModifiers modifiers, Func<Scroller, Vector2, float> moved, NodaTime.Duration now)
        => Pointed(pane, Some(at), modifiers).Then(next => (next with { Pointers = next.Pointers with { Coasts = [] } }).Streaming(pane, phase, at, increment, moved, now));

    private Mount Streaming(Key pane, EditPhase phase, SKPoint at, Gesture increment, Func<Scroller, Vector2, float> moved, NodaTime.Duration now)
        => Pointers.Capture.Match(
            Some: capture => (phase == EditPhase.Cancel) switch {
                true => this,
                false => Turned(capture, increment).IfNone(this),
            },
            None: () => phase.Switch(
                (Mount: this, Laid.Map, Pane: pane, At: at, Increment: increment, Moved: moved, Now: now),
                begin: static held => (held.Mount with { Pointers = held.Mount.Pointers with { Flung = None } }).Unlatched()
                    .Then(next => next.Latching(held.Map, held.Pane, held.Map.Hit(held.Pane, held.At), held.Increment, held.Moved)),
                preview: static held => (held.Mount with { Pointers = held.Mount.Pointers with { Flung = None } })
                    .Continued(held.Increment, held.Moved, static (live, next) => live.Track.Moved(next), static scroll => Some(scroll)),
                step: static held => held.Mount.Prioritized(held.Map, held.Pane, held.Map.Hit(held.Pane, held.At), held.Increment,
                    (owner, over) => held.Mount.Performed(held.Map, owner, over, held.Increment),
                    (scroll, scrollers) => Some(held.Mount.Slid(scrollers, scroll, held.Moved)
                        .Map(slid => slid.Moved with { Pointers = slid.Moved.Pointers.Flinging(slid.Scroller, -held.Moved(slid.Scroller, scroll.Delta), held.Now) })
                        .IfNone(held.Mount.Handled))).IfNone(held.Mount),
                commit: static held => held.Mount.Continued(held.Increment, held.Moved, static (live, next) => new Reply(live.Track.Released(next), None), static _ => None)
                    .Then(next => next with { Pointers = next.Pointers.Coasting(next.Laid.Trees, held.Now) }),
                cancel: static held => held.Mount.Unlatched()));

    private Mount Coasted(NodaTime.Duration now)
        => toSeq(Pointers.Coasts.AsIterable()).Fold(this, (held, coast) => (
                from tree in coast.Key.Head.Bind(held.Laid.Trees.Find)
                let elapsed = now - coast.Value.Start
                let moved = tree.Adjust(coast.Key, _ => coast.Value.From + coast.Value.Distance * (float)coast.Value.Curve.At(elapsed).Map(static at => at.Progress).IfNone(1d))
                let applied = held.Arranging(held.Laid.Applied(moved))
                select (ReferenceEquals(moved.Tree, tree) || coast.Value.Curve.Settled(elapsed)) switch {
                    true => applied with { Pointers = applied.Pointers with { Coasts = applied.Pointers.Coasts.Remove(coast.Key) } },
                    false => applied,
                })
            .IfNone(() => held with { Pointers = held.Pointers with { Coasts = held.Pointers.Coasts.Remove(coast.Key) } }));

    private Mount Unlatched() => Routed(Pointers.Unlatched);

    private Option<Mount> Turned(PointerCapture capture, Gesture increment)
        => capture switch {
            PointerCapture.Part part => Some(increment.Scrolling.Map(scroll => part.Press with { Scrolled = part.Press.Scrolled + scroll.DeviceDelta })
                .Map(press => Tracked(part with { Press = press }, part.Track.Moved(press))).IfNone(Handled)),
            PointerCapture.Handle or PointerCapture.Pane => None,
        };

    private Mount Latching(HitMap map, Key pane, Seq<Seq<Key>> hits, Gesture increment, Func<Scroller, Vector2, float> moved) {
        Func<PartOwner, Seq<Key>, Option<Mount>> opened = (owner, over)
            => from tree in map.Tree(owner.Path)
               from reply in owner.Part.Began(increment, new HitTarget(tree, owner, over))
               select Replied(reply, (held, track) => held with { Pointers = held.Pointers with { Latch = new Latch.Part(owner.Path, track.Map(live => (increment, live))) } });
        return (Pointers.Latch.Bind(latch => latch switch {
            Latch.Part part => map.EnabledPartAt(part.Owner).Bind(owner => opened(owner, hits.Find(hit => hit.StartsWith(owner.Path)).IfNone(owner.Path))),
            Latch.Scroll scroll => from slid in increment.Scrolling
                                   from scroller in map.ScrollerAt(scroll.Owner)
                                   where scroller.Scrolls(slid.Delta)
                                   from latched in Latched([scroller], slid, moved)
                                   select latched,
        })
            || Prioritized(map, pane, hits, increment, opened, (scroll, scrollers) => Latched(scrollers, scroll, moved)))
            .IfNone(this with { Pointers = Pointers with { Latch = None } });
    }

    private Option<Mount> Prioritized(HitMap map, Key pane, Seq<Seq<Key>> hits, Gesture gesture, Func<PartOwner, Seq<Key>, Option<Mount>> part, Func<Gesture.Scroll, Seq<Scroller>, Option<Mount>> core) {
        Seq<(PartOwner Owner, Seq<Key> Hit)> chain = map.Chain(hits);
        Option<Seq<Key>> holding = Keys.Focused.Bind(map.Owner).Map(static owner => owner.Path);
        return (gesture.Modifiers.HasFlag(KeyModifiers.Primary) || chain.Head.Exists(link => holding == Some(link.Owner.Path))) switch {
            true => Parts() || Scrollers(),
            false => Scrollers() || Parts(),
        };

        Option<Mount> Parts() => chain.Choose(link => part(link.Owner, link.Hit)).Head;

        Option<Mount> Scrollers()
            => from scroll in gesture.Scrolling
               let scrollers = map.Scrollers(pane, scroll.At).Filter(scroller => scroller.Scrolls(Wheel(scroller, scroll.Delta)))
               where !scrollers.IsEmpty
               from slid in core(scroll, scrollers)
               select slid;
    }

    private static Vector2 Wheel(Scroller scroller, Vector2 delta) => scroller.Axis == PhysicalAxis.Horizontal && delta.X is 0f ? new Vector2(delta.Y, 0f) : delta;

    private Option<Mount> Latched(Seq<Scroller> scrollers, Gesture.Scroll scroll, Func<Scroller, Vector2, float> moved)
        => Slid(scrollers, scroll, moved).Map(held => held.Moved with { Pointers = held.Moved.Pointers with { Latch = new Latch.Scroll(held.Scroller.Owner, Some(scroll)) } });

    private Option<(Scroller Scroller, Mount Moved)> Slid(Seq<Scroller> scrollers, Gesture.Scroll scroll, Func<Scroller, Vector2, float> moved)
        => scrollers.Map(scroller => (Scroller: scroller, Moved: Slid(scroller, scroll.Delta, moved))).Find(held => !ReferenceEquals(held.Moved, this));

    private Mount Slid(Scroller scroller, Vector2 delta, Func<Scroller, Vector2, float> moved)
        => scroller.Owner.Head.Bind(Laid.Trees.Find).Map(tree => Changed(tree.Adjust(scroller.Owner, value => value - moved(scroller, delta)))).IfNone(this);

    private Mount Continued(Gesture increment, Func<Scroller, Vector2, float> moved, Func<(Gesture Gesture, Track Track), Gesture, Reply> step, Func<Gesture.Scroll, Option<Gesture.Scroll>> kept)
        => Pointers.Latch.Bind(latch => latch switch {
            Latch.Part part => from live in part.Active
                               from next in live.Gesture.Accumulated(increment)
                               select Replied(step(live, next), (held, track) => held with { Pointers = held.Pointers with { Latch = new Latch.Part(part.Owner, track.Map(active => (next, active))) } }),
            Latch.Scroll scroll => from live in scroll.Active
                                   from slid in increment.Scrolling
                                   from scroller in scroll.Owner.Head.Bind(Laid.Trees.Find).Bind(tree => tree.ScrollerAt(scroll.Owner))
                                   let shifted = Slid(scroller, slid.Delta, moved)
                                   select shifted with { Pointers = shifted.Pointers with { Latch = scroll with { Active = kept(slid with { Delta = live.Delta + slid.Delta }) } } },
        }).IfNone(this);

    // --- [ACTS]

    private Option<Mount> Targeted(Key pane, InputEvent.Perform perform) {
        HitMap map = Laid.Map;
        Gesture.Perform gesture = new(perform.Act) { Modifiers = perform.Modifiers };
        return perform.Target switch {
            Target.Focused when perform.Act == Act.Cancel && Keys.Entering.IsSome =>
                Bubbled(map, gesture).Map(next => (next with { Keys = next.Keys with { Focus = None, Entering = None } })
                    .Closed(Laid.Openings.Layers(map).Filter(view => view.Opening.Trigger is Trigger.Typed && Keys.Focused.Exists(view.Holds)))),
            Target.Focused => Bubbled(map, gesture),
            Target.At at => Pointed(at.Point),
            Target.Element element => Laid.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened).Find(node => node.Key == element.Id).Bind(node => Addressed(map, gesture, node.Path)),
            Target.Surface => perform.Act.SwitchPartially(
                this,
                @default: static (_, _) => Option<Mount>.None,
                next: static held => held.Traversing(None, 1, cycles: true),
                previous: static held => held.Traversing(None, -1, cycles: true)),
        };

        Option<Mount> Pointed(SKPoint point) {
            Seq<Seq<Key>> hits = map.Hit(pane, point);
            return Chained(map, map.Chain(hits), hits.Head, perform.Act, Pointers.Staged(map, pane, point), (owner, over) => Performed(map, owner, over, gesture));
        }
    }

    private Option<Mount> Addressed(HitMap map, Gesture.Perform gesture, Seq<Key> target)
        => gesture.Act.SwitchPartially(
                (Mount: this, Map: map, Target: target),
                @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Offset(held.Map, held.Target, scroller => scroller.Navigated(toward))),
                scrollToVisible: static held => held.Map.Tree(held.Target).Map(tree => held.Mount.Changed(tree.Reveal(held.Target))),
                increment: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value + scroller.Step)),
                decrement: static held => held.Mount.Offset(held.Map, held.Target, static scroller => Some(scroller.Value - scroller.Step)))
            || Chained(map, map.Owners(target).Take(1).Map(owner => (Owner: owner, Hit: target)), Some(target), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture));

    private Option<Mount> Bubbled(HitMap map, Gesture.Perform gesture)
        => Walked(map, gesture.Act)
            || Keys.Focused.Bind(focus => Chained(map, map.Owners(focus).Map(owner => (Owner: owner, Hit: focus)), Some(focus), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture)))
            || Defaulted(map, gesture.Act);

    private Option<Mount> Defaulted(HitMap map, Act act)
        => act.SwitchPartially(
            (Mount: this, Map: map),
            @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Keys.Focused.Bind(focus => held.Mount.Offset(held.Map, focus, scroller => scroller.Navigated(toward))) || held.Mount.Navigated(toward)),
            confirm: static held => held.Mount.Confirmed(held.Map),
            cancel: static held => held.Mount.Laid.Openings.Layers(held.Map).Filter(static view => view.Dismisses).Last.Map(view => held.Mount.Closed([view]).Handled),
            paste: static held => (held.Mount.Keys.Focused.Bind(static focus => focus.Head) | held.Mount.Pointers.Pointer.Map(static at => at.Pane)).Map(pane => held.Mount.Requested(new PaneChange.Pasting(pane)).Handled),
            next: static held => held.Mount.Traversing(held.Mount.Keys.Focused, 1, held.Mount.Cycles),
            previous: static held => held.Mount.Traversing(held.Mount.Keys.Focused, -1, held.Mount.Cycles));

    private Option<Mount> Confirmed(HitMap map)
        => from pane in (Laid.Openings.Layers(map).Rev().Find(view => Keys.Focused.Exists(view.Holds)) | Laid.Openings.Layers(map).Last).Map(static view => view.Pane) | Keys.Focused.Bind(static focus => focus.Head)
           from tree in map.Tree(Seq(pane))
           from target in tree.Layout.Preorder.Find(layout => layout.Style.Phase.Has(StyleState.Primary) && map.EnabledPartAt(layout.Path).IsSome)
           from pressed in Addressed(map, new Gesture.Perform(Act.Press), target.Path)
           select pressed;

    private Option<Mount> Offset(HitMap map, Seq<Key> target, Func<Scroller, Option<float>> moved)
        => from tree in map.Tree(target)
           from scroller in tree.ScrollerAt(target)
           from value in moved(scroller)
           select Changed(tree.Adjust(scroller.Owner, _ => value));

    private Option<Mount> Navigated(Bearing toward)
        => from focus in Keys.Focused
           from target in Laid.Order.Toward(focus, toward)
           select Traversed(target);

    private Option<Mount> Traversing(Option<Seq<Key>> from, int sign, bool cycles) => Laid.Order.Traversed(from, sign, cycles).Map(Traversed);

    private Mount Traversed(Seq<Key> node) => Refocused(Some(node), traversed: true).Handled;

    private Option<Mount> Walked(HitMap map, Act act)
        => from toward in act.Toward
           where toward.Along == PhysicalAxis.Horizontal
           from focus in Keys.Focused
           from tree in map.Tree(focus)
           from layout in tree.Index.Find(focus)
           from plot in layout.View.Case<View.Plotted>().Filter(static plotted => plotted.Crosshair.IsSome)
           let was = Pointers.Nearest.Filter(near => near.Plot == focus).Map(static near => near.Data).IfNone([])
           let read = layout.Preorder.Choose(held =>
               from series in held.View.Key
               from figure in held.View.Traced
               from datum in figure.Stepped(was.Find(series), toward.Granularity.Distance(1f, int.Max(1, figure.Shown(plot.Plane))).Map(static stride => (int)stride), toward.Sign)
               from spoken in Accessible.Joined(held.View.Spoken.Label.ToSeq().Add(plot.Plane.Spoken(datum.Value, Laid.Theme.Host.Format)))
               select (Series: series, Datum: datum, Spoken: spoken))
           where !read.IsEmpty
           select (this with { Pointers = Pointers with { Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))) } })
               .Told(tree.Pane, new AccessibilityNotice.Announced(new Key.Path(focus), Laid.Theme.Host.Format.Culture.TextInfo.Listed(read.Map(static held => held.Spoken)), AccessLive.Polite))
               .Handled;

    // --- [FOCUS]

    private Mount Refocused(Option<Seq<Key>> node, bool traversed) => this with { Keys = Keys.Refocused(Keys.Focusing(node, traversed)) };

    private static Option<Seq<Key>> Element(HitMap map, Seq<Key> owner, Seq<Key> over)
        => over.Inits.Rev().TakeWhile(prefix => prefix.Count >= owner.Count).Find(prefix => AccessibilityTree.Presents(map, prefix))
            | map.Node(owner).Bind(layout => (layout.Lead.ToSeq() + layout.Preorder.Map(static held => held.Path))
                .Find(entry => AccessibilityTree.Presents(map, entry) && map.Owner(entry).Exists(held => held.Path == owner)));

    // --- [OPENINGS]

    private Mount Toggled(HitMap map, OpenedView view, Option<SKPoint> at) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Toggled(Laid.Openings.Layers(map), view, at);
        Mount focused = next.Open.ContainsKey(view.Anchor) switch {
            true => this with { Keys = Keys.Refocused(Keys.Focusing(Element(map, view.Anchor, view.Anchor), traversed: false) | Keys.Focus) },
            false => this,
        };
        return (focused with { Laid = focused.Laid with { Openings = next } }).WithEffects(dismissed).Handled;
    }

    private Mount Closed(Seq<OpenedView> closing) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Closed(closing);
        return (this with { Laid = Laid with { Openings = next } }).WithEffects(dismissed);
    }

    private Mount Picked(HitMap map, Seq<Key> owner) => Closed(Laid.Openings.Picked(map, owner));

    // --- [TRANSFERS]

    private Mount Pasted(Transfer transfer) {
        HitMap map = Laid.Map;
        return Keys.Focused.Bind(focus =>
            (from text in transfer switch {
                Transfer.Text written => Some(written.Value),
                Transfer.Keys or Transfer.Files or Transfer.Color => None,
            }
             from owner in map.Owner(focus).Filter(static owner => owner.Part is Part.Select or Part.Enter)
             from typed in Performed(map, owner, focus, new Gesture.Typed(text, None))
             select typed)
            || Pointers.Accepted(focus.Inits.Rev().Choose(prefix => map.Node(prefix).Bind(static layout => layout.View.Behavior.Drop)
                   .Map(drop => (prefix, drop, Option<Key>.None, Placement.Inside))), transfer)
               .Map(target => target.Answer.Match(
                    Succ: effect => (this with { Pointers = Pointers with { Refusal = None } }).WithEffects([effect]).Handled,
                    Fail: error => this with { Pointers = Pointers with { Refusal = Some((target.Path, error)) } })))
            .IfNone(this);
    }

    private Mount Browsed(InputEvent.Picked picked)
        => (from path in Laid.Resolved(picked.Field)
            from owner in Laid.Map.PartAt(path)
            from browse in owner.Part switch {
                Part.Browse held => Some(held),
                Part.Press or Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Select or Part.Enter or Part.Chord => None,
            }
            select WithEffects(picked.Path.Map(browse.Chosen).ToSeq()).Handled).IfNone(this);

    // --- [KEYS]

    private Mount Keyed(Key pane, InputEvent.Pressed pressed, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        Mount held = Remodified(pressed.Modifiers);
        Mount resting = held with { Keys = held.Keys with { Pending = None } };
        return (held.Recorded(map, pressed)
            || (Shortcut.Canonical(pressed.Key) is ConsoleKey.Escape
                ? resting.Pointers.Capture.IsSome ? Some(resting.Cancel().Handled) : resting.Acted(pane, pressed)
                : held.Followed(map, pressed, now) || resting.Chorded(map, pane, pressed, now) || resting.Acted(pane, pressed))
            || (Shortcut.Canonical(pressed.Key) switch {
                char glyph => resting.Numbered(glyph.ToString(), pressed.Modifiers, now),
                ConsoleKey key when (int)key is >= (int)ConsoleKey.NumPad0 and <= (int)ConsoleKey.NumPad9 => resting.Numbered(((int)key - (int)ConsoleKey.NumPad0).ToString(CultureInfo.InvariantCulture), pressed.Modifiers, now),
                ConsoleKey.Decimal => resting.Numbered(Theme.Host.Format.Culture.NumberFormat.NumberDecimalSeparator, pressed.Modifiers, now),
                ConsoleKey.Subtract => resting.Numbered(Theme.Host.Format.Culture.NumberFormat.NegativeSign, pressed.Modifiers, now),
                ConsoleKey.Add => resting.Numbered(Theme.Host.Format.Culture.NumberFormat.PositiveSign, pressed.Modifiers, now),
                ConsoleKey => None,
            })).IfNone(resting);
    }

    private Option<Mount> Recorded(HitMap map, InputEvent.Pressed pressed)
        => from focus in Keys.Focused
           from owner in map.Owner(focus)
           from chord in owner.Part switch {
               Part.Chord recording => Some(recording),
               Part.Press or Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Select or Part.Enter or Part.Browse => None,
           }
           let held = Keys.Recording.Filter(recording => recording.Field == owner.Path)
           let struck = chord.Struck(new Shortcut.Pressed(pressed.Key) { Modifiers = pressed.Modifiers }, held.Map(static recording => recording.Chord))
           from recorded in (Shortcut.Canonical(pressed.Key), pressed.Modifiers, held.IsSome) switch {
               (ConsoleKey.Escape, _, _) => Some((this with { Keys = Keys with { Focus = None, Recording = None } }).WithEffects(held.Map(static recording => recording.Track.Cancelled()).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, true) => Some((this with { Keys = Keys with { Recording = None } }).WithEffects(held.Map(static recording => recording.Track.Released(new Gesture.Perform(Act.Confirm))).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, false) => None,
               (char or ConsoleKey, _, _) when pressed.Repeated => Some(this),
               (char or ConsoleKey, _, _) => Some(Replied(struck.Reply, (next, track) => next with { Keys = next.Keys with { Recording = track.Map(live => (owner.Path, struck.Chord, live)) } })),
           }
           select recorded.Handled;

    private Option<Mount> Followed(HitMap map, InputEvent.Pressed pressed, NodaTime.Duration now)
        => from pending in Keys.Pending
           where now < pending.Due && pending.Next.Struck(pressed.Key, pressed.Modifiers)
           from performed in (this with { Keys = Keys with { Pending = None } }).Addressed(map, new Gesture.Perform(Act.Press), pending.Node)
           select performed;

    private Option<Mount> Chorded(HitMap map, Key pane, InputEvent.Pressed pressed, NodaTime.Duration now)
        => toSeq(map.Panes.Map(static held => held.Tree).OrderBy(tree => tree.Pane != Keys.Focused.Bind(static focus => focus.Head).IfNone(pane)))
            .Bind(static tree => tree.Shortcuts)
            .Choose(layout => from shortcut in layout.View.Spoken.Shortcut
                              where shortcut.Struck(pressed.Key, pressed.Modifiers) && (Keys.Entering.IsNone || !shortcut.Rests)
                              from target in layout.Preorder.Find(held => AccessibilityTree.Presents(map, held.Path))
                              select (Shortcut: shortcut, Target: target.Path))
            .Head
            .Bind(bound => bound.Shortcut switch {
                Shortcut.Pressed { Then: { IsSome: true } then } => then.Map(next => (this with { Keys = Keys with { Pending = Some((next, bound.Target, now + Waits.Chord)) } }).Handled),
                Shortcut.Pressed => Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
                Shortcut.Held when Keys.Held.ContainsKey(Shortcut.Canonical(pressed.Key)) || pressed.Repeated => Some(Handled),
                Shortcut.Held => (this with { Keys = Keys with { Held = Keys.Held.AddOrUpdate(Shortcut.Canonical(pressed.Key), bound.Target) } }).Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
            });

    private Option<Mount> Acted(Key pane, InputEvent.Pressed pressed)
        => Act.Of(pressed.Key, pressed.Modifiers).Bind(act => Targeted(pane, new InputEvent.Perform(act, new Target.Focused()) { Modifiers = pressed.Modifiers }));

    private Mount Unpressed(InputEvent.Released released) {
        Mount held = Remodified(released.Modifiers);
        KeyName key = Shortcut.Canonical(released.Key);
        return (from node in held.Keys.Held.Find(key)
                let up = held with { Keys = held.Keys with { Held = held.Keys.Held.Remove(key) } }
                select up.Addressed(up.Laid.Map, new Gesture.Perform(Act.Press), node).IfNone(up)).IfNone(held);
    }

    private Mount Remodified(KeyModifiers modifiers)
        => (modifiers == Keys.Modifiers, Keys.Held.IsEmpty) switch {
            (true, _) => this,
            (false, true) => this with { Keys = Keys with { Modifiers = modifiers } },
            (false, false) => (this with { Keys = Keys with { Modifiers = modifiers } }).Unheld(Laid.Map),
        };

    private Mount Unheld(HitMap map)
        => toSeq(Keys.Held.Values).Fold(this with { Keys = Keys with { Held = [] } }, (held, node) => held.Addressed(map, new Gesture.Perform(Act.Press), node).IfNone(held));

    private Option<Mount> Numbered(string text, KeyModifiers modifiers, NodaTime.Duration now) {
        NumberFormatInfo format = Theme.Host.Format.Culture.NumberFormat;
        HitMap map = Laid.Map;
        return (modifiers is KeyModifiers.None or KeyModifiers.Shift
            && (text is "+" or "-" or "."
                || string.Equals(text, format.NumberDecimalSeparator, StringComparison.Ordinal)
                || string.Equals(text, format.PositiveSign, StringComparison.Ordinal)
                || string.Equals(text, format.NegativeSign, StringComparison.Ordinal)
                || (text.Length > 0 && char.IsDigit(text, 0)))) switch {
                    false => None,
                    true when Keys.Entering.IsSome => Keys.Entering
                        .Filter(session => session.Selection.Marked.IsNone && Laid.Openings.Layers(map).Exists(view =>
                            view.Opening.Trigger is Trigger.Typed && view.Pane == session.Pane))
                        .Map(_ => Typed(new Gesture.Typed(text, None) { Modifiers = modifiers })),
                    true => from opening in Openings.Numbered(map, Keys.Focused, Pointers.Hover.Head)
                            from next in (Laid.Openings.Open.ContainsKey(opening.Anchor) ? this : Toggled(map, opening, None)).Arranged(now).ToOption()
                            let opened = next.Laid.Map
                            from tree in next.Laid.Trees.Find(opening.Pane)
                            from found in tree.Layout.Preorder.Choose(node => opened.EnabledPartAt(node.Path))
                                .Choose(static owner => owner.Part is Part.Enter entry ? Some((Owner: owner, Entry: entry)) : None).Head
                            let range = (Start: 0, End: found.Entry.Text.Value.Map(static value => value.Length).IfNone(0))
                            from typed in next.Refocused(Some(found.Owner.Path), traversed: true).Performed(opened, found.Owner, found.Owner.Path, new Gesture.Typed(text, Some(range)))
                            select typed,
                };
    }

    private Mount Typed(Gesture gesture) {
        HitMap map = Laid.Map;
        return (from focus in Keys.Focused
                from owner in map.Owner(focus).Filter(static owner => owner.Part is Part.Select or Part.Enter)
                from typed in Performed(map, owner, focus, gesture)
                select typed with { Laid = typed.Laid with { Openings = typed.Laid.Openings.Typed(map, focus) } }).IfNone(this);
    }

    // --- [COMPLETION]

    private (Mount Next, Output Output) Completed(Mount routed, NodaTime.Duration now) {
        Mount done = s_steps.Fold(routed, (next, step) => next.Then(held => step(held, this, now)));
        HitMap map = done.Laid.Map;
        Option<Vector2> detent = done.Pointers.ActiveTrack.Bind(static track => track.Detent)
            .Filter(_ => !done.Pointers.Part.Exists(static part => part.Press.Modifiers.HasFlag(KeyModifiers.Option)));
        Seq<Seq<Key>> refocused = (done.Keys.Focused == Keys.Focused) switch {
            true => [],
            false => Seq(Keys.Focused, done.Keys.Focused).Somes(),
        };
        Mount ringed = refocused.Fold(done, (held, path) => map.Tree(path).Bind(tree => tree.Bounds(path).Map(bounds => held with { Turn = held.Turn.Damaging(tree.Pane, new Damage([bounds])) })).IfNone(held));
        Mount focused = done.Keys.Focused.Filter(_ => !refocused.IsEmpty).Bind(path => path.Head.Map(pane => ringed.Told(pane, new AccessibilityNotice.FocusChanged(new Key.Path(path))))).IfNone(ringed);
        Mount ticked = (from owner in done.Pointers.Capture.Map(static capture => capture.Owner)
                        from pane in owner.Head
                        from stop in detent
                        where detent != Pointers.ActiveTrack.Bind(static track => track.Detent) || done.Pointers.Pressed != Pointers.Pressed
                        let limit = map.Node(owner).Bind(static layout => layout.View.Case<View.Plotted>()).Exists(plot =>
                          plot.Plane.Dimensions.Exists(axis => axis.Along.Of(stop) is var value && (value == axis.Axis.Domain.From || value == axis.Axis.Domain.To)))
                        select focused.Told(pane, new AccessibilityNotice.Detent(new Key.Path(owner), limit ? DetentKind.Limit : DetentKind.Alignment))).IfNone(focused);
        return ticked.Emitted(this, now);
    }

    private Mount Opening(Mount prior, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HitMap was = prior.Laid.Map;
        Seq<OpenedView> triggered = Openings.Triggered(map);
        HashMap<Seq<Key>, Option<SKPoint>> kept = Laid.Openings.Open.Filter((path, _) => triggered.Exists(held => held.Anchor == path
            && (held.Delay.IsNone || Laid.Openings.Over(map, held, Pointers.Pointer) || (!held.Acts.IsEmpty && Keys.Focused.Exists(focus => held.Holds(focus) || focus.StartsWith(held.Anchor))))));
        Mount opened = this with { Laid = Laid with { Openings = Laid.Openings with { Open = kept } } };
        return (kept != prior.Laid.Openings.Open
                || Pointers.Help.Map(static help => help.Node) != prior.Pointers.Help.Map(static help => help.Node)
                || Pointers.Rejected(map) != prior.Pointers.Rejected(was)
                || opened.Laid.Openings.Layers(map).Exists(held => map.Staged(held.Anchor) != was.Staged(held.Anchor))
                || (Laid.Contents.Exists(static content => content.Place is Place.Pointer)
                    && (Pointers.Pointer != prior.Pointers.Pointer || Laid.Stage.Moving != prior.Laid.Stage.Moving || Pointers.Capture.IsSome != prior.Pointers.Capture.IsSome))) switch {
                        true => opened.Arranged(now).IfFail(opened),
                        false => opened,
                    };
    }

    private Mount Layering(Mount prior) {
        HitMap map = Laid.Map;
        Seq<OpenedView> layers = Laid.Openings.Layers(map);
        HashSet<Seq<Key>> was = toHashSet(prior.Laid.Openings.Layers(prior.Laid.Map).Map(static held => held.Anchor));
        HashSet<Seq<Key>> now = toHashSet(layers.Map(static held => held.Anchor));
        Seq<OpenedView> opened = layers.Filter(held => !was.Contains(held.Anchor) && (held.Delay.IsNone || !Laid.Openings.Over(map, held, Pointers.Pointer)));
        Seq<Seq<Key>> closed = toSeq(was).Filter(path => !now.Contains(path));
        Option<Focus> entered = opened.Filter(static held => held.Opening.Trigger is not Trigger.Typed).Last
            .Bind(held => Keys.Focusing(new FocusOrder(Laid.Order.Stops.Filter(stop => stop.Exists(node => held.Holds(node.Path)))).Traversed(None, 1, cycles: false), traversed: false));
        Option<Focus> returned = Keys.Focused.Match(
            Some: static _ => Option<Focus>.None,
            None: () => closed.Choose(Laid.Openings.Returns.Find).Filter(focus => AccessibilityTree.Presents(map, focus.Node)).Head);
        Seq<OpenedView> left = layers.Filter(held => held.Dismisses && was.Contains(held.Anchor) && held.Opening.Tier != Tier.Modal
            && prior.Keys.Focused.Exists(held.Holds) && Keys.Focused.Exists(focus => !held.Holds(focus)));
        return (this with {
            Laid = Laid with {
                Openings = Laid.Openings with {
                    Returns = Laid.Openings.Returns.RemoveRange(closed).AddOrUpdateRange(opened.Choose(held => (Keys.Focus | prior.Keys.Focus).Map(focus => (held.Anchor, focus)))),
                },
            },
            Keys = Keys.Refocused(entered | returned | Keys.Focus),
        }).Then(next => next.Closed(left));
    }

    private Mount Tweening(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> was = prior.Active(prior.Laid);
        HashSet<LiveState> active = Active(Laid);
        Mount relaid = Arranging(Laid.Relaid(toSeq(was.Union(prior.Within(prior.Laid)).SymmetricExcept(active.Union(Within(Laid)))).Choose(static state => state.Path.Head).Distinct(), Live));
        HitMap map = relaid.Laid.Map;
        Mount faded = relaid.Arranging(relaid.Laid.Faded(prior.Laid, was, active, now));
        return faded with {
            Laid = faded.Laid with { LastTick = now },
            Timers = relaid.Timers.Rearmed(
                map,
                Pointers.Pointer,
                Laid.Openings.Pending(map, Pointers.Pointer),
                Pointers.Hover.Head.Filter(_ => Pointers.Capture.IsNone).Filter(path => Pointers.Help.ForAll(help => help.Node != path) && Pointers.Helped(map, path).IsSome).Map(path => (path, Waits.Rest)),
                Pointers.Part.Filter(static part => part.Press.Dragged.IsNone).Bind(part => map.EnabledPartAt(part.Owner).Bind(static owner => owner.Part switch {
                    Part.Press press => press.Repeats,
                    Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Select or Part.Enter or Part.Chord or Part.Browse => None,
                }).Map(every => (part.Owner, every))),
                from part in Pointers.Part
                where part.Press.Dragged.IsNone && !part.Opened
                let triggered = Openings.Triggered(map)
                from view in part.Owner.Inits.Rev().Choose(prefix => triggered.Find(held => held.Anchor == prefix && held.Opening.Trigger is Trigger.Held)).Head
                select (view.Anchor, Waits.Held),
                Keys.Pending.Map(static pending => pending.Due),
                now),
        };
    }

    private Mount Elapsed(NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HashMap<Seq<Key>, Countdown> expired = Timers.Expiries.Filter(countdown => countdown.Elapsed(now));
        HashMap<Seq<Key>, Countdown> opened = Timers.Hovers.Filter(countdown => countdown.Elapsed(now));
        Option<Seq<Key>> rested = Timers.Rest.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        Option<Seq<Key>> repeated = Timers.Repeats.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        Option<Seq<Key>> pressing = Timers.Held.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        bool chorded = Timers.Chord.Exists(due => due <= now);
        return (Arranging(Laid.Ticked(now)) with { Timers = Timers.Elapsed(now), Keys = Keys with { Pending = Keys.Pending.Filter(_ => !chorded) } })
            .WithEffects(expired.Keys.ToSeq().Choose(path => map.Node(path).Bind(static layout => layout.View.Behavior.Expires)).Map(static expiry => expiry.Elapsed))
            .Then(next => rested.Bind(node => Pointers.Helped(map, node).Map(view => next with { Pointers = next.Pointers with { Help = Some((node, view)) } })).IfNone(next))
            .Then(next => repeated.Bind(node => map.EnabledPartAt(node).Bind(owner => next.Performed(map, owner, node, new Gesture.Perform(Act.Press)))).IfNone(next))
            .Then(next => pressing.Bind(anchor => Openings.Triggered(map).Find(view => view.Anchor == anchor)).Map(view => next.Toggled(map, view, None)).Map(static held => held with {
                Pointers = held.Pointers with { Capture = held.Pointers.Part.Map(static part => (PointerCapture)(part with { Opened = true })) | held.Pointers.Capture },
            }).IfNone(next))
            .Then(next => next with { Laid = next.Laid with { Openings = next.Laid.Openings with { Open = opened.Keys.ToSeq().Fold(next.Laid.Openings.Open, static (held, path) => held.TryAdd(path, None)) } } })
            .Then(next => next.Coasted(now));
    }

    // --- [OUTPUT]

    private (Mount Next, Output Output) Emitted(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> active = Active(Laid);
        Seq<MountedPane> panes = (Laid.Frames + Laid.Closing.Values.ToSeq())
            .Choose(frame => Laid.Trees.Find(frame.Pane).Map(tree => Laid.Mounted(frame, tree, active, Keys.Focus, Pointers, Keys.Entering, now))).Strict();
        StageLayout laid = Laid with { Spoken = Laid.Spoken.Filter((pane, _) => Laid.Frames.Exists(frame => frame.Pane == pane)) };
        CursorShape cursor = Pointers.Pointing(Laid.Map, Laid, Keys.Modifiers);
        Wake wake = (Laid.Stage.Activity != Activity.Hidden && (Laid.Tweens.Running || !Laid.Clocks.IsEmpty || !Laid.Closing.IsEmpty || !Pointers.Coasts.IsEmpty || !Turn.Busy.IsEmpty)) switch {
            true => new Wake.Frame(),
            false => Timers.Due.Match(Some: static due => (Wake)new Wake.At(due), None: static () => new Wake.Event()),
        };
        return (
            this with { Panes = panes, Laid = laid, Pointers = Pointers with { Cursor = cursor }, Turn = Turn.Fresh },
            Turn.Emitted(prior.Laid, laid, (prior.Panes, panes), (prior.Pointers.Cursor, cursor), (prior.Keys.Entering, Keys.Entering), (prior.Keys.Pane, Keys.Pane), wake));
    }

    private HashSet<LiveState> Active(StageLayout laid) {
        HitMap map = laid.Map;
        return toHashSet(
            (Pointers.Hover.Head.Filter(path => map.Node(path).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))).ToSeq()
                + laid.Frames.Choose(frame => laid.Trees.Find(frame.Pane)).Bind(static tree => tree.Highlighted)).Map(static path => new LiveState(path, StyleState.Hovered))
            + Pointers.Pressed.Map(static path => new LiveState(path, StyleState.Pressed)).ToSeq()
            + toSeq(Turn.Busy).Map(static path => new LiveState(path, StyleState.Busy))
            + Pointers.Part.Filter(static part => part.Press.Dragged.IsSome).Map(static part => new LiveState(part.Owner, StyleState.Dragged)).ToSeq()
            + Keys.Focus.Filter(focus => focus.Traversed && laid.Stage.Activity == Activity.Active).Map(static focus => new LiveState(focus.Node, StyleState.Focused)).ToSeq()
            + (laid.Stage.Activity == Activity.Inactive) switch {
                true => laid.Frames.Map(static frame => new LiveState(Seq(frame.Pane), StyleState.Inactive)),
                false => [],
            });
    }

    private HashSet<LiveState> Within(StageLayout laid) {
        HitMap map = laid.Map;
        return toHashSet(Pointers.Rejected(map).Map(static refused => new LiveState(refused.Node, StyleState.Refused)).ToSeq()
            + (Pointers.Hover.Head.Map(static path => new LiveState(path, StyleState.HoverWithin)).ToSeq()
                + Keys.Focus.Filter(_ => laid.Stage.Activity == Activity.Active).Map(static focus => new LiveState(focus.Node, StyleState.FocusWithin)).ToSeq())
            .Bind(held => held.Path.Inits
                .Filter(prefix => map.Node(prefix).Exists(static layout => layout.View.Style.Role.IsSome))
                .Map(prefix => held with { Path = prefix })));
    }

    // --- [ROUTES]

    private Mount Begun => this with { Turn = Turn.Empty };

    private Mount Handled => this with { Turn = Turn with { Taken = true } };

    private Mount WithEffects(Seq<IO<Unit>> effects) => this with { Turn = Turn with { Effects = Turn.Effects + effects } };

    private Mount Ran(Option<Seq<Key>> node, Seq<IO<Unit>> effects)
        => node.Filter(_ => !effects.IsEmpty).Map(path => this with { Turn = Turn with { Busy = Turn.Busy.TryAdd(path) } }).IfNone(this).WithEffects(effects);

    private Mount Requested(PaneChange change) => this with { Turn = Turn with { Changes = Turn.Changes.Add(change) } };

    private Mount Lifting(IO<PaneChange> change) => this with { Turn = Turn with { Lifted = Turn.Lifted.Add(change) } };

    private Mount Told(Key pane, AccessibilityNotice notice) => this with { Turn = Turn.Told(pane, notice) };

    private Mount Arranging((StageLayout Next, Turn Turn) step) => this with { Laid = step.Next, Turn = Turn.Combine(step.Turn) };

    private Mount Routed((Pointers Next, Seq<IO<Unit>> Effects) step) => (this with { Pointers = step.Next }).WithEffects(step.Effects);

    private Mount Then(Func<Mount, Mount> next) {
        Mount after = next(this with { Turn = Turn.Fresh });
        return after with { Turn = Turn.Combine(after.Turn) };
    }
}
