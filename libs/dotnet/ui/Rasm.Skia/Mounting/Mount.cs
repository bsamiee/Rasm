using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaneContent(Key Pane, Place Place, Tier Tier, View Content) {
    public Sizing Height { get; init; } = Sizing.Content;
    public Sizing Width { get; init; } = Sizing.Content;
    public Option<Entrance> Entrance { get; init; }
    public Option<Fraction> WhileHeld { get; init; }
    public bool Captured { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
}

public sealed record MountedPane(Key Pane, PanePlane Plane, SKRect Frame, SKRect Clip, float Opacity, Painting Painting) {
    public Option<Key> Region { get; init; }
    public Seq<BackdropShape> Backdrops { get; init; }
    public bool Captured { get; init; }
}

public sealed record Mount {
    public Waits Waits { get; init; } = new();
    public Seq<MountedPane> Panes { get; private init; }
    public Presentation Presentation { get; private init; } = Presentation.Empty;

    internal StageLayout Laid { get; init; }
    internal Pointers Pointers { get; init; } = Pointers.Idle;
    internal Keyboard Keys { get; init; } = Keyboard.Idle;
    private Timers Timers { get; init; } = Timers.Idle;
    internal Dispatch Dispatch { get; init; } = Dispatch.Empty;
    private HashSet<Seq<Key>> Busy { get; init; }

    private Mount(StageLayout laid) => Laid = laid;

    public HashMap<Key, SkiaReason> Unfit => Laid.Unfit;

    public Stage Stage => Laid.Stage;

    public SolvedTheme Theme => Laid.Theme;

    public HashMap<Key, AccessibilityTree> Spoken => Laid.Spoken;

    public Option<Key> Focused => Keys.Focused.Map(static path => (Key)new Key.Path(path));

    internal Seq<IO<Unit>> Released => Keys.Entering.Map(static session => session.Cancelled).ToSeq()
        + Begun.Unheld(Laid.Map).Cancel().Dispatch.Effects
        + Keys.Recording.Map(static recording => recording.Track.Cancelled()).IfNone([])
        + Pointers.Leaving(Laid);

    public Option<Key> Hovered => Pointers.Hover.Head.Map(static path => (Key)new Key.Path(path));

    public Option<Key> Captured => Pointers.Capture.Map(static capture => (Key)new Key.Path(capture.Owner));

    internal Option<Seq<Key>> HelpTarget
        => Pointers.Capture.IsSome ? None : (Keys.Focus.Filter(focus => focus.Traversed && Stage.Activity == Activity.Active)
            .Map(static focus => focus.Node).ToSeq() + Pointers.Hover.Head.ToSeq())
            .Find(path => path.Head.Exists(pane => !Laid.Map.Inert(pane)) && Pointers.Helped(Laid, path).IsSome);

    private HashSet<LiveState> Live(StageLayout laid) => Active(laid).Union(Within(laid));

    // --- [TRANSITIONS]

    public static Mount Over(Stage stage, SolvedTheme theme, FontCollection fonts) => new(new StageLayout(stage, theme, fonts));

    public Fin<(Mount Next, Dispatch Dispatch)> Show(Seq<PaneContent> panes, NodaTime.Duration now)
        => from _ in guard<Error>(toHashSet(panes.Map(static content => content.Pane)).Count == panes.Count,
            () => Fault.Of(SkiaReason.Repeated, panes.Map(static content => content.Pane))).ToFin()
           from arranged in (Begun with { Laid = Laid with { Contents = panes } }).Arranged(now)
           select Completed(arranged, now);

    public (Mount Next, Dispatch Dispatch) Receive(Key pane, InputEvent input, NodaTime.Duration now) {
        NodaTime.Duration at = NodaTime.Duration.Max(now, Laid.LastTick);
        KeyModifiers modifiers = Theme.Host.Modifiers.Normalize(input.Modifiers);
        return Completed(Begun.Dispatched(pane, modifiers == input.Modifiers ? input : input with { Modifiers = modifiers }, at), at);
    }

    public (Mount Next, Dispatch Dispatch) Measured(Stage stage, SolvedTheme theme, NodaTime.Duration now) {
        return Stage == stage && Theme == theme ? (this, Dispatch.Empty) : Rearranged();

        (Mount Next, Dispatch Dispatch) Rearranged() {
            bool reduced = theme.Motion == MotionLevel.None;
            bool resumed = Stage.Activity == Activity.Hidden && stage.Activity != Activity.Hidden;
            StageLayout laid = Laid with { Stage = stage, Theme = theme, Fonts = ReferenceEquals(theme.Host, Theme.Host) ? Laid.Fonts : theme.Host.Fonts };
            Mount staged = Begun with {
                Laid = reduced || resumed ? laid.Revealed : laid,
                Pointers = Pointers with {
                    Coasts = reduced || resumed ? [] : Pointers.Coasts,
                    Flung = reduced ? None : Pointers.Flung,
                },
            };
            Mount settled = Stage.Activity == Activity.Active && stage.Activity != Activity.Active
                ? staged.EndInput(unfocused: false)
                : staged;
            return Completed(settled.Arranged(now, Stage.Bounds.Size != stage.Bounds.Size).IfFail(settled), now);
        }
    }

    public (Mount Next, Dispatch Dispatch) Advance(NodaTime.Duration now) {
        NodaTime.Duration at = NodaTime.Duration.Max(now, Laid.LastTick);
        return Completed(Begun.Elapsed(at), at);
    }

    public (Mount Next, Dispatch Dispatch) Focus(Option<Key> node, NodaTime.Duration now)
        => Completed(Begun.Refocused(node.Bind(Laid.Resolved)), now);

    public (Mount Next, Dispatch Dispatch) Animating(Key pane, HashSet<Key> nodes, NodaTime.Duration now) => Completed(Begun with { Laid = Laid.Animating(pane, nodes) }, now);

    public Option<SKSize> Preferred(Key pane, SKSize offered) => Laid.Preferred(pane, offered);

    public Painting Painted(Key pane, View view, NodaTime.Duration now) => Laid.Painted(pane, view, now);

    internal Fin<Mount> Arranged(NodaTime.Duration now, bool resizing = false)
        => Laid.Arranged(Pointers, Live, NodaTime.Duration.Max(now, Laid.LastTick), resizing).Map(Arranging);

    // --- [COMPLETION]

    private (Mount Next, Dispatch Dispatch) Completed(Mount routed, NodaTime.Duration now) {
        now = NodaTime.Duration.Max(now, Laid.LastTick);
        Mount opened = routed.Opening(this, now);
        Mount revealed = Reveal(opened);
        Mount listed = revealed.Arranging(revealed.Laid.Listing(Laid, revealed.Live, revealed.Pointers.Hover.Head, now));
        Mount measured = ReferenceEquals(listed.Laid, revealed.Laid) ? listed : Reveal(listed);
        Mount sampled = measured with { Laid = measured.Laid.Sampled(now) };
        Mount layered = (sampled with { Keys = sampled.Keys.Pruned(sampled.Laid.Map, Laid.Map) }).Layering(this);
        (Keyboard keys, Seq<IO<Unit>> effects) = layered.Keys.Committed(layered.Laid.Map, layered.Laid.Openings);
        Mount owned = layered.Routed(layered.Pointers.Pruned(layered.Laid.Map, keys.Entering));
        Pointers pointers = owned.Pointers.Hovering(owned.Laid, Laid, Pointers).Nearing(owned.Laid, Laid, Pointers, keys.Focused);
        Seq<IO<Unit>> discarded = Keys.Entering.Filter(old => !keys.Entering.Exists(next => next.Field == old.Field))
            .Map(static session => session.Cancelled).ToSeq();
        Mount tracked = (owned with {
            Keys = keys,
            Pointers = pointers,
            Dispatch = owned.Dispatch with { Effects = discarded + owned.Dispatch.Effects },
        }).WithEffects(effects);
        Option<Seq<Key>> anchor = tracked.HelpTarget;
        Pointers tipped = pointers with {
            Help = pointers.Help.Filter(help => anchor == Some(help.Node)),
            HelpDismissed = pointers.HelpDismissed.Filter(path => anchor == Some(path)),
        };
        Mount settled = tracked with { Pointers = tipped };
        Mount ready = tipped.Help != pointers.Help ? settled.Arranged(now).IfFail(settled) : settled;
        Mount overlaid = Laid.Trees == ready.Laid.Trees && Pointers.Nearest == pointers.Nearest && Pointers.Capture.IsNone && pointers.Capture.IsNone
            ? ready : ready.Arranging(ready.Laid.Overlaid(pointers.Overlays(ready.Laid.Map)));
        return overlaid.WithEffects(pointers.Watching(overlaid.Laid, Laid, Pointers)).Tweening(this, now).Emitted(this, now);

        Mount Reveal(Mount mount)
            => mount.Laid.Trees.Values.ToSeq().Filter(tree => !Laid.Trees.Find(tree.Pane).Exists(was => ReferenceEquals(was, tree)))
                .Fold(mount, (held, tree) => held.Revealing(tree, Laid.Trees.Find(tree.Pane)));
    }

    private Mount Revealing(PaneTree tree, Option<PaneTree> prior) {
        (Reconciliation change, HashSet<Seq<Key>> scrolls) = tree.Revealed(prior);
        return Arranging(Laid.Applied(change)) with {
            Pointers = scrolls.IsEmpty ? Pointers : Pointers.Stopped(path => tree.ScrollerAt(path).Exists(scroller => scrolls.Contains(scroller.Stored))),
        };
    }

    private Mount Opening(Mount prior, NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HitMap was = prior.Laid.Map;
        Seq<OpenedView> triggered = map.Triggers;
        HashMap<Seq<Key>, Option<SKPoint>> kept = Laid.Openings.Open.Filter((path, _) => triggered.Exists(held => held.Anchor == path
            && (held.Delay.IsNone || !Laid.Openings.Hovered.Contains(path) || Laid.Openings.Over(map, held, Pointers.Pointer)
                || (!held.Acts.IsEmpty && Keys.Focused.Exists(focus => held.Holds(focus) || focus.StartsWith(held.Anchor))))));
        Openings openings = Laid.Openings.Kept(kept).Typing(map, Keys.Typing(map, Laid.Openings), prior.Laid.Openings, prior.Keys.Entering);
        Mount opened = this with { Laid = Laid with { Openings = openings } };
        return (openings.Open != prior.Laid.Openings.Open || !ViewComparison.SameReference(openings.Completing, prior.Laid.Openings.Completing)
                || Pointers.Help.Map(static help => help.Node) != prior.Pointers.Help.Map(static help => help.Node)
                || Pointers.Rejected(map) != prior.Pointers.Rejected(was)
                || opened.Laid.Openings.Layers(map).Exists(held => map.Staged(held.Anchor) != was.Staged(held.Anchor))
                || Laid.Contents.Exists(content => content.Place is Place.Beside { Source: var source }
                    && source.Exists(key => Laid.Located(key) != prior.Laid.Located(key)))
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
        Seq<OpenedView> opened = layers.Filter(held => !Laid.Openings.Hovered.Contains(held.Anchor)
            && (!was.Contains(held.Anchor) || prior.Laid.Openings.Hovered.Contains(held.Anchor)));
        Seq<Seq<Key>> closed = toSeq(was).Filter(path => !now.Contains(path));
        bool Completes(OpenedView held) => Laid.Openings.Completing.Exists(completion => completion.Anchor == held.Anchor);
        Option<OpenedView> opening = opened.Filter(held => !Completes(held) && !Keys.Focused.Exists(held.Holds)).Last;
        Option<Focus> entered = opening.Bind(Laid.Order.Entered).Map(static path => new Focus(path));
        Option<Focus> returned = Keys.Focused.Match(
            Some: static _ => Option<Focus>.None,
            None: () => closed.Choose(Laid.Openings.Returns.Find).Filter(focus => map.Speaks(focus.Node)).Head);
        Seq<OpenedView> left = layers.Filter(held => held.Dismisses && !Completes(held) && was.Contains(held.Anchor) && held.Opening.Tier != Tier.Modal
            && prior.Keys.Focused.Exists(held.Holds) && Keys.Focused.Exists(focus => !held.Holds(focus)));
        Mount layered = (this with {
            Laid = Laid with {
                Openings = Laid.Openings with {
                    Returns = Laid.Openings.Returns.RemoveRange(closed).AddOrUpdateRange(opened.Choose(held => (Keys.Focus | prior.Keys.Focus).Map(focus => (held.Anchor, focus)))),
                },
            },
            Keys = Keys.Refocused(entered | returned | Keys.Focus),
        }).Closed(left);
        return entered.Filter(_ => opening.Exists(static held => held.Opening.Trigger is Trigger.Typed))
            .Bind(focus => layered.Edited(map, focus.Node, new Gesture.Perform(InputAction.SelectAll))).IfNone(layered);
    }

    private Mount Tweening(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> was = prior.Active(prior.Laid);
        HashSet<LiveState> active = Active(Laid);
        Option<Seq<Key>> hovered = Pointers.Hover.Head;
        Seq<Seq<Key>> changed = toSeq(was.Union(prior.Within(prior.Laid)).SymmetricExcept(active.Union(Within(Laid)))).Map(static state => state.Path)
            + (hovered == prior.Pointers.Hover.Head ? [] : Seq(hovered, prior.Pointers.Hover.Head).Somes());
        Mount relaid = Arranging(Laid.Relaid(changed.Choose(static path => path.Head).Distinct(), Live, hovered, now));
        Mount toned = relaid.Arranging(relaid.Laid.Faded(prior.Laid, was, active, now));
        Mount faded = toned.Arranging(toned.Laid.Holding(prior.Laid, Pointers.Holding(toned.Laid.Map), now));
        StageLayout shown = ReferenceEquals(Laid.Map, faded.Laid.Map)
            && Laid.Tweens.Transitions == faded.Laid.Tweens.Transitions
            && Laid.Tweens.Transforms == faded.Laid.Tweens.Transforms
            && Laid.Tweens.Planes == faded.Laid.Tweens.Planes
            && Laid.Tweens.Figures == faded.Laid.Tweens.Figures
            && Laid.Tweens.Panes == faded.Laid.Tweens.Panes
            ? faded.Laid : faded.Laid.Sampled(now);
        return faded with { Laid = shown with { LastTick = now }, Timers = Timers.Rearmed(faded, now) };
    }

    private Mount Elapsed(NodaTime.Duration now) {
        HitMap map = Laid.Map;
        HashMap<Seq<Key>, Countdown> expired = Timers.Expiries.Filter(countdown => countdown.Elapsed(now));
        Seq<Seq<Key>> opened = Timers.Hovers.Filter(due => due <= now).Keys.ToSeq();
        Option<Seq<Key>> rested = Due(Timers.Rest);
        Option<Seq<Key>> repeated = Due(Timers.Repeats);
        Option<Seq<Key>> pressing = Due(Timers.Held);
        Option<Seq<Key>> holding = Due(Timers.Holding);
        Mount ticked = (Arranging(Laid.Ticked(now)) with { Timers = Timers.Elapsed(now), Keys = Keys with { Pending = Keys.Pending.Filter(pending => pending.Due > now) } })
            .WithEffects(expired.Keys.ToSeq().Choose(path => map.Node(path).Bind(static layout => layout.View.Behavior.Expires)).Map(static expiry => expiry.Elapsed));
        Mount helped = rested.Bind(node => Pointers.Helped(Laid, node).Map(view => ticked with { Pointers = ticked.Pointers with { Help = Some((node, view)) } })).IfNone(ticked);
        Mount pressed = repeated.Bind(node => map.EnabledPartAt(node).Bind(owner =>
            owner.Part is Part.Press { RepeatAction: { IsSome: true } repeat }
                ? repeat.Map(action => helped.WithEffects([action(owner.Bounds)]).Handled)
                : helped.Performed(map, owner, node, new Gesture.Perform(InputAction.Press)))).IfNone(helped);
        Mount shown = pressing.Bind(anchor => map.Triggers.Find(view => view.Anchor == anchor)).Map(view => pressed.Toggled(map, view, None)).Map(static held => held with {
            Pointers = held.Pointers with { Capture = held.Pointers.Part.Map(static part => (PointerCapture)(part with { Opened = true })) | held.Pointers.Capture },
        }).IfNone(pressed);
        Mount held = holding.Bind(_ => shown.Pointers.Part).Map(part => shown with {
            Pointers = shown.Pointers with { Capture = part with { Rested = true } },
        }).IfNone(shown);
        return (held with { Laid = held.Laid with { Openings = held.Laid.Openings.OpenedByHover(opened) } }).Coasted(now);

        Option<Seq<Key>> Due(Option<(Seq<Key> Node, NodaTime.Duration Due)> timer) => timer.Filter(held => held.Due <= now).Map(static held => held.Node);
    }

    // --- [OUTPUT]

    private (Mount Next, Dispatch Dispatch) Emitted(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> active = Active(Laid);
        Seq<MountedPane> panes = Laid.Mounted(active, Keys.Focus, Pointers, Keys.Entering, now);
        CursorShape cursor = Pointers.Pointing(Laid);
        FrameSchedule schedule = (Laid.Stage.Activity != Activity.Hidden && Theme.Motion != MotionLevel.None
            && (Laid.HasVisibleMotion || Laid.IsFading(now) || !Laid.Clocks.IsEmpty || !Laid.Closing.IsEmpty || !Pointers.Coasts.IsEmpty || !Busy.IsEmpty)) switch {
                true => new FrameSchedule.Frame(),
                false => Timers.Next(Keys),
            };
        Mount next = this with { Panes = panes, Pointers = Pointers with { Cursor = cursor }, Dispatch = Dispatch.Empty };
        Dispatch turn = Dispatch.Notified(prior, next);
        return (next with { Presentation = next.Presenting(prior, turn.Damaged, schedule is FrameSchedule.Frame) }, turn.Emitted(prior, next, schedule));
    }

    private Presentation Presenting(Mount prior, HashMap<Key, Damage> damaged, bool animates) {
        bool shown = Stage.Activity != Activity.Hidden;
        bool revealed = shown && prior.Stage.Activity == Activity.Hidden;
        return new Presentation(Panes.Map(Presented).Strict()) {
            Cursor = Pointers.Cursor,
            Focused = Keys.Pane,
            FocusedElement = Focused,
            Entering = Keys.Entering,
            Animates = animates,
        };

        PresentedPane Presented(MountedPane pane) {
            Option<PresentedPane> was = prior.Presentation.Find(pane.Pane).Filter(held => held.Plane == pane.Plane);
            Option<PaneTree> tree = Laid.Map.Sampled.Find(pane.Pane) | Laid.Trees.Find(pane.Pane);
            Option<PaneTree> live = tree.Filter(_ => Laid.Content(pane.Pane).IsSome);
            bool placed = live.Exists(laid => prior.Laid.Map.Presented(pane.Pane).Exists(before => ReferenceEquals(before, laid)));
            Seq<SKRect> area = damaged.Find(pane.Pane).Bind(damage => tree.Map(laid => damage.Sampled(laid).Areas.Strict())).IfNone([]);
            Option<Painting> held = was.Filter(_ => !revealed).Map(static before => before.Painting);
            bool repaints = shown && !area.IsEmpty;
            return new PresentedPane(pane.Pane, pane.Plane, pane.Frame, held.Filter(_ => !repaints).IfNone(pane.Painting)) {
                Region = pane.Region,
                Clip = pane.Clip,
                Opacity = pane.Opacity,
                Captured = pane.Captured,
                Damage = held.Filter(_ => repaints).Map(since => (since, area)),
                Backdrops = pane.Backdrops,
                Touches = was.Filter(_ => placed).Map(static before => before.Touches).IfNone(() => live.Map(static laid => laid.Touching().Strict()).IfNone([])),
                Controls = tree.Map(static laid => laid.Placed).IfNone([]),
                Spoken = (Laid.Spoken.Find(pane.Pane) | was.Map(static before => before.Spoken)).IfNone(AccessibilityTree.Empty),
            };
        }
    }

    private HashSet<LiveState> Active(StageLayout laid) {
        HitMap map = laid.Map;
        return toHashSet(
            (Pointers.Hover.Head.Filter(path => map.Node(path).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))).ToSeq()
                + laid.Panes.Bind(static pane => pane.Tree.Highlighted)).Map(static path => new LiveState(path, StyleState.Hovered))
            + Pointers.Pressed.Map(static path => new LiveState(path, StyleState.Pressed)).ToSeq()
            + toSeq(Busy).Map(static path => new LiveState(path, StyleState.Busy))
            + Pointers.Part.Filter(static part => part.Press.Dragged.IsSome).Map(static part => new LiveState(part.Owner, StyleState.Dragged)).ToSeq()
            + Keys.Focus.Filter(focus => focus.Traversed && laid.Stage.Activity == Activity.Active).Map(static focus => new LiveState(focus.Node, StyleState.Focused)).ToSeq()
            + (laid.Stage.Activity == Activity.Inactive) switch {
                true => laid.Panes.Map(static pane => new LiveState(Seq(pane.Pane), StyleState.Inactive)),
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

    internal Mount Ran(Option<Seq<Key>> node, Seq<IO<Unit>> effects) => node.Filter(_ => !effects.IsEmpty).Map(path => this with { Busy = Busy.TryAdd(path) }).IfNone(this).WithEffects(effects);

    internal Mount Requested(PaneChange change) => this with { Dispatch = Dispatch with { Changes = Dispatch.Changes.Add(change) } };

    internal Mount Lifting(IO<PaneChange> change) => this with { Dispatch = Dispatch with { Lifted = Dispatch.Lifted.Add(change) } };

    internal Mount Arranging((StageLayout Next, Dispatch Dispatch) step) => this with { Laid = step.Next, Dispatch = Dispatch.Combine(step.Dispatch) };

    internal Mount Routed((Pointers Next, Seq<IO<Unit>> Effects) step) => (this with { Pointers = step.Next }).WithEffects(step.Effects);
}
