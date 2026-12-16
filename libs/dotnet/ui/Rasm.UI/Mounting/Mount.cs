using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaneContent(Key Pane, Place Place, Tier Tier, View Content) {
    public Sizing Height { get; init; } = Sizing.Content;
    public Sizing Width { get; init; } = Sizing.Content;
    public Option<Entrance> Entrance { get; init; }
    public bool Captured { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
}

public sealed record MountedPane(Key Pane, PanePlane Plane, SKRect Frame, SKRect Clip, float Opacity, Painting Painting) {
    public Option<Key> Region { get; init; }
    public Seq<BackdropShape> Backdrops { get; init; }
    public bool Captured { get; init; }
}

public sealed record Mount {

    // --- [STATE]

    private Mount(StageLayout laid) => Laid = laid;

    public Waits Waits { get; init; } = new();
    public Seq<MountedPane> Panes { get; private init; }

    internal StageLayout Laid { get; init; }
    internal Pointers Pointers { get; init; } = Pointers.Idle;
    internal Keyboard Keys { get; init; } = Keyboard.Idle;
    private Timers Timers { get; init; } = Timers.Idle;
    private Dispatch Dispatch { get; init; } = Dispatch.Empty;
    private HashSet<Seq<Key>> Busy { get; init; }

    // --- [DERIVED]

    public Stage Stage => Laid.Stage;

    public SolvedTheme Theme => Laid.Theme;

    public HashMap<Key, AccessibilityTree> Spoken => Laid.Spoken;

    public Option<Key> Focused => Keys.Focused.Map(static path => (Key)new Key.Path(path));

    internal Seq<IO<Unit>> Released => Begun.Unheld(Laid.Map).Cancel().Dispatch.Effects + Keys.Recording.Map(static recording => recording.Track.Cancelled()).IfNone([]);

    public Option<Key> Hovered => Pointers.Hover.Head.Map(static path => (Key)new Key.Path(path));

    public Option<Key> Captured => Pointers.Capture.Map(static capture => (Key)new Key.Path(capture.Owner));

    private HashSet<LiveState> Live(StageLayout laid) => Active(laid).Union(Within(laid));

    // --- [TRANSITIONS]

    public static Mount Over(Stage stage, SolvedTheme theme, Shaping shaping) => new(new StageLayout(stage, theme, shaping));

    public Fin<(Mount Next, Dispatch Dispatch)> Show(Seq<PaneContent> panes, NodaTime.Duration now)
        => from _ in guard<Error>(toHashSet(panes.Map(static content => content.Pane)).Count == panes.Count,
            () => Fault.Of(UIReason.Repeated, panes.Map(static content => content.Pane))).ToFin()
           from arranged in (Begun with { Laid = Laid with { Contents = panes } }).Arranged(now)
           select Completed(arranged, now);

    public (Mount Next, Dispatch Dispatch) Receive(Key pane, InputEvent input, NodaTime.Duration now) => Completed(Begun.Dispatched(pane, input, now), now);

    public (Mount Next, Dispatch Dispatch) Measured(Stage stage, SolvedTheme theme, NodaTime.Duration now) {
        Mount staged = Begun with { Laid = Laid with { Stage = stage, Theme = theme, Shaping = ReferenceEquals(theme.Host, Theme.Host) ? Laid.Shaping : theme.Host.Shaping } };
        Mount settled = (Laid.Stage.Activity, stage.Activity) switch {
            (var was, var next) when was == Activity.Hidden && next != Activity.Hidden
                => staged with {
                    Laid = staged.Laid.Revealed,
                    Pointers = staged.Pointers with { Coasts = [] },
                },
            (var was, var next) when was == Activity.Active && next != Activity.Active
                => (staged with { Keys = staged.Keys with { Pending = None } }).Cancel().Unheld(staged.Laid.Map),
            _ => staged,
        };
        return Completed(settled.Arranged(now).IfFail(settled), now);
    }

    public (Mount Next, Dispatch Dispatch) Advance(NodaTime.Duration now) => Completed(Begun.Elapsed(now), now);

    public (Mount Next, Dispatch Dispatch) Focus(Option<Key> node, NodaTime.Duration now) => Completed(Begun.Refocused(node.Bind(Laid.Resolved)), now);

    public (Mount Next, Dispatch Dispatch) Animating(Key pane, HashSet<Key> nodes, NodaTime.Duration now) => Completed(Begun with { Laid = Laid.Animating(pane, nodes) }, now);

    public Option<SKSize> Preferred(Key pane, SKSize offered) => Laid.Preferred(pane, offered);

    internal Fin<Mount> Arranged(NodaTime.Duration now) => Laid.Arranged(Pointers, Live, now).Map(Arranging);

    // --- [DISPATCH]

    private Mount Dispatched(Key pane, InputEvent input, NodaTime.Duration now)
        => input switch {
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin && pointer.Button == PointerButton.Secondary => Pointed(pane, Some(pointer.At),
                pointer.Modifiers).Performed(pane, new InputEvent.Perform(Act.ShowMenu, new Target.At(pointer.At)) { Modifiers = pointer.Modifiers }),
            InputEvent.Pointer pointer when Pointers.Part.Exists(part => part.Press.Button != pointer.Button) => this,
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin => PointerCapture.Began(Pointed(pane, Some(pointer.At), pointer.Modifiers), pane, pointer, now),
            InputEvent.Pointer pointer when pointer.Phase == EditPhase.Cancel => Cancel(),
            InputEvent.Pointer pointer => Pointers.Capture.Match(
                Some: capture => capture.Moved(this, pane, pointer, now),
                None: () => Pointed(pane, Some(pointer.At), pointer.Modifiers)),
            InputEvent.Hover hover => Pointed(pane, hover.At, hover.Modifiers),
            InputEvent.Scroll scroll => Latch.Received(this, pane, scroll.Phase == EditPhase.Step && scroll.Coasting ? EditPhase.Preview : scroll.Phase, scroll.At,
                new Gesture.Scroll(scroll.At, scroll.Delta) {
                    Modifiers = scroll.Modifiers, Precise = scroll.Precise, IsDirectionInvertedFromDevice = scroll.IsDirectionInvertedFromDevice,
                }, now),
            InputEvent.Magnify magnify => Latch.Received(this, pane, magnify.Phase, magnify.At,
                new Gesture.Magnify(magnify.At, magnify.Amount) { Modifiers = magnify.Modifiers }, now),
            InputEvent.Rotate rotate => Latch.Received(this, pane, rotate.Phase, rotate.At, new Gesture.Rotate(rotate.At, rotate.Radians) { Modifiers = rotate.Modifiers }, now),
            InputEvent.Pressed pressed => Keyed(pane, pressed, now),
            InputEvent.Released released => Unpressed(released),
            InputEvent.Composed composed => Typed(new Gesture.Composing(composed.Marked, composed.Caret) { Modifiers = composed.Modifiers }),
            InputEvent.Inserted inserted => (Keys.Entering.IsSome ? Option<Mount>.None : Numbered(inserted.Text, inserted.Modifiers, now))
                .IfNone(() => Typed(new Gesture.Typed(inserted.Text, inserted.Replaced) { Modifiers = inserted.Modifiers })),
            InputEvent.Unfocused => (this with { Keys = Keys with { Focus = None, Entering = None, Pending = None } }).Unheld(Laid.Map).Cancel(),
            InputEvent.Drop drop => Pointed(pane, Some(drop.At), drop.Modifiers).Dropped(pane, drop),
            InputEvent.Perform perform => (perform.Act == Act.Cancel && Pointers.Capture.IsSome) switch {
                true => Routed(Pointers.Uncaptured),
                false => Performed(pane, perform),
            },
            InputEvent.Pasted pasted => Pasted(pasted.Transfer),
            InputEvent.Picked picked => (from path in Laid.Resolved(picked.Field)
                                         from owner in Laid.Map.PartAt(path)
                                         from browse in Optional(owner.Part as Part.Browse)
                                         select WithEffects(picked.Path.Map(browse.Chosen).ToSeq()).Handled).IfNone(this),
        };

    private Mount Performed(Key pane, InputEvent.Perform perform) => Targeted(pane, perform).IfNone(this);

    private Mount Cancel() {
        Mount free = Routed(Pointers.Uncaptured);
        return free.Routed(free.Pointers.Unlatched);
    }

    internal Mount Pointed(Key pane, Option<SKPoint> at, KeyModifiers modifiers) {
        Mount held = Remodified(modifiers);
        return held with { Pointers = held.Pointers.Pointed(at.Map(point => (pane, point))) };
    }

    internal Mount Changed(Reconciliation next)
        => Laid.Trees.Find(next.Tree.Pane).Exists(held => ReferenceEquals(held, next.Tree)) switch {
            true => this,
            false => Arranging(Laid.Applied(next)).Handled,
        };

    internal Mount Replied(Reply reply, Func<Mount, Option<Track>, Mount> routed)
        => routed(this with { Keys = Keys.Entered(reply.Track) }, reply.Track).WithEffects(reply.Effects).Handled;

    internal Option<Mount> Performed(HitMap map, PartOwner owner, Seq<Key> over, Gesture gesture)
        => (owner.Part, gesture) switch {
            (Part.Browse browse, Gesture.Perform { Act.Activates: true }) => owner.Path.Head.Map(pane =>
                Requested(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            (Part, Gesture) => from tree in map.Tree(owner.Path)
                               from reply in Keys.Editing(owner).Performed(gesture, new HitTarget(tree, owner, over))
                               let activated = gesture is Gesture.Perform { Act.Activates: true }
                               let held = (this with { Keys = Keys.Entered(reply.Track) })
                                   .Ran(Some(owner.Path).Filter(_ => activated), reply.Effects)
                                   .Copied(gesture, reply)
                                   .Handled
                               select activated ? held.Closed(held.Laid.Openings.Picked(map, owner.Path)) : held,
        };

    private Mount Copied(Gesture gesture, Reply reply)
        => gesture switch {
            Gesture.Perform { Act: var act } when act == Act.Copy || act == Act.Cut => reply.Track.Bind(static track => track.Lifted)
                .Map(lifted => Lifting(lifted.Map(static PaneChange (transfer) => new PaneChange.Copied(transfer)))).IfNone(this),
            Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => this,
        };

    internal Option<Mount> Chained(HitMap map, Seq<(PartOwner Owner, Seq<Key> Hit)> chain,
        Option<Seq<Key>> over, Act act, Option<SKPoint> at, Func<PartOwner, Seq<Key>, Option<Mount>> ask) {
        Seq<OpenedView> triggered = map.Triggers;
        return over.Bind(target => (from prefix in target.Inits.Rev()
                                    where map.Node(prefix).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))
                                    from held in triggered.Filter(view => view.Anchor == prefix)
                                    where held.Acts.Exists(opens => opens == act)
                                    select (View: held, Depth: prefix.Count)).Head).Match(
            Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth)
                .Choose(link => ask(link.Owner, link.Hit)).Head || Some(Toggled(map, anchored.View, at)),
            None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
    }

    private Mount Dropped(Key pane, InputEvent.Drop drop) {
        (Pointers pointers, Dispatch turn) = Pointers.Dropped(Laid.Map, pane, drop);
        return this with { Pointers = pointers, Dispatch = Dispatch.Combine(turn) };
    }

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
            Target.Element element => Laid.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened)
                .Find(node => node.Key == element.Id).Bind(node => Addressed(map, gesture, node.Path)),
            Target.Surface => perform.Act.SwitchPartially(
                this,
                @default: static (_, _) => Option<Mount>.None,
                next: static held => held.Traversing(None, 1),
                previous: static held => held.Traversing(None, -1)),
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
            || Chained(map, map.Owners(target).Take(1).Map(owner => (Owner: owner, Hit: target)),
                Some(target), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture));

    private Option<Mount> Bubbled(HitMap map, Gesture.Perform gesture)
        => Walked(map, gesture.Act)
            || Keys.Focused.Bind(focus => Chained(map, map.Owners(focus).Map(owner => (Owner: owner, Hit: focus)),
                Some(focus), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture)))
            || Defaulted(map, gesture.Act);

    private Option<Mount> Defaulted(HitMap map, Act act)
        => act.SwitchPartially(
            (Mount: this, Map: map),
            @default: static (held, act) => act.Toward.Bind(toward => held.Mount.Keys.Focused.Bind(focus =>
                held.Mount.Offset(held.Map, focus, scroller => scroller.Navigated(toward))) || held.Mount.Navigated(toward)),
            confirm: static held => held.Mount.Confirmed(held.Map),
            cancel: static held => held.Mount.Laid.Openings.Layers(held.Map).Filter(static view => view.Dismisses).Last.Map(view => held.Mount.Closed([view]).Handled),
            paste: static held => (held.Mount.Keys.Focused.Bind(static focus => focus.Head) | held.Mount.Pointers.Pointer.Map(static at => at.Pane))
                .Map(pane => held.Mount.Requested(new PaneChange.Pasting(pane)).Handled),
            next: static held => held.Mount.Traversing(held.Mount.Keys.Focused, 1),
            previous: static held => held.Mount.Traversing(held.Mount.Keys.Focused, -1));

    private Option<Mount> Confirmed(HitMap map) {
        Seq<OpenedView> layers = Laid.Openings.Layers(map);
        return from pane in (layers.Rev().Find(view => Keys.Focused.Exists(view.Holds)) | layers.Last)
                   .Map(static view => view.Pane) | Keys.Focused.Bind(static focus => focus.Head)
               from tree in map.Tree(Seq(pane))
               from target in tree.Layout.Preorder.Find(layout => layout.Style.Phase.Has(StyleState.Primary) && map.EnabledPartAt(layout.Path).IsSome)
               from pressed in Addressed(map, new Gesture.Perform(Act.Press), target.Path)
               select pressed;
    }

    private Option<Mount> Offset(HitMap map, Seq<Key> target, Func<Scroller, Option<float>> moved)
        => from tree in map.Tree(target)
           from scroller in tree.ScrollerAt(target)
           from value in moved(scroller)
           select Changed(tree.Adjust(scroller.Owner, _ => value));

    private Option<Mount> Navigated(Bearing toward)
        => from focus in Keys.Focused
           from target in Laid.Order.Toward(focus, toward)
           select Traversed(target);

    private Option<Mount> Traversing(Option<Seq<Key>> from, int sign) => Laid.Order.Traversed(Stage, from, sign).Map(Traversed);

    private Mount Traversed(Seq<Key> node) => Refocused(Some(node)).Handled;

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
           select (this with {
               Pointers = Pointers with { Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))) },
               Dispatch = Dispatch.Told(tree.Pane, new AccessibilityNotice.Announced(new Key.Path(focus),
                   Laid.Theme.Host.Format.Culture.TextInfo.Listed(read.Map(static held => held.Spoken)), AccessLive.Polite)),
           }).Handled;

    // --- [FOCUS]

    private Mount Refocused(Option<Seq<Key>> node) => this with { Keys = Keys.Refocused(node.Map(static path => new Focus(path) { Traversed = true })) };

    internal static Option<Focus> Element(HitMap map, Seq<Key> owner, Seq<Key> over)
        => (over.Inits.Rev().TakeWhile(prefix => prefix.Count >= owner.Count).Find(prefix => AccessibilityTree.Presents(map, prefix))
            | map.Node(owner).Bind(layout => (layout.Lead.ToSeq() + layout.Preorder.Map(static held => held.Path))
                .Find(entry => AccessibilityTree.Presents(map, entry) && map.Owner(entry).Exists(held => held.Path == owner)))).Map(static path => new Focus(path));

    // --- [OPENINGS]

    private Mount Toggled(HitMap map, OpenedView view, Option<SKPoint> at) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Toggled(Laid.Openings.Layers(map), view, at);
        Mount focused = next.Open.ContainsKey(view.Anchor) switch {
            true => this with { Keys = Keys.Refocused(Element(map, view.Anchor, view.Anchor) | Keys.Focus) },
            false => this,
        };
        return (focused with { Laid = focused.Laid with { Openings = next } }).WithEffects(dismissed).Handled;
    }

    internal Mount Closed(Seq<OpenedView> closing) {
        (Openings next, Seq<IO<Unit>> dismissed) = Laid.Openings.Closed(closing);
        return (this with { Laid = Laid with { Openings = next } }).WithEffects(dismissed);
    }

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

    // --- [KEYS]

    private Mount Keyed(Key pane, InputEvent.Pressed pressed, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        KeyName key = Shortcut.Canonical(pressed.Key);
        Mount held = Remodified(pressed.Modifiers);
        Mount resting = held with { Keys = held.Keys with { Pending = None } };
        return (held.Keys.Recorded(map, pressed, key).Map(recorded => (held with { Keys = recorded.Next }).WithEffects(recorded.Effects).Handled)
            || (key is ConsoleKey.Escape
                ? resting.Pointers.Capture.IsSome ? Some(resting.Cancel().Handled) : Acted()
                : Followed() || Chorded() || Acted())
            || Keyboard.Numeric(key, Theme.Host.Format.Culture.NumberFormat).Bind(text => resting.Numbered(text, pressed.Modifiers, now))).IfNone(resting);

        Option<Mount> Acted()
            => Act.Of(key, pressed.Modifiers).Bind(act => resting.Targeted(pane, new InputEvent.Perform(act, new Target.Focused()) { Modifiers = pressed.Modifiers }));

        Option<Mount> Followed()
            => from pending in held.Keys.Pending
               where now < pending.Due && pending.Next.Struck(key, pressed.Modifiers)
               from performed in resting.Addressed(map, new Gesture.Perform(Act.Press), pending.Node)
               select performed;

        Option<Mount> Chorded()
            => resting.Keys.Chorded(map, pane, pressed).Bind(bound => bound.Shortcut switch {
                Shortcut.Pressed { Then: { IsSome: true } then } =>
                    then.Map(next => (resting with { Keys = resting.Keys with { Pending = Some((next, bound.Target, now + Waits.Chord)) } }).Handled),
                Shortcut.Pressed => resting.Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
                Shortcut.Held when resting.Keys.Held.ContainsKey(key) || pressed.Repeated => Some(resting.Handled),
                Shortcut.Held => (resting with { Keys = resting.Keys with { Held = resting.Keys.Held.AddOrUpdate(key, bound.Target) } })
                    .Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
            });
    }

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
        HitMap map = Laid.Map;
        return (modifiers is KeyModifiers.None or KeyModifiers.Shift && Keyboard.StartsNumber(text, Theme.Host.Format.Culture.NumberFormat)) switch {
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
                    from typed in next.Refocused(Some(found.Owner.Path))
                        .Performed(opened, found.Owner, found.Owner.Path, new Gesture.Typed(text, Some(range)))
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

    private (Mount Next, Dispatch Dispatch) Completed(Mount routed, NodaTime.Duration now) {
        Mount opened = routed.Opening(this, now);
        Mount revealed = opened.Laid.Trees.Values.ToSeq().Filter(tree => !Laid.Trees.Find(tree.Pane).Exists(was => ReferenceEquals(was, tree)))
            .Fold(opened, (held, tree) => held.Arranging(held.Laid.Applied(tree.Revealed(Laid.Trees.Find(tree.Pane)))));
        Mount listed = revealed.Arranging(revealed.Laid.Listing(Laid, revealed.Live));
        Mount layered = (listed.Routed(listed.Pointers.Pruned(listed.Laid.Map)) with { Keys = listed.Keys.Pruned(listed.Laid.Map, Laid.Map) }).Layering(this);
        (Keyboard keys, Seq<IO<Unit>> effects) = layered.Keys.Committed;
        Pointers pointers = layered.Pointers.Hovering(layered.Laid, Laid, Pointers).Nearing(layered.Laid, Laid, Pointers);
        Mount tracked = (layered with { Keys = keys, Pointers = pointers }).WithEffects(effects);
        Mount overlaid = Laid.Trees == tracked.Laid.Trees && Pointers.Nearest == pointers.Nearest && Pointers.Capture.IsNone && pointers.Capture.IsNone
            ? tracked : tracked.Arranging(tracked.Laid.Overlaid(pointers.Overlays(tracked.Laid.Map)));
        return overlaid.WithEffects(pointers.Watching(overlaid.Laid, Laid, Pointers)).Tweening(this, now).Emitted(this, now);
    }

    private Mount Opening(Mount prior, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HitMap was = prior.Laid.Map;
        Seq<OpenedView> triggered = map.Triggers;
        HashMap<Seq<Key>, Option<SKPoint>> kept = Laid.Openings.Open.Filter((path, _) => triggered.Exists(held => held.Anchor == path
            && (held.Delay.IsNone || Laid.Openings.Over(map, held, Pointers.Pointer)
                || (!held.Acts.IsEmpty && Keys.Focused.Exists(focus => held.Holds(focus) || focus.StartsWith(held.Anchor))))));
        Mount opened = this with { Laid = Laid with { Openings = Laid.Openings with { Open = kept } } };
        return (kept != prior.Laid.Openings.Open
                || Pointers.Help.Map(static help => help.Node) != prior.Pointers.Help.Map(static help => help.Node)
                || Pointers.Rejected(map) != prior.Pointers.Rejected(was)
                || opened.Laid.Openings.Layers(map).Exists(held => map.Staged(held.Anchor) != was.Staged(held.Anchor))
                || (Laid.Contents.Exists(static content => content.Place is Place.Pointer)
                    && (Pointers.Pointer != prior.Pointers.Pointer || Laid.Stage.Moving != prior.Laid.Stage.Moving
                        || Pointers.Capture.IsSome != prior.Pointers.Capture.IsSome))) switch {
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
            .Bind(Laid.Order.Entered).Map(static path => new Focus(path));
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
        }).Closed(left);
    }

    private Mount Tweening(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> was = prior.Active(prior.Laid);
        HashSet<LiveState> active = Active(Laid);
        Mount relaid = Arranging(Laid.Relaid(toSeq(was.Union(prior.Within(prior.Laid)).SymmetricExcept(active.Union(Within(Laid))))
            .Choose(static state => state.Path.Head).Distinct(), Live));
        Mount faded = relaid.Arranging(relaid.Laid.Faded(prior.Laid, was, active, now));
        return faded with { Laid = faded.Laid with { LastTick = now }, Timers = Timers.Rearmed(faded, now) };
    }

    private Mount Elapsed(NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HashMap<Seq<Key>, Countdown> expired = Timers.Expiries.Filter(countdown => countdown.Elapsed(now));
        Seq<Seq<Key>> opened = Timers.Hovers.Filter(due => due <= now).Keys.ToSeq();
        Option<Seq<Key>> rested = Due(Timers.Rest);
        Option<Seq<Key>> repeated = Due(Timers.Repeats);
        Option<Seq<Key>> pressing = Due(Timers.Held);
        Mount ticked = (Arranging(Laid.Ticked(now)) with { Timers = Timers.Elapsed(now), Keys = Keys with { Pending = Keys.Pending.Filter(pending => pending.Due > now) } })
            .WithEffects(expired.Keys.ToSeq().Choose(path => map.Node(path).Bind(static layout => layout.View.Behavior.Expires)).Map(static expiry => expiry.Elapsed));
        Mount helped = rested.Bind(node => Pointers.Helped(map, node).Map(view => ticked with { Pointers = ticked.Pointers with { Help = Some((node, view)) } })).IfNone(ticked);
        Mount pressed = repeated.Bind(node => map.EnabledPartAt(node).Bind(owner => helped.Performed(map, owner, node, new Gesture.Perform(Act.Press)))).IfNone(helped);
        Mount shown = pressing.Bind(anchor => map.Triggers.Find(view => view.Anchor == anchor)).Map(view => pressed.Toggled(map, view, None)).Map(static held => held with {
            Pointers = held.Pointers with { Capture = held.Pointers.Part.Map(static part => (PointerCapture)(part with { Opened = true })) | held.Pointers.Capture },
        }).IfNone(pressed);
        Openings openings = shown.Laid.Openings;
        HashMap<Seq<Key>, Option<SKPoint>> open = opened.Fold(openings.Open, static (held, path) => held.TryAdd(path, None));
        return (shown with { Laid = shown.Laid with { Openings = openings with { Open = open } } }).Coasted(now);

        Option<Seq<Key>> Due(Option<(Seq<Key> Node, NodaTime.Duration Due)> timer) => timer.Filter(held => held.Due <= now).Map(static held => held.Node);
    }

    // --- [OUTPUT]

    private (Mount Next, Dispatch Dispatch) Emitted(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> active = Active(Laid);
        Seq<MountedPane> panes = (Laid.Frames + Laid.Closing.Values.ToSeq())
            .Choose(frame => Laid.Trees.Find(frame.Pane).Map(tree => Laid.Mounted(frame, tree, active, Keys.Focus, Pointers, Keys.Entering, now))).Strict();
        StageLayout laid = Laid with { Spoken = Laid.Spoken.Filter((pane, _) => Laid.Frames.Exists(frame => frame.Pane == pane)) };
        CursorShape cursor = Pointers.Pointing(Laid, Keys.Modifiers);
        Wake wake = (Laid.Stage.Activity != Activity.Hidden && (Laid.Tweens.Running || !Laid.Clocks.IsEmpty
            || !Laid.Closing.IsEmpty || !Pointers.Coasts.IsEmpty || !Busy.IsEmpty)) switch {
                true => new Wake.Frame(),
                false => Timers.Next(Keys),
            };
        Mount next = this with { Panes = panes, Laid = laid, Pointers = Pointers with { Cursor = cursor }, Dispatch = Dispatch.Empty };
        return (next, Dispatch.Notified(prior, next).Emitted(prior, next, wake));
    }

    private HashSet<LiveState> Active(StageLayout laid) {
        HitMap map = laid.Map;
        return toHashSet(
            (Pointers.Hover.Head.Filter(path => map.Node(path).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))).ToSeq()
                + laid.Frames.Choose(frame => laid.Trees.Find(frame.Pane)).Bind(static tree => tree.Highlighted)).Map(static path => new LiveState(path, StyleState.Hovered))
            + Pointers.Pressed.Map(static path => new LiveState(path, StyleState.Pressed)).ToSeq()
            + toSeq(Busy).Map(static path => new LiveState(path, StyleState.Busy))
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

    private Mount Begun => this with { Busy = [] };

    internal Mount Handled => this with { Dispatch = Dispatch with { Taken = true } };

    internal Mount WithEffects(Seq<IO<Unit>> effects) => this with { Dispatch = Dispatch with { Effects = Dispatch.Effects + effects } };

    internal Mount Ran(Option<Seq<Key>> node, Seq<IO<Unit>> effects)
        => node.Filter(_ => !effects.IsEmpty).Map(path => this with { Busy = Busy.TryAdd(path) }).IfNone(this).WithEffects(effects);

    internal Mount Requested(PaneChange change) => this with { Dispatch = Dispatch with { Changes = Dispatch.Changes.Add(change) } };

    internal Mount Lifting(IO<PaneChange> change) => this with { Dispatch = Dispatch with { Lifted = Dispatch.Lifted.Add(change) } };

    private Mount Arranging((StageLayout Next, Dispatch Dispatch) step) => this with { Laid = step.Next, Dispatch = Dispatch.Combine(step.Dispatch) };

    internal Mount Routed((Pointers Next, Seq<IO<Unit>> Effects) step) => (this with { Pointers = step.Next }).WithEffects(step.Effects);
}
