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
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaneContent(Key Pane, Place Place, Tier Tier, View Content) {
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

public sealed record Output(Seq<PaneChange> Changes, Seq<IO<Unit>> Effects, Wake Wake) : Monoid<Output> {
    public static Output Empty { get; } = new([], [], new Wake.Event());

    public bool Taken { get; init; }
    public Seq<IO<PaneChange>> Lifted { get; init; }

    public Output Combine(Output rhs)
        => new(Changes + rhs.Changes, Effects + rhs.Effects, (Wake, rhs.Wake) switch {
            (Wake.Frame, Wake) or (Wake, Wake.Frame) => new Wake.Frame(),
            (Wake.At first, Wake.At second) => new Wake.At(NodaTime.Duration.Min(first.Due, second.Due)),
            (Wake.At first, Wake.Event) => first,
            (Wake.Event, Wake.At second) => second,
            (Wake.Event, Wake.Event) => new Wake.Event(),
        }) { Taken = Taken || rhs.Taken, Lifted = Lifted + rhs.Lifted };
}

public closed record Wake {
    public sealed record Event : Wake;

    public sealed record Frame : Wake;

    public sealed record At(NodaTime.Duration Due) : Wake;
}

public sealed record Waits {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Chord { get; init; } = NodaTime.Duration.FromSeconds(2);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public (NodaTime.Duration Least, NodaTime.Duration Each) Reading { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));
}

internal sealed record Countdown(NodaTime.Duration Left, Option<NodaTime.Duration> Since) {
    internal static Countdown Expired { get; } = new(NodaTime.Duration.Zero, None);

    internal Option<NodaTime.Duration> Deadline => Since.Map(since => since + Left);

    internal bool Elapsed(NodaTime.Duration now) => Deadline.Exists(deadline => deadline <= now);

    internal Countdown Held(bool held, NodaTime.Duration now)
        => Deadline.Map(deadline => deadline - now).Match(
            Some: left => (held, left > NodaTime.Duration.Zero) switch {
                (true, true) => new Countdown(left, None),
                _ => this,
            },
            None: () => (held, Left > NodaTime.Duration.Zero) switch {
                (false, true) => Started(Left, now),
                _ => this,
            });

    internal static Countdown Started(NodaTime.Duration left, NodaTime.Duration now) => new(left, Some(now));
}

internal sealed record Timers {
    internal static Timers Idle { get; } = new();

    internal HashMap<Seq<Key>, Countdown> Expiries { get; init; }
    internal HashMap<Seq<Key>, Countdown> Hovers { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Rest { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Repeats { get; init; }
    internal Option<(Seq<Key> Node, Countdown Countdown)> Held { get; init; }
    internal Option<Countdown> Chord { get; init; }

    internal Option<NodaTime.Duration> Due
        => (toSeq(Expiries.Values) + toSeq(Hovers.Values) + Rest.Map(static held => held.Countdown).ToSeq() + Repeats.Map(static held => held.Countdown).ToSeq() + Held.Map(static held => held.Countdown).ToSeq() + Chord.ToSeq())
            .Choose(static countdown => countdown.Deadline)
            .Min<Seq, NodaTime.Duration>();

    internal Timers Rearmed(HitMap map, Option<(Key Pane, SKPoint At)> pointer, HashMap<Seq<Key>, NodaTime.Duration> hovering,
        Option<(Seq<Key> Node, NodaTime.Duration Wait)> resting, Option<(Seq<Key> Node, NodaTime.Duration Wait)> repeating, Option<(Seq<Key> Node, NodaTime.Duration Wait)> holding,
        Option<NodaTime.Duration> chord, NodaTime.Duration now)
        => this with {
            Expiries = toHashMap(map.Panes.Bind(static pane => pane.Tree.Expiring.Map(layout => (Tree: pane.Tree, Layout: layout))).Choose(held => held.Layout.View.Behavior.Expires.Map(expiry => (held.Layout.Path,
                Expiries.Find(held.Layout.Path).IfNone(() => Countdown.Started(expiry.Lifetime, now))
                    .Held(held: pointer.Exists(at => at.Pane == held.Tree.Pane && held.Tree.Visible(held.Layout.Path).Exists(shown => shown.Contains(at.At))), now))))),
            Hovers = hovering.Map((path, delay) => Hovers.Find(path).IfNone(() => Countdown.Started(delay, now))),
            Rest = Armed(Rest, resting, now),
            Repeats = Armed(Repeats, repeating, now),
            Held = Armed(Held, holding, now),
            Chord = chord.Map(static due => new Countdown(NodaTime.Duration.Zero, Some(due))),
        };

    private static Option<(Seq<Key> Node, Countdown Countdown)> Armed(Option<(Seq<Key> Node, Countdown Countdown)> held, Option<(Seq<Key> Node, NodaTime.Duration Wait)> wanted, NodaTime.Duration now)
        => wanted.Map(next => held.Filter(kept => kept.Node == next.Node).IfNone(() => (next.Node, Countdown.Started(next.Wait, now))));
}

public sealed record Mount {

    // --- [STATE]

    private static readonly Key s_scrim = new Key.Named("scrim");
    private static readonly Key s_help = new Key.Named("help");
    private static readonly Key s_refusal = new Key.Named("refusal");
    private static readonly Key s_flight = new Key.Named("flight");
    private static readonly Seq<Func<Mount, Mount, NodaTime.Duration, Mount>> s_steps = [
        static (next, prior, now) => next.Opening(prior, now),
        static (next, prior, _) => next.Revealing(prior),
        static (next, prior, _) => next.Listing(prior),
        static (next, prior, _) => next.Pruning(prior),
        static (next, prior, _) => next.Layering(prior),
        static (next, _, _) => next.Committing(),
        static (next, prior, _) => next.Hovering(prior),
        static (next, prior, _) => next.Nearing(prior),
        static (next, prior, _) => next.Fragmenting(prior),
        static (next, prior, _) => next.Watching(prior),
        static (next, prior, now) => next.Tweening(prior, now),
    ];

    private Mount(Stage stage, SolvedTheme theme, Shaping shaping) => (Stage, Theme, Shaping) = (stage, theme, shaping);

    public Waits Waits { get; init; } = new();
    public Stage Stage { get; private init; }
    public SolvedTheme Theme { get; private init; }
    public Seq<MountedPane> Panes { get; private init; }
    public HashMap<Key, AccessibilityTree> Spoken { get; private init; }

    private Shaping Shaping { get; }
    private Seq<PaneContent> Contents { get; init; }
    private HashMap<Key, PaneContent> Asked { get; init; }
    private HashMap<Key, PaneTree> Trees { get; init; }
    private Seq<PaneFrame> Frames { get; init; }
    private HashMap<Key, PaneFrame> Closing { get; init; }
    private Openings Openings { get; init; } = Openings.Idle;
    private Routing Routing { get; init; } = Routing.Idle;
    private Seq<Seq<Key>> Hover { get; init; }
    private Option<Nearest> Nearest { get; init; }
    private Tweens Tweens { get; init; } = Tweens.Idle;
    private Timers Timers { get; init; } = Timers.Idle;
    private Option<(Seq<Key> Node, View Content)> Help { get; init; }
    private Option<(Seq<Key> Node, Error Reason)> Refusal { get; init; }
    private Option<TextSession> Entering { get; init; }
    private HashSet<Seq<Key>> Animated { get; init; }
    private HashSet<Seq<Key>> Busy { get; init; }
    private HashMap<Key, Seq<Key>> Flights { get; init; }
    private HashMap<Seq<Key>, (float From, float Distance, NodaTime.Duration Start, TimingCurve Curve)> Coasts { get; init; }
    private Option<(Seq<Key> Owner, float Velocity, NodaTime.Duration At)> Flung { get; init; }
    private NodaTime.Duration LastTick { get; init; }
    private CursorShape Cursor { get; init; } = CursorShape.Default;
    private Output Turn { get; init; } = Output.Empty;
    private HashMap<Key, Damage> Damaged { get; init; }
    private HashMap<Key, Seq<AccessibilityNotice>> Noticed { get; init; }

    // --- [DERIVED]

    public Option<Key> Focused => FocusedPath.Map(static path => (Key)new Key.Path(path));

    public Option<Key> Hovered => Hover.Head.Map(static path => (Key)new Key.Path(path));

    public Option<Key> Captured => Routing.Capture.Map(static capture => (Key)new Key.Path(capture.Owner));

    private Option<Seq<Key>> FocusedPath => Routing.Focus.Map(static focus => focus.Node);

    private Option<Key> KeyPane => Entering.Map(static session => session.Pane) | Routing.Focus.Filter(static focus => focus.Traversed).Bind(static focus => focus.Node.Head);

    private HitMap Map => new(Frames.Rev().Choose(frame => Trees.Find(frame.Pane).Map(tree => (frame, tree))));

    private FocusOrder Order => FocusOrder.Of(Frames.Choose(frame => Spoken.Find(frame.Pane).Map(tree => (frame, tree))));

    private bool Cycles => Stage.Window || !Frames.Exists(static frame => frame.Plane == PanePlane.Docked);

    // --- [TRANSITIONS]

    public static Mount Over(Stage stage, SolvedTheme theme, Shaping shaping) => new(stage, theme, shaping);

    public Fin<(Mount Next, Output Output)> Show(Seq<PaneContent> panes, NodaTime.Duration now)
        => from _ in guard<Error>(toHashSet(panes.Map(static content => content.Pane)).Count == panes.Count, () => Fault.Of(UIReason.Repeated, panes.Map(static content => content.Pane))).ToFin()
           from arranged in (Begun with { Contents = panes }).Arranged(now)
           select Completed(arranged, now);

    public (Mount Next, Output Output) Receive(Key pane, InputEvent input, NodaTime.Duration now) => Completed(Begun.Dispatched(pane, input, now), now);

    public (Mount Next, Output Output) Measured(Stage stage, SolvedTheme theme, NodaTime.Duration now) {
        Mount staged = Begun with { Stage = stage, Theme = theme };
        Mount settled = (Stage.Activity, stage.Activity) switch {
            (var was, var next) when was == Activity.Hidden && next != Activity.Hidden
                => staged with { Tweens = Tweens.Idle, Closing = [], Trees = Trees.RemoveRange(Closing.Keys), Flights = [], Coasts = [] },
            (var was, var next) when was == Activity.Active && next != Activity.Active
                => staged.Cancel().Then(static held => (held with { Routing = held.Routing with { Pending = None } }).Unheld(held.Map)),
            _ => staged,
        };
        return Completed(settled.Arranged(now).IfFail(settled), now);
    }

    public (Mount Next, Output Output) Advance(NodaTime.Duration now) => Completed(Begun.Elapsed(now), now);

    public (Mount Next, Output Output) Focus(Option<Key> node, NodaTime.Duration now)
        => Completed(Begun.Refocused(node.Bind(Resolved).Bind(path => Focusing(Some(path), traversed: true))), now);

    public (Mount Next, Output Output) Animating(Key pane, HashSet<Key> nodes, NodaTime.Duration now)
        => Completed(Begun with {
            Animated = Animated.Filter(path => path.Head != Some(pane))
                .Union(Trees.Find(pane).Map(tree => toHashSet(tree.Index.Keys.Filter(path => nodes.Exists(node => Named(path, node))))).IfNone([])),
        }, now);

    public Option<SKSize> Preferred(Key pane, SKSize offered) => Trees.Find(pane).Map(tree => tree.Preferred(offered));

    // --- [ARRANGEMENT]

    private Fin<Mount> Arranged(NodaTime.Duration now) => Arranged(Wanted(Map), now);

    private Fin<Mount> Arranged(Seq<PaneContent> asked, NodaTime.Duration now)
        => Laid(asked, now).Bind(laid => laid.Wanted(laid.Map) switch {
            var wanted when wanted.Map(static content => content.Pane) == asked.Map(static content => content.Pane) => Fin<Mount>.Succ(laid),
            var wanted => laid.Arranged(wanted, now),
        });

    private Seq<PaneContent> Wanted(HitMap map)
        => (Contents.Filter(content => content.Place is not Place.Pointer || (!Stage.Moving && Routing.Capture.IsNone && Routing.Pointer.IsSome))
            + Help.Map(help => new PaneContent(s_help, new Place.Beside(Some(s_help)), Tier.Tag, help.Content)).ToSeq()
            + Refusal.Map(refusal => new PaneContent(s_refusal, new Place.Beside(Some(s_refusal)), Tier.Tag,
                new View.Text(refusal.Reason.Message) { Style = Style.None with { States = [StyleState.Refused] } })).ToSeq()
            + Openings.Panes(map, Stage))
            .Bind(content => (content.Tier == Tier.Modal) switch {
                true => Seq(Scrim(content.Pane), content),
                false => Seq(content),
            });

    private static PaneContent Scrim(Key pane)
        => new(s_scrim.Under(pane), new Place.Floating(UnitPoint.Center) { Region = Region.Stage }, Tier.Body,
            new View.Layers { Style = new Style(StyleRole.Scrim), Sizing = new BoxSizing(Sizing.Fill, Sizing.Fill) }) {
            Width = Sizing.Fill,
            Entrance = Some<Entrance>(new Entrance.Fade()),
        };

    private Fin<Mount> Laid(Seq<PaneContent> asked, NodaTime.Duration now) {
        HitMap map = Map;
        Seq<OpenedView> views = Openings.Layers(map);
        HashMap<Key, PaneContent> byPane = toHashMap(asked.Map(static content => (content.Pane, content)));
        (Seq<PaneFrame> frames, _) = PaneLayout.Of(Stage, Theme, Theme.Host.Format.Culture, asked.Map(content => Asking(map, views, content)));
        return frames.Choose(frame => byPane.Find(frame.Pane).Map(content => Keyed(frame, content)))
            .Traverse(held => Reconciled(held.Frame, held.Content).Map(laid => (held.Frame, held.Content, Laid: laid)))
            .As()
            .Map(laid => Framed(map, laid, now));
    }

    private PaneAsk Asking(HitMap map, Seq<OpenedView> views, PaneContent content) {
        PaneAsk ask = new(content.Pane, content.Place, content.Tier, content.Width, width => Fitted(content, width)) { Source = Source(map, views, content) };
        PaneAsk opened = views.Find(view => view.Pane == content.Pane).Match(
            Some: view => ask with { Side = view.Opening.Side, Flips = view.Opening.Flips, Gap = view.Opening.Gap },
            None: () => ask);
        return Routing.Grip.Filter(grip => grip.Owner.Head == Some(content.Pane)).Match(
            Some: grip => opened with { Moved = grip.At, Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new Length.Points(width))).IfNone(opened.Width) },
            None: () => opened);
    }

    private Option<SKRect> Source(HitMap map, Seq<OpenedView> views, PaneContent content)
        => views.Find(view => view.Pane == content.Pane).Bind(view => Openings.Open.Find(view.Anchor).Flatten().Map(static point => SKRect.Create(point, SKSize.Empty)) | map.Staged(view.Anchor))
            | Help.Filter(_ => content.Pane == s_help).Bind(help => map.Staged(help.Node))
            | Refusal.Filter(_ => content.Pane == s_refusal).Bind(refusal => map.Staged(refusal.Node))
            | content.Place switch {
                Place.Beside { Source: var source } => source.Bind(key => Located(map, key)),
                Place.Pointer => Routing.Pointer.Bind(at => map.Frame(at.Pane).Map(frame => SKRect.Create(frame.Frame.Location + at.At, SKSize.Empty))),
                Place.Panel or Place.Floating or Place.Modal => None,
            };

    private SKSize Fitted(PaneContent content, float width) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        LayoutPass pass = Pass(prior, content, width);
        Cascade root = Cascade.Root(Theme, prior.Map(static tree => tree.Colors).IfNone(() => Theme.Over(content.Tier, None)), content.Tier);
        return Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(content.Pane), content.Content, prior.Map(static tree => tree.Layout)), new SKSize(width, Stage.Bounds.Height));
    }

    private Fin<Reconciliation> Reconciled(PaneFrame frame, PaneContent content) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        return Reconciliation.Of(prior, content, Cascade.Root(Theme, Theme.Over(content.Tier, Beneath(frame.Frame)), content.Tier), frame.Frame.Size, Pass(prior, content, frame.Frame.Width));
    }

    private LayoutPass Pass(Option<PaneTree> prior, PaneContent content, float width)
        => prior.Fold(
            new LayoutPass(
                [],
                Active().Filter(state => state.Path.Head == Some(content.Pane))
                    .Fold(HashMap<Seq<Key>, HashSet<StyleState>>(), static (held, state) => held.AddOrUpdate(state.Path, tones => tones.TryAdd(state.Tone), () => HashSet(state.Tone))),
                Shaping,
                Theme.Host.Format,
                content.Tier,
                width),
            static (pass, tree) => pass with { Prior = tree.Index, Shown = tree.Shown });

    private Option<(Unicolour Darkest, Unicolour Lightest)> Beneath(SKRect frame) {
        Seq<(Unicolour Darkest, Unicolour Lightest)> under = Stage.Regions.Filter(region => region.Frame.IntersectsWith(frame)).Choose(static region => region.Beneath).Strict();
        return under.Head.Map(first => under.Tail.Fold(first, static (held, next) => (
            next.Darkest.Oklab.L < held.Darkest.Oklab.L ? next.Darkest : held.Darkest,
            next.Lightest.Oklab.L > held.Lightest.Oklab.L ? next.Lightest : held.Lightest)));
    }

    private static (PaneFrame Frame, PaneContent Content) Keyed(PaneFrame frame, PaneContent content)
        => frame.Region.Filter(_ => content.Place is Place.Floating { Region: var spread } && spread == Region.Each).Match(
            Some: region => (frame with { Pane = region.Under(content.Pane) }, content with { Pane = region.Under(content.Pane) }),
            None: () => (frame, content));

    private Mount Framed(HitMap map, Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid, NodaTime.Duration now) {
        HashMap<Key, PaneTree> trees = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Tree)));
        HashMap<Key, PaneFrame> leaving = toHashMap(Frames.Filter(frame => !trees.ContainsKey(frame.Pane)).Map(static frame => (frame.Pane, frame)));
        Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> flights = Flying(trees, laid);
        Tweens entered = laid.Fold(Tweens, (held, pane) => Trees.Find(pane.Frame.Pane).Match(
            Some: prior => held.Started(Some(prior), pane.Laid.Tree, now).Restyled(prior, pane.Laid.Tree, now),
            None: () => held).Moved(
                pane.Frame.Pane,
                Frames.Find(frame => frame.Pane == pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now))
                    | Closing.Find(pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now))
                    | Entered(map, pane.Frame, pane.Content, pane.Laid.Tree.Layout),
                new Tween(pane.Frame.Frame, Fraction.MaxValue),
                (Frames.Exists(frame => frame.Pane == pane.Frame.Pane) || Closing.ContainsKey(pane.Frame.Pane), Thrown(pane.Content), Routing.Grip.Exists(grip => grip.Owner.Head == Some(pane.Frame.Pane))) switch {
                    (_, _, true) => new TimingCurve.Instant(),
                    (true, true, false) => Tweens.Timed(pane.Laid.Tree.Layout).Throw,
                    (true, false, false) => Tweens.Timed(pane.Laid.Tree.Layout).Move,
                    (false, _, false) => Curve(pane.Content, pane.Frame, pane.Laid.Tree.Layout),
                },
                now));
        Tweens tweens = flights.Fold(toSeq(leaving.Values).Fold(entered, (held, frame) => Trees.Find(frame.Pane).Match(
                Some: tree => held.Closing(tree, Asked.Find(frame.Pane).Map(content => Entered(map, frame, content, tree.Layout)).IfNone(new Tween(frame.Frame, Fraction.MinValue)),
                    Asked.Find(frame.Pane).Map(content => Curve(content, frame, tree.Layout)).IfNone(() => Tweens.Timed(tree.Layout).Fade), now),
                None: () => held)),
            (held, flight) => held.Flying(flight.Pane, flight.Left, new Tween(flight.From, Fraction.MaxValue), new Tween(flight.To, Fraction.MaxValue), flight.Curve, now));
        return (this with {
            Trees = trees.AddOrUpdateRange(Trees.Filter((pane, _) => leaving.ContainsKey(pane) || Closing.ContainsKey(pane)).Filter((pane, _) => !trees.ContainsKey(pane)).AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Tree))),
            Frames = laid.Map(static held => held.Frame).Strict(),
            Closing = Closing.Filter((pane, _) => !trees.ContainsKey(pane)).AddOrUpdateRange(leaving.AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, new PaneFrame(flight.Pane, flight.From, PanePlane.Above, Side.Near)))),
            Asked = Asked.Filter((pane, _) => leaving.ContainsKey(pane) || Closing.ContainsKey(pane)).AddOrUpdateRange(laid.Map(static held => (held.Frame.Pane, held.Content))),
            Flights = Flights.AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Lands))),
            Tweens = tweens,
            Damaged = laid.Fold(Damaged, static (held, pane) => held.AddOrUpdate(pane.Frame.Pane, prior => prior.Combine(pane.Laid.Damage), () => pane.Laid.Damage)),
        }).Respoken(laid.Map(static held => held.Frame.Pane));
    }

    private Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> Flying(
        HashMap<Key, PaneTree> trees, Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid) {
        HashMap<Key, (PaneTree Tree, LayoutNode Node, SKRect At)> left = toHashMap(Frames.Choose(frame => Trees.Find(frame.Pane).Map(tree => (Frame: frame, Tree: tree)))
            .Bind(held => held.Tree.Transiting.Filter(layout => !trees.Find(held.Tree.Pane).Exists(tree => tree.Index.ContainsKey(layout.Path))).Choose(layout =>
                from key in layout.View.Key
                from at in held.Tree.Frame(layout.Path)
                select (Key: key, Gone: (held.Tree, layout, NodePlace.Absolute(at, held.Frame.Frame.Location)))))
            .DistinctBy(static held => held.Key)
            .Select(static held => (held.Key, held.Gone)));
        return laid.Bind(pane => pane.Laid.Tree.Transiting.Filter(layout => !Trees.Find(pane.Frame.Pane).Exists(tree => tree.Index.ContainsKey(layout.Path))).Choose(layout =>
            from key in layout.View.Key
            from gone in left.Find(key)
            where gone.Tree.Pane != pane.Frame.Pane
            from at in pane.Laid.Tree.Frame(layout.Path)
            let curve = layout.Style.Transition.IfNone(() => Tweens.Timed(layout).Move)
            where curve.Animates
            let flight = new Key.Path(layout.Path).Under(s_flight)
            select (flight, layout.Path, gone.Node.Path, gone.Tree.Flown(flight, gone.Node), gone.At, NodePlace.Absolute(at, pane.Frame.Frame.Location), curve))).Strict();
    }

    private bool Thrown(PaneContent content)
        => Asked.Find(content.Pane).Exists(was => was.Place is Place.Floating { Movable: true } held && content.Place is Place.Floating { Movable: true } next && held.At != next.At);

    private Tween Entered(HitMap map, PaneFrame frame, PaneContent content, LayoutNode root) {
        Tween final = new(frame.Frame, Fraction.MaxValue);
        return (root.Style.Motion == MotionLevel.Full, Arrival(content, frame)) switch {
            (_, Entrance.Cut) => final,
            (false, Entrance) or (true, Entrance.Fade) => final with { Alpha = Fraction.MinValue },
            (true, Entrance.Slide slide) => final with {
                Frame = NodePlace.Absolute(frame.Frame, slide.From.Map(
                    near: new SKPoint(frame.Frame.MidX < Stage.Bounds.MidX ? -frame.Frame.Width : frame.Frame.Width, 0f),
                    far: new SKPoint(frame.Frame.MidX < Stage.Bounds.MidX ? frame.Frame.Width : -frame.Frame.Width, 0f),
                    top: new SKPoint(0f, -frame.Frame.Height),
                    bottom: new SKPoint(0f, frame.Frame.Height))),
            },
            (true, Entrance.Grow grow) => new Tween(Located(map, grow.Out).IfNone(frame.Frame), Fraction.MinValue),
        };
    }

    private static Entrance Arrival(PaneContent content, PaneFrame frame)
        => content.Entrance.IfNone(() => content.Place switch {
            Place.Panel => new Entrance.Slide(frame.Nearest),
            Place.Beside beside => beside.Source.Match(Some: static key => (Entrance)new Entrance.Grow(key), None: () => new Entrance.Slide(frame.Nearest)),
            Place.Pointer or Place.Floating or Place.Modal => new Entrance.Fade(),
        });

    private static TimingCurve Curve(PaneContent content, PaneFrame frame, LayoutNode root)
        => (root.Style.Motion == MotionLevel.Full, Arrival(content, frame)) switch {
            (_, Entrance.Cut) => new TimingCurve.Instant(),
            (false, Entrance) or (true, Entrance.Fade) => Tweens.Timed(root).Fade,
            (true, Entrance.Slide or Entrance.Grow) => Tweens.Timed(root).Move,
        };

    private Mount Relaid(Seq<Key> panes)
        => panes.Fold(this, static (held, pane) =>
            (from frame in held.Frames.Find(frame => frame.Pane == pane)
             from content in held.Asked.Find(pane)
             from laid in held.Reconciled(frame, content).ToOption()
             select held.Applied(laid)).IfNone(held));

    private Mount Respoken(Seq<Key> panes) {
        HitMap map = Map;
        HashSet<Seq<Key>> open = toHashSet(Openings.Open.Keys);
        return this with { Spoken = Spoken.AddOrUpdateRange(panes.Choose(pane => Trees.Find(pane).Map(tree => (pane, AccessibilityTree.Of(map, tree, open))))) };
    }

    // --- [DISPATCH]

    private Mount Dispatched(Key pane, InputEvent input, NodaTime.Duration now)
        => input switch {
            InputEvent.Pointer { Sample: var sample } pointer when pointer.Phase == EditPhase.Begin && pointer.Button == PointerButton.Secondary
                => Pointed(pane, Some(sample.At), pointer.Modifiers).Then(next => next.Targeted(pane, new InputEvent.Perform(Act.ShowMenu, new Target.At(sample.At)) { Modifiers = pointer.Modifiers }).IfNone(next)),
            InputEvent.Pointer pointer => pointer.Phase.Switch(
                (Mount: this, Pane: pane, Pointer: pointer, Now: now),
                begin: static held => held.Mount.Pointed(held.Pane, Some(held.Pointer.Sample.At), held.Pointer.Modifiers)
                    .Then(static next => (next with { Coasts = [] }).Uncaptured())
                    .Then(next => next.Pressed(held.Pane, held.Pointer, held.Now)),
                preview: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                step: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                commit: static held => held.Mount.Stroked(held.Pane, held.Pointer, held.Now),
                cancel: static held => held.Mount.Cancel()),
            InputEvent.Hover hover => Pointed(pane, hover.At, hover.Modifiers),
            InputEvent.Scroll scroll => Streamed(pane, (scroll.Phase == EditPhase.Step && scroll.Coasting) switch {
                true => EditPhase.Preview,
                false => scroll.Phase,
            }, scroll.At, new Gesture.Scroll(scroll.At, scroll.Delta) { Modifiers = scroll.Modifiers }, scroll.Modifiers,
                scroll.Precise switch {
                    true => static (scroller, delta) => scroller.Axis.Of(delta),
                    false => static (scroller, delta) => scroller.Axis.Of(delta) * scroller.Step,
                }, now),
            InputEvent.Magnify magnify => Streamed(pane, magnify.Phase, magnify.At, new Gesture.Magnify(magnify.At, magnify.Amount) { Modifiers = magnify.Modifiers }, magnify.Modifiers,
                static (scroller, delta) => scroller.Axis.Of(delta), now),
            InputEvent.Rotate rotate => Streamed(pane, rotate.Phase, rotate.At, new Gesture.Rotate(rotate.At, rotate.Radians) { Modifiers = rotate.Modifiers }, rotate.Modifiers,
                static (scroller, delta) => scroller.Axis.Of(delta), now),
            InputEvent.Pressed pressed => Keyed(pane, pressed, now),
            InputEvent.Released released => Unpressed(released),
            InputEvent.Composed composed => Typed(new Gesture.Composing(composed.Marked, composed.Caret) { Modifiers = composed.Modifiers }),
            InputEvent.Inserted inserted => Typed(new Gesture.Typed(inserted.Text, inserted.Replaced) { Modifiers = inserted.Modifiers }),
            InputEvent.Unfocused => this with { Routing = Routing with { Focus = None }, Entering = None },
            InputEvent.Drop drop => Pointed(pane, Some(drop.At), drop.Modifiers).Then(next => next.Dropped(pane, drop)),
            InputEvent.Perform perform => (perform.Act == Act.Cancel && Routing.Capture.IsSome) switch {
                true => Uncaptured(),
                false => Targeted(pane, perform).IfNone(this),
            },
            InputEvent.Pasted pasted => Pasted(pasted.Transfer),
            InputEvent.Picked picked => Browsed(picked),
        };

    private Mount Cancel() => Uncaptured().Then(static next => next.Unlatched());

    private Mount Pointed(Key pane, Option<SKPoint> at, KeyModifiers modifiers) {
        Option<(Key Pane, SKPoint At)> pointer = at.Map(point => (pane, point));
        Mount held = Remodified(modifiers);
        return held with {
            Routing = held.Routing with {
                Pointer = pointer,
                Latch = (pointer == Routing.Pointer) switch {
                    true => Routing.Latch,
                    false => Routing.Latch.Filter(static latch => latch.Active),
                },
            },
        };
    }

    private Mount Changed(Reconciliation next)
        => Trees.Find(next.Tree.Pane).Exists(held => ReferenceEquals(held, next.Tree)) switch {
            true => this,
            false => Applied(next).Handled,
        };

    private Mount Replied(Reply reply, Func<Option<Track>, Routing> routed)
        => (this with { Routing = routed(reply.Track), Entering = reply.Track.Bind(static track => track.Entering) | Entering }).WithEffects(reply.Effects).Handled;

    private Option<Mount> Performed(HitMap map, PartOwner owner, Seq<Key> over, Gesture gesture)
        => (owner.Part, gesture) switch {
            (Part.Browse browse, Gesture.Perform { Act.Activates: true }) => owner.Path.Head.Map(pane => Asked(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            (Part, Gesture) => from tree in map.Tree(owner.Path)
                               from reply in owner.Part.Performed(gesture, new HitTarget(tree, owner, over))
                               select (this with { Entering = reply.Track.Bind(static track => track.Entering) | Entering })
                                   .Ran(Some(owner.Path).Filter(_ => gesture is Gesture.Perform { Act.Activates: true }), reply.Effects)
                                   .Copied(gesture, reply)
                                   .Handled
                                   .Then(next => gesture switch {
                                       Gesture.Perform { Act.Activates: true } => next.Picked(map, owner.Path),
                                       Gesture => next,
                                   }),
        };

    private Mount Copied(Gesture gesture, Reply reply)
        => gesture switch {
            Gesture.Perform { Act: var act } when act == Act.Copy || act == Act.Cut => reply.Track.Bind(static track => track.Lifted).Map(lifted => Lifting(lifted.Map(static PaneChange (transfer) => new PaneChange.Copied(transfer)))).IfNone(this),
            Gesture => this,
        };

    private Option<Mount> Chained(HitMap map, Seq<(PartOwner Owner, Seq<Key> Hit)> chain, Option<Seq<Key>> over, Act act, Option<SKPoint> at, Func<PartOwner, Seq<Key>, Option<Mount>> ask) {
        Seq<OpenedView> triggered = Openings.Triggered(map);
        return over.Bind(target => (from prefix in target.Inits.Rev()
                                    where map.Tree(prefix).Bind(tree => tree.Index.Find(prefix)).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))
                                    from held in triggered.Filter(view => view.Anchor == prefix)
                                    where held.Acts.Exists(opens => opens == act)
                                    select (View: held, Depth: prefix.Count)).Head).Match(
            Some: anchored => chain.TakeWhile(link => link.Owner.Path.Count > anchored.Depth).Choose(link => ask(link.Owner, link.Hit)).Head || Some(Toggled(map, anchored.View, at)),
            None: () => chain.Choose(link => ask(link.Owner, link.Hit)).Head);
    }

    // --- [POINTERS]

    private Mount Stroked(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now)
        => Routing.Capture.Match(
            Some: _ => Moved(pane, pointer, now),
            None: () => Pointed(pane, Some(pointer.Sample.At), pointer.Modifiers));

    private Mount Uncaptured()
        => Routing.Capture.Map(capture => (this with { Routing = Routing with { Capture = None } }).WithEffects(capture.Cancelled)).IfNone(this);

    private Mount Tracked(PointerCapture.Part part, Reply reply)
        => Replied(reply, track => Routing with { Capture = track.Map(held => (PointerCapture)(part with { Track = held })) });

    private Mount Pressed(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = Map;
        SKPoint at = pointer.Sample.At;
        Mount dismissed = this with { Help = None, Refusal = None };
        return Openings.Layers(map).Filter(static held => held.Dismisses).Rev().TakeWhile(held => !(held.Pane == pane
                || ((held.Acts.IsEmpty || held.Acts.Exists(static act => act == Act.Press)) && map.Tree(held.Anchor).Exists(tree => tree.Pane == pane && tree.Frame(held.Anchor).Exists(frame => frame.Contains(at)))))) switch {
            { IsEmpty: true } => dismissed.Engaged(map, pane, pointer, now).IfNone(dismissed),
                    var outside when outside.Exists(static held => held.Opening.Tier == Tier.Modal) => dismissed.Closed(outside).Handled,
                    var outside => dismissed.Closed(outside).Handled.Then(next => next.Engaged(map, pane, pointer, now).IfNone(next)),
                };
    }

    private Option<Mount> Engaged(HitMap map, Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        SKPoint at = pointer.Sample.At;
        Seq<Seq<Key>> hits = map.Hit(pane, at);
        Gesture.Press press = new(at, None, pointer.Button, pointer.Clicks) {
            Modifiers = pointer.Modifiers,
            Trail = [new StrokePoint(new Vector2(at.X, at.Y), now) { Stylus = pointer.Sample.Stylus }],
        };
        Option<(PaneFrame Frame, PaneTree Tree)> movable = Movable(map, pane).Filter(_ => pointer.Button == PointerButton.Primary);
        return movable.Bind(held => Edge(held.Frame, held.Tree, at).Map(edge => Grabbed(pane, held.Frame, at, Some(edge))))
            || (from top in hits.Head
                from scroller in Thumb(map, top)
                select (this with { Routing = Routing with { Capture = new PointerCapture.Handle(top, at, scroller.Value) } }).Handled)
            || Chained(map, map.Chain(hits), hits.Head, Act.Press, Staged(map, pane, at), (owner, over) => PressBegan(map, owner, over, press))
            || movable.Map(held => Grabbed(pane, held.Frame, at, None));
    }

    private Mount Grabbed(Key pane, PaneFrame frame, SKPoint at, Option<UnitPoint> edge)
        => (this with { Routing = Routing with { Capture = new PointerCapture.Pane(Seq(pane), frame.Frame.Location + at, frame, edge) } }).Handled;

    private Option<(PaneFrame Frame, PaneTree Tree)> Movable(HitMap map, Key pane)
        => from content in Asked.Find(pane)
           where content.Place is Place.Floating { Movable: true }
           from frame in map.Frame(pane)
           from tree in Trees.Find(pane)
           select (frame, tree);

    private static Option<UnitPoint> Edge(PaneFrame frame, PaneTree tree, SKPoint at)
        => (at.X <= tree.Layout.Style[StyleLength.Reach], at.X >= frame.Frame.Width - tree.Layout.Style[StyleLength.Reach]) switch {
            (true, _) => Some(new UnitPoint(Fraction.MinValue, Fraction.Half)),
            (false, true) => Some(new UnitPoint(Fraction.MaxValue, Fraction.Half)),
            (false, false) => None,
        };

    private Option<Mount> PressBegan(HitMap map, PartOwner owner, Seq<Key> over, Gesture.Press press)
        => owner.Part switch {
            Part.Browse browse => owner.Path.Head.Map(pane => Refocused(Focusing(Element(map, owner.Path, over), traversed: false))
                .Asked(new PaneChange.Browsing(pane, new Key.Path(owner.Path), browse.Rules, browse.Current, owner.Bounds)).Handled),
            Part part => from tree in map.Tree(owner.Path)
                         from reply in part.Began(press, new HitTarget(tree, owner, over))
                         select Refocused(Focusing(Element(map, owner.Path, over), traversed: false))
                             .Then(next => next.Replied(reply, track => next.Routing with { Capture = track.Map(held => (PointerCapture)new PointerCapture.Part(owner.Path, over, press, held)) })),
        };

    private Mount Moved(Key pane, InputEvent.Pointer pointer, NodaTime.Duration now) {
        Mount held = (pointer.Phase == EditPhase.Commit) switch {
            true => this with { Routing = Routing with { Capture = None } },
            false => this,
        };
        return Routing.Capture.Map(capture => capture switch {
            PointerCapture.Part part => held.Dragged(pane, part, pointer, now),
            PointerCapture.Handle handle => held.Slid(handle, pointer.Sample.At),
            PointerCapture.Pane grip => held.Shifted(pane, grip, pointer, now),
        }).IfNone(this);
    }

    private Mount Shifted(Key pane, PointerCapture.Pane grip, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = Map;
        PointerCapture.Pane moved = Staged(map, pane, pointer.Sample.At)
            .Map(at => grip.Dragged(at, grip.Owner.Head.Bind(Trees.Find).Map(static tree => tree.Layout.Least.Value).IfNone(0f)))
            .IfNone(grip);
        return (pointer.Phase == EditPhase.Commit) switch {
            true => Kept(moved).Handled,
            false => (this with { Routing = Routing with { Capture = moved } }).Arranged(now).IfFail(this).Handled,
        };
    }

    private Mount Kept(PointerCapture.Pane grip)
        => (from pane in grip.Owner.Head
            from content in Asked.Find(pane)
            from floating in content.Place switch {
                Place.Floating held => Some(held),
                Place.Panel or Place.Beside or Place.Pointer or Place.Modal => Option<Place.Floating>.None,
            }
            let kept = content with {
                Place = floating with { At = grip.At },
                Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new Length.Points(width))).IfNone(content.Width),
            }
            select (this with { Contents = Contents.Map(held => held.Pane == pane ? kept : held), Asked = Asked.SetItem(pane, kept) })
                .WithEffects([content.Relaid(layout => layout with {
                    Moved = layout.Moved.AddOrUpdate(pane, grip.At),
                    Sized = grip.Width.Fold(layout.Sized, (sized, width) => sized.AddOrUpdate(pane, width)),
                })]))
            .IfNone(this);

    private Mount Dragged(Key pane, PointerCapture.Part part, InputEvent.Pointer pointer, NodaTime.Duration now) {
        HitMap map = Map;
        float slop = map.Tree(part.Owner).Bind(tree => tree.Index.Find(part.Owner)).Map(static layout => layout.Style[StyleLength.Slop]).IfNone(0f);
        Gesture.Press press = part.Press.Updated(pointer.Sample, slop, now) with { Modifiers = pointer.Modifiers, Ended = pointer.Phase == EditPhase.Commit };
        return press switch {
            { Ended: true } => Ran(Some(part.Owner), (part.Opened switch {
                true => part.Track.Cancelled(),
                false => part.Track.Released(press),
            }) + part.Track.Lifted.Bind(lifted => Received(map, pane, press.At, lifted, Some(part.Owner))).ToSeq()).Handled
                .Then(next => press.Dragged.Match(Some: _ => next, None: () => next.Picked(map, part.Owner))),
            var same when same == part.Press => Handled,
            _ => Tracked(part with { Press = press }, part.Track.Moved(press)).Then(next => next.Exited(map, pane, press, now).IfNone(next)),
        };
    }

    private Option<Mount> Exited(HitMap map, Key pane, Gesture.Press press, NodaTime.Duration now)
        => from part in Routing.Part
           from lifted in part.Track.Lifted
           where Aimed(map, pane, press.At).IsNone
           let preview = Previewed(map, part).Map(view => Painted(pane, view, now))
           select (this with { Routing = Routing with { Capture = None } }).WithEffects(part.Track.Released(press))
               .Lifting(lifted.Map(PaneChange (transfer) => new PaneChange.Lifted(pane, transfer, press.At) { Preview = preview }));

    private Painting Painted(Key pane, View view, NodaTime.Duration now) {
        LayoutPass pass = new([], [], Shaping, Theme.Host.Format, Tier.Tag, Stage.Bounds.Width);
        Cascade root = Cascade.Root(Theme, Trees.Find(pane).Map(static tree => tree.Colors).IfNone(() => Theme.Over(Tier.Tag, None)), Tier.Tag);
        return new(Layouts.Arrange(pass, root, pane, view, Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(pane), view, None), Stage.Bounds.Size)), Shaping, now);
    }

    private Mount Slid(PointerCapture.Handle handle, SKPoint at)
        => (from tree in handle.Owner.Head.Bind(Trees.Find)
            from scroller in tree.ScrollerAt(handle.Owner)
            select Changed(tree.Adjust(scroller.Owner, _ => handle.Start + scroller.ThumbRatio * scroller.Axis.Of(at - handle.From)))).IfNone(this).Handled;

    // --- [STREAMS]

    private Mount Streamed(Key pane, EditPhase phase, SKPoint at, Gesture increment, KeyModifiers modifiers, Func<Scroller, Vector2, float> moved, NodaTime.Duration now)
        => Pointed(pane, Some(at), modifiers).Then(next => (next with { Coasts = [] }).Streaming(pane, phase, at, increment, moved, now));

    private Mount Streaming(Key pane, EditPhase phase, SKPoint at, Gesture increment, Func<Scroller, Vector2, float> moved, NodaTime.Duration now)
        => Routing.Capture.Match(
            Some: capture => (phase == EditPhase.Cancel) switch {
                true => this,
                false => Turned(capture, increment).IfNone(this),
            },
            None: () => phase.Switch(
                (Mount: this, Map: Map, Pane: pane, At: at, Increment: increment, Moved: moved, Now: now),
                begin: static held => (held.Mount with { Flung = None }).Unlatched().Then(next => next.Latching(held.Map, held.Map.Hit(held.Pane, held.At), held.Increment, held.Moved)),
                preview: static held => (held.Mount with { Flung = None }).Continued(held.Increment, held.Moved, static (live, next) => live.Track.Moved(next), static scroll => Some(scroll)),
                step: static held => held.Mount.Prioritized(held.Map, held.Map.Hit(held.Pane, held.At), held.Increment,
                    (owner, over) => held.Mount.Performed(held.Map, owner, over, held.Increment),
                    (scroll, scrollers) => Some(held.Mount.Slid(scrollers, scroll, held.Moved)
                        .Map(slid => slid.Moved.Flinging(slid.Scroller, -held.Moved(slid.Scroller, scroll.Delta), held.Now))
                        .IfNone(held.Mount.Handled))).IfNone(held.Mount),
                commit: static held => held.Mount.Continued(held.Increment, held.Moved, static (live, next) => new Reply(live.Track.Released(next), None), static _ => None).Coasting(held.Now),
                cancel: static held => held.Mount.Unlatched()));

    private Mount Flinging(Scroller scroller, float offset, NodaTime.Duration now)
        => this with {
            Flung = Some((scroller.Owner, Flung.Filter(held => held.Owner == scroller.Owner && held.At < now).Map(held => offset / (float)(now - held.At).TotalSeconds).IfNone(0f), now)),
        };

    private Mount Coasting(NodaTime.Duration now)
        => (from flung in Flung
            from tree in flung.Owner.Head.Bind(Trees.Find)
            from scroller in tree.ScrollerAt(flung.Owner)
            from layout in tree.Index.Find(flung.Owner)
            let curve = Tweens.Timed(layout).Throw
            from start in curve.At(NodaTime.Duration.Zero)
            from left in curve.At(now - flung.At)
            let distance = (float)(flung.Velocity * left.Rate / (start.Rate * start.Rate))
            where float.IsFinite(distance) && distance is not 0f
            select this with { Coasts = Coasts.AddOrUpdate(flung.Owner, (scroller.Value, distance, now, curve)), Flung = None })
            .IfNone(() => this with { Flung = None });

    private Mount Coasted(NodaTime.Duration now)
        => toSeq(Coasts.AsIterable()).Fold(this, (held, coast) => (
                from tree in coast.Key.Head.Bind(held.Trees.Find)
                let elapsed = now - coast.Value.Start
                let moved = tree.Adjust(coast.Key, _ => coast.Value.From + coast.Value.Distance * (float)coast.Value.Curve.At(elapsed).Map(static at => at.Progress).IfNone(1d))
                select (ReferenceEquals(moved.Tree, tree) || coast.Value.Curve.Settled(elapsed)) switch {
                    true => held.Applied(moved) with { Coasts = held.Coasts.Remove(coast.Key) },
                    false => held.Applied(moved),
                })
            .IfNone(() => held with { Coasts = held.Coasts.Remove(coast.Key) }));

    private Mount Unlatched()
        => Routing.Latch.Map(latch => (this with { Routing = Routing with { Latch = latch.Rested } }).WithEffects(latch.Cancelled)).IfNone(this);

    private Option<Mount> Turned(PointerCapture capture, Gesture increment)
        => capture switch {
            PointerCapture.Part part => Some(increment.Scrolling.Map(scroll => part.Press with { Scrolled = part.Press.Scrolled + scroll.Delta })
                .Map(press => Tracked(part with { Press = press }, part.Track.Moved(press))).IfNone(Handled)),
            PointerCapture.Handle => None,
        };

    private Mount Latching(HitMap map, Seq<Seq<Key>> hits, Gesture increment, Func<Scroller, Vector2, float> moved)
        => (Routing.Latch.Bind(latch => latch switch {
            Latch.Part part => map.EnabledPartAt(part.Owner).Bind(owner => Opened(map, owner, hits.Find(hit => hit.StartsWith(owner.Path)).IfNone(owner.Path), increment)),
            Latch.Scroll scroll => from slid in increment.Scrolling
                                   from scroller in map.Tree(scroll.Owner).Bind(tree => tree.ScrollerAt(scroll.Owner))
                                   where scroller.Scrolls(slid.Delta)
                                   from latched in Latched([scroller], slid, moved)
                                   select latched,
        })
            || Prioritized(map, hits, increment, (owner, over) => Opened(map, owner, over, increment), (scroll, scrollers) => Latched(scrollers, scroll, moved)))
            .IfNone(this with { Routing = Routing with { Latch = None } });

    private Option<Mount> Prioritized(HitMap map, Seq<Seq<Key>> hits, Gesture gesture, Func<PartOwner, Seq<Key>, Option<Mount>> part, Func<Gesture.Scroll, Seq<Scroller>, Option<Mount>> core) {
        Seq<(PartOwner Owner, Seq<Key> Hit)> chain = map.Chain(hits);
        Option<Seq<Key>> holding = FocusedPath.Bind(map.Owner).Map(static owner => owner.Path);
        return (gesture.Modifiers.HasFlag(KeyModifiers.Primary) || chain.Head.Exists(link => holding == Some(link.Owner.Path))) switch {
            true => Parts() || Scrollers(),
            false => Scrollers() || Parts(),
        };

        Option<Mount> Parts() => chain.Choose(link => part(link.Owner, link.Hit)).Head;

        Option<Mount> Scrollers()
            => from scroll in gesture.Scrolling
               let scrollers = map.Scrollers(hits, scroll.Delta)
               where !scrollers.IsEmpty
               from slid in core(scroll, scrollers)
               select slid;
    }

    private Option<Mount> Opened(HitMap map, PartOwner owner, Seq<Key> over, Gesture increment)
        => from tree in map.Tree(owner.Path)
           from reply in owner.Part.Began(increment, new HitTarget(tree, owner, over))
           select Replied(reply, track => Routing with { Latch = new Latch.Part(owner.Path, track.Map(held => (increment, held))) });

    private Option<Mount> Latched(Seq<Scroller> scrollers, Gesture.Scroll scroll, Func<Scroller, Vector2, float> moved)
        => Slid(scrollers, scroll, moved).Map(held => held.Moved with { Routing = held.Moved.Routing with { Latch = new Latch.Scroll(held.Scroller.Owner, Some(scroll)) } });

    private Option<(Scroller Scroller, Mount Moved)> Slid(Seq<Scroller> scrollers, Gesture.Scroll scroll, Func<Scroller, Vector2, float> moved)
        => scrollers.Map(scroller => (Scroller: scroller, Moved: Slid(scroller, scroll.Delta, moved))).Find(held => !ReferenceEquals(held.Moved, this));

    private Mount Slid(Scroller scroller, Vector2 delta, Func<Scroller, Vector2, float> moved)
        => scroller.Owner.Head.Bind(Trees.Find).Map(tree => Changed(tree.Adjust(scroller.Owner, value => value - moved(scroller, delta)))).IfNone(this);

    private Mount Continued(Gesture increment, Func<Scroller, Vector2, float> moved, Func<(Gesture Gesture, Track Track), Gesture, Reply> step, Func<Gesture.Scroll, Option<Gesture.Scroll>> kept)
        => Routing.Latch.Bind(latch => latch switch {
            Latch.Part part => from live in part.Active
                               from next in live.Gesture.Accumulated(increment)
                               select Replied(step(live, next), track => Routing with { Latch = new Latch.Part(part.Owner, track.Map(held => (next, held))) }),
            Latch.Scroll scroll => from live in scroll.Active
                                   from slid in increment.Scrolling
                                   from scroller in scroll.Owner.Head.Bind(Trees.Find).Bind(tree => tree.ScrollerAt(scroll.Owner))
                                   let shifted = Slid(scroller, slid.Delta, moved)
                                   select shifted with { Routing = shifted.Routing with { Latch = scroll with { Active = kept(slid with { Delta = live.Delta + slid.Delta }) } } },
        }).IfNone(this);

    // --- [ACTS]

    private Option<Mount> Targeted(Key pane, InputEvent.Perform perform) {
        HitMap map = Map;
        Gesture.Perform gesture = new(perform.Act) { Modifiers = perform.Modifiers };
        return perform.Target switch {
            Target.Focused => Bubbled(map, gesture),
            Target.At at => Pointed(at.Point),
            Target.Element element => Spoken.Values.ToSeq().Bind(static tree => tree.Flattened).Find(node => node.Key == element.Id).Bind(node => Addressed(map, gesture, node.Path)),
            Target.Surface => perform.Act.SwitchPartially(
                this,
                @default: static (_, _) => Option<Mount>.None,
                next: static held => held.Traversing(None, 1, cycles: true),
                previous: static held => held.Traversing(None, -1, cycles: true)),
        };

        Option<Mount> Pointed(SKPoint point) {
            Seq<Seq<Key>> hits = map.Hit(pane, point);
            return Chained(map, map.Chain(hits), hits.Head, perform.Act, Staged(map, pane, point), (owner, over) => Performed(map, owner, over, gesture));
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
            || FocusedPath.Bind(focus => Chained(map, map.Owners(focus).Map(owner => (Owner: owner, Hit: focus)), Some(focus), gesture.Act, None, (owner, over) => Performed(map, owner, over, gesture)))
            || Defaulted(map, gesture.Act);

    private Option<Mount> Defaulted(HitMap map, Act act)
        => act.SwitchPartially(
            (Mount: this, Map: map),
            @default: static (held, act) => act.Toward.Bind(toward => held.Mount.FocusedPath.Bind(focus => held.Mount.Offset(held.Map, focus, scroller => scroller.Navigated(toward))) || held.Mount.Navigated(toward)),
            confirm: static held => held.Mount.Confirmed(held.Map),
            cancel: static held => held.Mount.Openings.Layers(held.Map).Filter(static view => view.Dismisses).Last.Map(view => held.Mount.Closed([view]).Handled),
            next: static held => held.Mount.Traversing(held.Mount.FocusedPath, 1, held.Mount.Cycles),
            previous: static held => held.Mount.Traversing(held.Mount.FocusedPath, -1, held.Mount.Cycles),
            paste: static held => (held.Mount.FocusedPath.Bind(static focus => focus.Head) | held.Mount.Routing.Pointer.Map(static at => at.Pane)).Map(pane => held.Mount.Asked(new PaneChange.Pasting(pane)).Handled));

    private Option<Mount> Confirmed(HitMap map)
        => from pane in (Openings.Layers(map).Rev().Find(view => FocusedPath.Exists(view.Holds)) | Openings.Layers(map).Last).Map(static view => view.Pane) | FocusedPath.Bind(static focus => focus.Head)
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
        => from focus in FocusedPath
           from target in Order.Toward(focus, toward)
           select Traversed(target);

    private Option<Mount> Traversing(Option<Seq<Key>> from, int sign, bool cycles) => Order.Traversed(from, sign, cycles).Map(Traversed);

    private Mount Traversed(Seq<Key> node) => Refocused(Focusing(Some(node), traversed: true)).Handled;

    private Option<Mount> Walked(HitMap map, Act act)
        => from toward in act.Toward
           where toward.Along == PhysicalAxis.Horizontal
           from focus in FocusedPath
           from tree in map.Tree(focus)
           from layout in tree.Index.Find(focus)
           from plot in layout.View switch {
               View.Plotted { Crosshair.IsSome: true } plotted => Some(plotted),
               View => None,
           }
           let was = Nearest.Filter(near => near.Plot == focus).Map(static near => near.Data).IfNone([])
           let read = layout.Preorder.Choose(held =>
               from series in held.View.Key
               from figure in held.View.Traced
               from datum in figure.Stepped(was.Find(series), toward.Granularity.Distance(1f, int.Max(1, figure.Shown(plot.Plane))).Map(static stride => (int)stride), toward.Sign)
               from spoken in Accessible.Joined(held.View.Spoken.Label.ToSeq().Add(plot.Plane.Spoken(datum.Value, Theme.Host.Format)))
               select (Series: series, Datum: datum, Spoken: spoken))
           where !read.IsEmpty
           select (this with { Nearest = Some(new Nearest(focus, toHashMap(read.Map(static held => (held.Series, held.Datum))))) })
               .Told(tree.Pane, new AccessibilityNotice.Announced(new Key.Path(focus), Theme.Host.Format.Culture.TextInfo.Listed(read.Map(static held => held.Spoken)), Interrupts: false))
               .Handled;

    // --- [FOCUS]

    private Option<Focus> Focusing(Option<Seq<Key>> node, bool traversed)
        => node.Map(target => Routing.Focus.Filter(focus => focus.Node == target).IfNone(() => new Focus(target, traversed)));

    private Mount Refocused(Option<Focus> next)
        => (next.Map(static focus => focus.Node) == FocusedPath) switch {
            true => this,
            false => this with { Routing = Routing with { Focus = next } },
        };

    private Option<Seq<Key>> Element(HitMap map, Seq<Key> owner, Seq<Key> over)
        => over.Inits.Rev().TakeWhile(prefix => prefix.Count >= owner.Count).Find(prefix => AccessibilityTree.Presents(map, prefix))
            | map.Tree(owner).Bind(tree => tree.Index.Find(owner)).Bind(layout => (layout.Lead.ToSeq() + layout.Preorder.Map(static held => held.Path))
                .Find(entry => AccessibilityTree.Presents(map, entry) && map.Owner(entry).Exists(held => held.Path == owner)));

    private Option<Seq<Key>> Resolved(Key key) => Trees.Values.ToSeq().Bind(static tree => tree.Index.Keys.ToSeq()).Find(path => Named(path, key));

    private static bool Named(Seq<Key> path, Key key) => new Key.Path(path) == key || path.Last == Some(key);

    private Option<SKRect> Located(HitMap map, Key key)
        => Stage.Targets.Find(key).Map(static point => SKRect.Create(point, SKSize.Empty)) | Resolved(key).Bind(map.Staged);

    private static Option<SKPoint> Staged(HitMap map, Key pane, SKPoint at) => map.Frame(pane).Map(frame => frame.Frame.Location + at);

    private static Option<(Key Pane, SKPoint At)> Aimed(HitMap map, Key pane, SKPoint at)
        => from point in Staged(map, pane, at)
           from target in map.Panes.Find(held => !map.Inert(held.Tree.Pane) && held.Frame.Frame.Contains(point))
           select (target.Tree.Pane, point - target.Frame.Frame.Location);

    private static Option<Scroller> Thumb(HitMap map, Seq<Key> path) => map.Tree(path).Bind(tree => tree.ScrollerAt(path)).Filter(scroller => scroller.Owner != path);

    private static Option<View> Helped(HitMap map, Seq<Key> path)
        => from tree in map.Tree(path)
           let above = path.Inits.Rev().Choose(tree.Index.Find).Strict()
           let shown = Seq(
               above.Choose(static layout => layout.View.Behavior.Help).Head
               || tree.Index.Find(path).Bind(static layout => layout.Preorder.Choose(static held => held.TextNode.Filter(static text => text.Typeset.Truncated).Map(static text => (View)new View.Text(text.Written.Content))).Head),
               above.Choose(static layout => layout.View.Spoken.Shortcut).Head.Map(static shortcut => (View)new View.Text(shortcut.Spelled) { Role = TypeRole.Note })).Somes()
           from view in shown switch {
               [] => None,
               [var only] => Some(only),
               _ => Some<View>(new View.Stack(PhysicalAxis.Vertical, shown)),
           }
           select view;

    // --- [OPENINGS]

    private Mount Toggled(HitMap map, OpenedView view, Option<SKPoint> at) {
        (Openings next, Seq<IO<Unit>> dismissed) = Openings.Toggled(Openings.Layers(map), view, at);
        Mount focused = next.Open.ContainsKey(view.Anchor) switch {
            true => Refocused(Focusing(Element(map, view.Anchor, view.Anchor), traversed: false) | Routing.Focus),
            false => this,
        };
        return (focused with { Openings = next }).WithEffects(dismissed).Handled;
    }

    private Mount Closed(Seq<OpenedView> closing) {
        (Openings next, Seq<IO<Unit>> dismissed) = Openings.Closed(closing);
        return (this with { Openings = next }).WithEffects(dismissed);
    }

    private Mount Picked(HitMap map, Seq<Key> owner) => Closed(Openings.Picked(map, owner));

    // --- [DROPS]

    private Mount Dropped(Key pane, InputEvent.Drop drop) {
        HitMap map = Map;
        return (drop.Phase == EditPhase.Cancel) switch {
            true => this with { Refusal = None },
            false => Accepting(map, pane, drop.At, None).Map(accept => accept(drop.Transfer)).Match(
                Some: accepted => accepted.Match(
                    Succ: effect => (this with { Refusal = None }).WithEffects((drop.Phase == EditPhase.Commit) switch {
                        true => [effect],
                        false => [],
                    }).Handled,
                    Fail: error => this with { Refusal = map.Dropped(pane, drop.At, None).Map(aim => (aim.Target, error)) }),
                None: () => this with { Refusal = None }),
        };
    }

    private static Option<Func<Transfer, Fin<IO<Unit>>>> Accepting(HitMap map, Key pane, SKPoint at, Option<Seq<Key>> source)
        => from aim in map.Dropped(pane, at, source)
           from drop in map.Tree(aim.Target).Bind(tree => tree.Index.Find(aim.Target)).Bind(static layout => layout.View.Behavior.Drop)
           select (Func<Transfer, Fin<IO<Unit>>>)(transfer => drop.Accepted(transfer, aim.Child, aim.Placement));

    private static Option<IO<Unit>> Received(HitMap map, Key pane, SKPoint at, IO<Transfer> lifted, Option<Seq<Key>> source)
        => from aimed in Aimed(map, pane, at)
           from accept in Accepting(map, aimed.Pane, aimed.At, source)
           select lifted.Bind(transfer => accept(transfer).IfFail(unitIO));

    private Mount Pasted(Transfer transfer) {
        HitMap map = Map;
        return FocusedPath.Bind(focus =>
            (from text in transfer switch {
                Transfer.Text written => Some(written.Value),
                Transfer.Keys or Transfer.Files or Transfer.Color => None,
            }
             from owner in map.Owner(focus).Filter(static owner => owner.Part is Part.Select or Part.Enter)
             from typed in Performed(map, owner, focus, new Gesture.Typed(text, None))
             select typed)
            || focus.Inits.Rev().Choose(prefix => map.Tree(prefix).Bind(tree => tree.Index.Find(prefix)).Bind(static layout => layout.View.Behavior.Drop).Map(drop => (Path: prefix, Drop: drop))).Head
                .Map(target => target.Drop.Accepted(transfer, None, Placement.Inside).Match(
                    Succ: effect => (this with { Refusal = None }).WithEffects([effect]).Handled,
                    Fail: error => this with { Refusal = Some((target.Path, error)) })))
            .IfNone(this);
    }

    private Mount Browsed(InputEvent.Picked picked)
        => (from path in Resolved(picked.Field)
            from owner in Map.PartAt(path)
            from browse in owner.Part switch {
                Part.Browse held => Some(held),
                Part => None,
            }
            select WithEffects(picked.Path.Map(browse.Chosen).ToSeq()).Handled).IfNone(this);

    // --- [KEYS]

    private Mount Keyed(Key pane, InputEvent.Pressed pressed, NodaTime.Duration now) {
        HitMap map = Map;
        Mount held = Remodified(pressed.Modifiers);
        Mount resting = held with { Routing = held.Routing with { Pending = None } };
        return (held.Recorded(map, pressed) || held.Followed(map, pressed) || resting.Chorded(map, pane, pressed, now) || resting.Acted(pane, pressed)).IfNone(resting);
    }

    private Option<Mount> Recorded(HitMap map, InputEvent.Pressed pressed)
        => from focus in FocusedPath
           from owner in map.Owner(focus)
           from chord in owner.Part switch {
               Part.Chord recording => Some(recording),
               Part => None,
           }
           let held = Routing.Recording.Filter(recording => recording.Field == owner.Path)
           let struck = chord.Struck(new Shortcut.Pressed(pressed.Key) { Modifiers = pressed.Modifiers }, held.Map(static recording => recording.Chord))
           from recorded in (Shortcut.Canonical(pressed.Key), pressed.Modifiers, held.IsSome) switch {
               (ConsoleKey.Escape, _, _) => Some((this with { Routing = Routing with { Focus = None, Recording = None } }).WithEffects(held.Map(static recording => recording.Track.Cancelled()).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, true) => Some((this with { Routing = Routing with { Recording = None } }).WithEffects(held.Map(static recording => recording.Track.Released(new Gesture.Perform(Act.Confirm))).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, false) => None,
               _ when pressed.Repeated => Some(this),
               _ => Some(Replied(struck.Reply, track => Routing with { Recording = track.Map(live => (owner.Path, struck.Chord, live)) })),
           }
           select recorded.Handled;

    private Option<Mount> Followed(HitMap map, InputEvent.Pressed pressed)
        => from pending in Routing.Pending
           where pending.Next.Struck(pressed.Key, pressed.Modifiers)
           from performed in (this with { Routing = Routing with { Pending = None } }).Addressed(map, new Gesture.Perform(Act.Press), pending.Node)
           select performed;

    private Option<Mount> Chorded(HitMap map, Key pane, InputEvent.Pressed pressed, NodaTime.Duration now)
        => map.Panes.Map(static held => held.Tree).OrderBy(tree => tree.Pane != FocusedPath.Bind(static focus => focus.Head).IfNone(pane)).ToSeq()
            .Bind(static tree => tree.Shortcuts)
            .Choose(layout => from shortcut in layout.View.Spoken.Shortcut
                              where shortcut.Struck(pressed.Key, pressed.Modifiers) && (Entering.IsNone || !shortcut.Rests)
                              from target in layout.Preorder.Find(held => AccessibilityTree.Presents(map, held.Path))
                              select (Shortcut: shortcut, Target: target.Path))
            .Head
            .Bind(bound => bound.Shortcut switch {
                Shortcut.Pressed { Then: { IsSome: true } then } => then.Map(next => (this with { Routing = Routing with { Pending = Some((next, bound.Target, now + Waits.Chord)) } }).Handled),
                Shortcut.Pressed => Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
                Shortcut.Held => (this with { Routing = Routing with { Held = Routing.Held.AddOrUpdate(Shortcut.Canonical(pressed.Key), bound.Target) } }).Addressed(map, new Gesture.Perform(Act.Press), bound.Target),
            });

    private Option<Mount> Acted(Key pane, InputEvent.Pressed pressed)
        => Act.Of(pressed.Key, pressed.Modifiers).Bind(act => Targeted(pane, new InputEvent.Perform(act, new Target.Focused()) { Modifiers = pressed.Modifiers }));

    private Mount Unpressed(InputEvent.Released released) {
        HitMap map = Map;
        Mount held = Remodified(released.Modifiers);
        return held.Routing.Held.Find(Shortcut.Canonical(released.Key)).Map(node => (held with { Routing = held.Routing with { Held = held.Routing.Held.Remove(Shortcut.Canonical(released.Key)) } })
            .Addressed(map, new Gesture.Perform(Act.Press), node).IfNone(held)).IfNone(held);
    }

    private Mount Remodified(KeyModifiers modifiers) {
        Mount released = Routing.Held.IsEmpty switch {
            true => this,
            false => Unheld(Map),
        };
        return (modifiers == Routing.Modifiers) switch {
            true => this,
            false => released with { Routing = released.Routing with { Modifiers = modifiers } },
        };
    }

    private Mount Unheld(HitMap map)
        => toSeq(Routing.Held.Values).Fold(this with { Routing = Routing with { Held = [] } }, (held, node) => held.Addressed(map, new Gesture.Perform(Act.Press), node).IfNone(held));

    private Mount Typed(Gesture gesture) {
        HitMap map = Map;
        return (from focus in FocusedPath
                from owner in map.Owner(focus).Filter(static owner => owner.Part is Part.Select or Part.Enter)
                from typed in Performed(map, owner, focus, gesture)
                select typed with { Openings = typed.Openings.Typed(map, focus) }).IfNone(this);
    }

    // --- [COMPLETION]

    private (Mount Next, Output Output) Completed(Mount routed, NodaTime.Duration now) {
        Mount done = s_steps.Fold(routed, (next, step) => next.Then(held => step(held, this, now)));
        HitMap map = done.Map;
        Option<Vector2> detent = done.Routing.ActiveTrack.Bind(static track => track.Detent);
        Seq<Seq<Key>> refocused = (done.FocusedPath == FocusedPath) switch {
            true => [],
            false => Seq(FocusedPath, done.FocusedPath).Somes(),
        };
        Mount ringed = refocused.Fold(done, (held, path) => map.Tree(path).Bind(tree => tree.Bounds(path).Map(bounds => held.Damaging(tree.Pane, [bounds]))).IfNone(held));
        Mount focused = done.FocusedPath.Filter(_ => !refocused.IsEmpty).Bind(path => path.Head.Map(pane => ringed.Told(pane, new AccessibilityNotice.FocusChanged(new Key.Path(path))))).IfNone(ringed);
        Mount ticked = (from owner in done.Routing.Capture.Map(static capture => capture.Owner)
                        from pane in owner.Head
                        where detent.IsSome && detent != Routing.ActiveTrack.Bind(static track => track.Detent)
                        select focused.Told(pane, new AccessibilityNotice.Detent(new Key.Path(owner)))).IfNone(focused);
        return ticked.Emitted(this, now);
    }

    private Mount Opening(Mount prior, NodaTime.Duration now) {
        HitMap map = Map;
        HitMap was = prior.Map;
        Seq<OpenedView> triggered = Openings.Triggered(map);
        HashMap<Seq<Key>, Option<SKPoint>> kept = Openings.Open.Filter((path, _) => triggered.Exists(held => held.Anchor == path
            && (held.Delay.IsNone || Openings.Over(map, held, Routing.Pointer) || (!held.Acts.IsEmpty && FocusedPath.Exists(focus => held.Holds(focus) || focus.StartsWith(held.Anchor))))));
        Mount opened = this with { Openings = Openings with { Open = kept } };
        return (kept != prior.Openings.Open
                || Help.Map(static help => help.Node) != prior.Help.Map(static help => help.Node)
                || Refusal != prior.Refusal
                || opened.Openings.Layers(map).Exists(held => map.Staged(held.Anchor) != was.Staged(held.Anchor))
                || (Contents.Exists(static content => content.Place is Place.Pointer)
                    && (Routing.Pointer != prior.Routing.Pointer || Stage.Moving != prior.Stage.Moving || Routing.Capture.IsSome != prior.Routing.Capture.IsSome))) switch {
                        true => opened.Arranged(now).IfFail(opened),
                        false => opened,
                    };
    }

    private Mount Listing(Mount prior)
        => Relaid(Frames.Choose(frame => Trees.Find(frame.Pane)).Filter(tree => !prior.Trees.Find(tree.Pane).Exists(held => ReferenceEquals(held, tree)))
            .Filter(tree => Asked.Find(tree.Pane).Exists(content => !Layouts.Listed(Pass(Some(tree), content, tree.Window.Width), tree.Layout)))
            .Map(static tree => tree.Pane));

    private Mount Revealing(Mount prior)
        => Trees.Values.ToSeq().Filter(tree => !prior.Trees.Find(tree.Pane).Exists(was => ReferenceEquals(was, tree)))
            .Fold(this, (held, tree) => held.Applied(tree.Revealed(prior.Trees.Find(tree.Pane))));

    private Mount Pruning(Mount prior) {
        HitMap map = Map;
        Seq<OpenedView> triggered = Openings.Triggered(map);
        Option<PointerCapture> captured = Routing.Capture.Filter(held => held switch {
            PointerCapture.Part part => map.EnabledPartAt(part.Owner).IsSome,
            PointerCapture.Handle handle => map.Tree(handle.Owner).Bind(tree => tree.ScrollerAt(handle.Owner)).IsSome,
            PointerCapture.Pane grip => grip.Owner.Head.Exists(pane => Frames.Exists(frame => frame.Pane == pane)),
        });
        Option<Latch> latched = Routing.Latch.Filter(held => held switch {
            Latch.Part part => map.EnabledPartAt(part.Owner).IsSome,
            Latch.Scroll scroll => map.Tree(scroll.Owner).Bind(tree => tree.ScrollerAt(scroll.Owner)).IsSome,
        });
        Option<Focus> focus = Routing.Focus.Map(held => Led(map, prior, held)).Filter(held => AccessibilityTree.Presents(map, held.Node)
            && (map.Owner(held.Node).IsSome || map.Tree(held.Node).Bind(tree => tree.ScrollerAt(held.Node)).IsSome || triggered.Exists(view => view.Anchor == held.Node)));
        return (this with {
            Routing = Routing with { Capture = captured, Latch = latched, Focus = focus },
            Entering = Entering.Filter(session => focus.Exists(held => held.Node.Head == Some(session.Pane))),
        }).WithEffects(Routing.Capture.Filter(_ => captured.IsNone).Map(static held => held.Cancelled).IfNone([]) + Routing.Latch.Filter(_ => latched.IsNone).Map(static held => held.Cancelled).IfNone([]));
    }

    private static Focus Led(HitMap map, Mount prior, Focus focus)
        => (from owner in map.Owner(focus.Node)
            from lead in owner.Layout.Lead
            where lead != focus.Node && AccessibilityTree.Presents(map, lead)
                && (prior.Map.Tree(owner.Path).Bind(tree => tree.Index.Find(owner.Path)).Bind(static layout => layout.Lead) != Some(lead) || !AccessibilityTree.Presents(prior.Map, lead))
            select focus with { Node = lead }).IfNone(focus);

    private Mount Layering(Mount prior) {
        HitMap map = Map;
        Seq<OpenedView> layers = Openings.Layers(map);
        HashSet<Seq<Key>> was = toHashSet(prior.Openings.Layers(prior.Map).Map(static held => held.Anchor));
        HashSet<Seq<Key>> now = toHashSet(layers.Map(static held => held.Anchor));
        Seq<OpenedView> opened = layers.Filter(held => !was.Contains(held.Anchor) && (held.Delay.IsNone || !Openings.Over(map, held, Routing.Pointer)));
        Seq<Seq<Key>> closed = toSeq(was).Filter(path => !now.Contains(path));
        Option<Focus> entered = opened.Filter(static held => held.Opening.Trigger is not Trigger.Typed).Last.Bind(held => Focusing(new FocusOrder(Order.Stops.Filter(stop => stop.Exists(node => held.Holds(node.Path)))).Traversed(None, 1, cycles: false), traversed: false));
        Option<Focus> returned = FocusedPath.Match(
            Some: static _ => Option<Focus>.None,
            None: () => closed.Choose(Openings.Returns.Find).Filter(focus => AccessibilityTree.Presents(map, focus.Node)).Head);
        Seq<OpenedView> left = layers.Filter(held => held.Dismisses && was.Contains(held.Anchor) && held.Opening.Tier != Tier.Modal
            && prior.FocusedPath.Exists(held.Holds) && FocusedPath.Exists(focus => !held.Holds(focus)));
        return (this with {
            Openings = Openings with {
                Returns = Openings.Returns.RemoveRange(closed).AddOrUpdateRange(opened.Choose(held => (Routing.Focus | prior.Routing.Focus).Map(focus => (held.Anchor, focus)))),
            },
        }).Refocused(entered | returned | Routing.Focus).Then(next => next.Closed(left));
    }

    private Mount Committing()
        => Routing.Recording.Filter(recording => !FocusedPath.Exists(focus => focus.StartsWith(recording.Field)))
            .Map(recording => (this with { Routing = Routing with { Recording = None } }).WithEffects(recording.Track.Released(new Gesture.Perform(Act.Confirm))))
            .IfNone(this);

    private Mount Hovering(Mount prior) {
        HitMap map = Map;
        Seq<OpenedView> triggered = Openings.Triggered(map);
        Seq<Seq<Key>> hover = Routing.Pointer.Map(at => map.Hit(at.Pane, at.At)).Map(hits => Routing.Pressed.Match(
            Some: pressing => hits.Filter(hit => hit == pressing || (Routing.ActiveTrack.Exists(static track => track.Lifted.IsSome)
                && hit.Inits.Exists(prefix => map.Tree(prefix).Bind(tree => tree.Index.Find(prefix)).Exists(static layout => layout.View.Behavior.Drop.IsSome)))),
            None: () => hits.Filter(hit => Thumb(map, hit).IsSome || hit.Inits.Exists(prefix => map.PartAt(prefix).IsSome || triggered.Exists(view => view.Anchor == prefix)
                || map.Tree(prefix).Bind(tree => tree.Index.Find(prefix)).Exists(static layout => layout.View.Hovers || layout.View.Behavior.Help.IsSome))))).IfNone([]);
        return (prior.Trees == Trees && prior.Routing.Pointer == Routing.Pointer && prior.Routing.Capture == Routing.Capture) switch {
            true => this,
            false => this with { Hover = hover, Help = Help.Filter(help => hover.Head == Some(help.Node)) },
        };
    }

    private Mount Nearing(Mount prior) {
        HitMap map = Map;
        return this with {
            Nearest = (prior.Trees == Trees && prior.Routing.Pointer == Routing.Pointer) switch {
                true => Nearest.Filter(near => map.Tree(near.Plot).Bind(tree => tree.Index.Find(near.Plot)).Exists(static layout => layout.View is View.Plotted)),
                false => from at in Routing.Pointer
                         from tree in Trees.Find(at.Pane)
                         where !map.Inert(tree.Pane)
                         from layout in tree.Pointing.Find(layout => tree.Visible(layout.Path).Exists(shown => shown.Contains(at.At)))
                         from near in map.Nearest(layout.Path, at.At)
                         select near,
            },
        };
    }

    private Mount Fragmenting(Mount prior)
        => (prior.Trees == Trees && prior.Nearest == Nearest && prior.Routing.Capture.IsNone && Routing.Capture.IsNone) switch {
            true => this,
            false => Overlaid(Overlays(Map)),
        };

    private Mount Overlaid(HashMap<Seq<Key>, View> wanted)
        => toSeq(wanted.Keys).Concat(Trees.Values.ToSeq().Bind(static tree => tree.Fragments.Keys.ToSeq())).Distinct().Fold(this, (held, path) =>
            (from tree in path.Head.Bind(held.Trees.Find)
             where wanted.Find(path) != tree.Fragments.Find(path).Map(static layout => layout.View)
             select held.Applied(tree.Fragment(path, wanted.Find(path)))).IfNone(held));

    private Mount Watching(Mount prior)
        => (prior.Trees == Trees && prior.Hover == Hover && prior.Routing.Pointer == Routing.Pointer && prior.Nearest == Nearest) switch {
            true => this,
            false => WithEffects(Frames.Choose(frame => Trees.Find(frame.Pane)).Bind(tree => tree.Watching.Bind(layout => Watched(
                from held in prior.Trees.Find(tree.Pane)
                from was in held.Index.Find(layout.Path)
                select new HoverState(held, was, prior.Hover, prior.Routing.At(tree.Pane), prior.Nearest),
                new HoverState(tree, layout, Hover, Routing.At(tree.Pane), Nearest))))),
        };

    private static Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => after.Layout.View.Behavior.Part.Map(part => part.Watched(before.Filter(static held => held.Layout.View.Behavior.Part.IsSome), after)).IfNone([])
            + (after.Layout.View switch {
                View.Plotted plot => (from hovered in plot.Hovered let at = after.Plotted where before.Bind(static was => was.Plotted) != at select hovered(at)).ToSeq()
                    + (from pointed in plot.Pointed let near = after.Near where before.Bind(static was => was.Near) != near select pointed(near)).ToSeq(),
                View => [],
            });

    private Mount Tweening(Mount prior, NodaTime.Duration now) {
        HashSet<LiveState> was = prior.Active();
        HashSet<LiveState> active = Active();
        Mount relaid = Relaid(toSeq(was.SymmetricExcept(active)).Choose(static state => state.Path.Head).Distinct());
        HitMap map = relaid.Map;
        (Tweens Tweens, Seq<(Key Pane, Damage Damage)> Damage) faded = relaid.Frames.Choose(frame => relaid.Trees.Find(frame.Pane)).Fold(
            (Tweens: relaid.Tweens.Pruned(relaid.Trees), Damage: Seq<(Key Pane, Damage Damage)>()),
            (held, tree) => {
                (Tweens next, Damage damage) = held.Tweens.Fading(prior.Trees.Find(tree.Pane).IfNone(tree), tree, was, active, now);
                return (next, held.Damage.Add((tree.Pane, damage)));
            });
        return faded.Damage.Fold(relaid, static (held, entry) => held.Damaging(entry.Pane, entry.Damage.Areas)) with {
            Tweens = faded.Tweens,
            Timers = relaid.Timers.Rearmed(
                map,
                Routing.Pointer,
                Openings.Pending(map, Routing.Pointer),
                Hover.Head.Filter(_ => Routing.Capture.IsNone).Filter(path => Help.ForAll(help => help.Node != path) && Helped(map, path).IsSome).Map(path => (path, Waits.Rest)),
                Routing.Part.Filter(static part => part.Press.Dragged.IsNone).Bind(part => map.EnabledPartAt(part.Owner).Bind(static owner => owner.Part switch {
                    Part.Press press => press.Repeats,
                    Part => None,
                }).Map(every => (part.Owner, every))),
                from part in Routing.Part
                where part.Press.Dragged.IsNone && !part.Opened
                let triggered = Openings.Triggered(map)
                from view in part.Owner.Inits.Rev().Choose(prefix => triggered.Find(held => held.Anchor == prefix && held.Opening.Trigger is Trigger.Held)).Head
                select (view.Anchor, Waits.Held),
                Routing.Pending.Map(static pending => pending.Due),
                now),
            LastTick = now,
        };
    }

    private Mount Elapsed(NodaTime.Duration now) {
        HitMap map = Map;
        (Tweens ticked, HashMap<Key, Damage> reach) = Tweens.Tick(Trees, toHashSet(Closing.Keys), LastTick, now);
        HashMap<Seq<Key>, Countdown> expired = Timers.Expiries.Filter(countdown => countdown.Elapsed(now));
        HashMap<Seq<Key>, Countdown> opened = Timers.Hovers.Filter(countdown => countdown.Elapsed(now));
        Option<Seq<Key>> rested = Timers.Rest.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        Option<Seq<Key>> repeated = Timers.Repeats.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        Option<Seq<Key>> pressing = Timers.Held.Filter(held => held.Countdown.Elapsed(now)).Map(static held => held.Node);
        bool chorded = Timers.Chord.Exists(countdown => countdown.Elapsed(now));
        HashSet<Key> closed = toHashSet(Closing.Keys.Filter(pane => ticked.Closed(pane, now)));
        Seq<Seq<Key>> landed = Flights.Filter((pane, _) => closed.Contains(pane)).Values.ToSeq().Strict();
        Mount elapsed = this with {
            Tweens = ticked with { Leaving = ticked.Leaving.RemoveRange(closed.Map(static pane => Seq(pane))), Panes = ticked.Panes.RemoveRange(closed) },
            Closing = Closing.RemoveRange(closed),
            Trees = Trees.RemoveRange(closed),
            Asked = Asked.RemoveRange(closed),
            Flights = Flights.RemoveRange(closed),
            Timers = Timers with {
                Expiries = Timers.Expiries.AddOrUpdateRange(expired.Map(static _ => Countdown.Expired).AsIterable()),
                Hovers = Timers.Hovers.RemoveRange(opened.Keys),
                Rest = Timers.Rest.Filter(_ => rested.IsNone),
                Repeats = Timers.Repeats.Filter(_ => repeated.IsNone),
                Held = Timers.Held.Filter(_ => pressing.IsNone),
                Chord = Timers.Chord.Filter(_ => !chorded),
            },
            Routing = Routing with { Pending = Routing.Pending.Filter(_ => !chorded) },
            LastTick = now,
        };
        Mount drawn = (toSeq(reach.AsIterable()).Map(static entry => (Pane: entry.Key, Areas: entry.Value.Areas))
                + (Clocks() + landed).Choose(path => map.Tree(path).Bind(tree => tree.Bounds(path).Map(bounds => (Pane: tree.Pane, Areas: Seq(bounds))))))
            .Fold(elapsed, static (held, entry) => held.Damaging(entry.Pane, entry.Areas));
        return drawn.WithEffects(expired.Keys.ToSeq().Choose(path => map.Tree(path).Bind(tree => tree.Index.Find(path)).Bind(static layout => layout.View.Behavior.Expires)).Map(static expiry => expiry.Elapsed))
            .Then(next => rested.Bind(node => Helped(map, node).Map(view => next with { Help = Some((node, view)) })).IfNone(next))
            .Then(next => repeated.Bind(node => map.EnabledPartAt(node).Bind(owner => next.Performed(map, owner, node, new Gesture.Perform(Act.Press)))).IfNone(next))
            .Then(next => pressing.Bind(anchor => Openings.Triggered(map).Find(view => view.Anchor == anchor)).Map(view => next.Toggled(map, view, None)).Map(static opened => opened with {
                Routing = opened.Routing with { Capture = opened.Routing.Part.Map(static part => (PointerCapture)(part with { Opened = true })) | opened.Routing.Capture },
            }).IfNone(next))
            .Then(next => next with { Openings = next.Openings with { Open = opened.Keys.ToSeq().Fold(next.Openings.Open, static (held, path) => held.TryAdd(path, None)) } })
            .Then(next => next.Coasted(now));
    }

    // --- [OUTPUT]

    private (Mount Next, Output Output) Emitted(Mount prior, NodaTime.Duration now) {
        HitMap map = Map;
        bool shown = Stage.Activity != Activity.Hidden;
        bool revealed = prior.Stage.Activity == Activity.Hidden && shown;
        HashMap<Key, MountedPane> was = toHashMap(prior.Panes.Map(static pane => (pane.Pane, pane)));
        Seq<MountedPane> panes = (Frames + Closing.Values.ToSeq()).Choose(frame => Trees.Find(frame.Pane).Map(tree => Mounted(frame, tree, now))).Strict();
        HashSet<Key> kept = toHashSet(panes.Map(static pane => pane.Pane));
        Seq<Key> gone = toSeq(was.Keys).Filter(pane => !kept.Contains(pane)).Strict();
        Seq<PaneTree> fresh = Frames.Choose(frame => Trees.Find(frame.Pane)).Filter(tree => !prior.Trees.Find(tree.Pane).Exists(held => ReferenceEquals(held, tree))).Strict();
        HashMap<Key, AccessibilityTree> spoken = Spoken.Filter((pane, _) => Frames.Exists(frame => frame.Pane == pane));
        CursorShape cursor = Pointing(map);
        Seq<PaneChange> changes =
            panes.Filter(pane => !was.ContainsKey(pane.Pane)).Map(static PaneChange (pane) => new PaneChange.Opened(pane.Pane, pane.Plane, pane.Region))
            + panes.Filter(pane => was.Find(pane.Pane).ForAll(held => (held.Frame, held.Clip, held.Opacity) != (pane.Frame, pane.Clip, pane.Opacity)))
                .Map(static PaneChange (pane) => new PaneChange.Moved(pane.Pane, pane.Frame, pane.Clip, pane.Opacity))
            + panes.Filter(pane => was.Find(pane.Pane).ForAll(held => held.Backdrops != pane.Backdrops)).Map(static PaneChange (pane) => new PaneChange.Backed(pane.Pane, pane.Backdrops))
            + fresh.Map(static PaneChange (tree) => new PaneChange.Touchable(tree.Pane, Touching(tree)))
            + (shown switch {
                true => panes.Choose(pane => (was.ContainsKey(pane.Pane) && !revealed) switch {
                    false => Some<PaneChange>(new PaneChange.Painted(pane.Pane, pane.Painting, [])),
                    true => (from damage in Damaged.Find(pane.Pane)
                             from tree in Trees.Find(pane.Pane)
                             let sampled = damage.Sampled(tree)
                             where !sampled.Areas.IsEmpty
                             select (PaneChange)new PaneChange.Painted(pane.Pane, pane.Painting, sampled.Areas)),
                }),
                false => [],
            })
            + fresh.Filter(tree => prior.Trees.Find(tree.Pane).Map(static held => held.Placed).IfNone([]) != tree.Placed)
                .Map(static PaneChange (tree) => new PaneChange.Placed(tree.Pane, tree.Placed))
            + Frames.Choose(frame => spoken.Find(frame.Pane).Map(tree => (Pane: frame.Pane, Tree: tree, Prior: prior.Spoken.Find(frame.Pane), Notices: Noticed.Find(frame.Pane).IfNone([]))))
                .Choose(held => (held.Prior.Exists(before => ReferenceEquals(before, held.Tree)), held.Notices.IsEmpty) switch {
                    (true, true) => Option<PaneChange>.None,
                    (true, false) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree, held.Notices)),
                    (false, _) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree, AccessibilityNotice.Between(held.Pane, held.Prior.IfNone(AccessibilityTree.Empty), held.Tree, Theme.Host.Format) + held.Notices)),
                })
            + ((cursor == prior.Cursor) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Pointing(cursor)),
            })
            + ((Entering == prior.Entering) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Entering(Entering)),
            })
            + ((KeyPane == prior.KeyPane) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Focused(KeyPane)),
            })
            + Turn.Changes
            + gone.Map(static PaneChange (pane) => new PaneChange.Closed(pane));
        Wake wake = (shown && (Tweens.Running || !Clocks().IsEmpty || !Closing.IsEmpty || !Coasts.IsEmpty || !Busy.IsEmpty)) switch {
            true => new Wake.Frame(),
            false => Timers.Due.Match(Some: static due => (Wake)new Wake.At(due), None: static () => new Wake.Event()),
        };
        return (
            this with { Panes = panes, Spoken = spoken, Cursor = cursor, Turn = Output.Empty, Damaged = [], Noticed = [] },
            new Output(changes, Turn.Effects + gone.Choose(pane => prior.Trees.Find(pane)).Map(static tree => IO.lift(fun(tree.Outlines.Dispose))), wake) { Taken = Turn.Taken, Lifted = Turn.Lifted });
    }

    private MountedPane Mounted(PaneFrame frame, PaneTree tree, NodaTime.Duration now) {
        Tween tween = Tweens.Pane(frame.Pane, new Tween(frame.Frame, Fraction.MaxValue), now);
        return new MountedPane(frame.Pane, frame.Plane, SKRect.Create(tween.Frame.Location, frame.Frame.Size), tween.Frame, (float)tween.Alpha * (float)tree.Colors.Opacity, Drawn(tree, now)) {
            Region = frame.Region,
            Backdrops = tree.Backdrops,
            Captured = Asked.Find(frame.Pane).Exists(static content => content.Captured),
        };
    }

    private Painting Drawn(PaneTree tree, NodaTime.Duration now)
        => new(tree.Layout, Shaping, now) {
            Shifts = tree.Shifts,
            Scrollers = tree.Scrollers,
            Tweens = Landing(Tweens.Tweened(tree, now), tree.Pane),
            Leaving = Tweens.Departures(tree.Pane, now).Filter(departure => !(Closing.ContainsKey(tree.Pane) && ReferenceEquals(departure.Last, tree.Layout))),
            Overlays = toHashMap(toSeq(tree.Fragments.AsIterable()).Choose(entry => tree.At(entry.Key).Map(plot => (entry.Key, (plot, entry.Value))))),
            Tones = Tweens.Tones(tree.Pane, Active(), now),
            Ring = Routing.Focus.Filter(focus => focus.Traversed && focus.Node.Head == Some(tree.Pane) && Stage.Activity == Activity.Active)
                .Bind(focus => tree.FocusRing(focus.Node).Map(ring => (ring, Tweens.Fades.Find(new LiveState(focus.Node, StyleState.Focused)).Map(fade => (float)fade.At(now)).IfNone(1f)))),
            Pointer = from at in Routing.At(tree.Pane) from path in Hover.Head select (path, at),
            Backed = toHashSet(tree.Index.Values.ToSeq().Filter(static layout => layout.Style.Backdrop.IsSome).Map(static layout => layout.Path)),
            Entering = Entering.Filter(session => session.Pane == tree.Pane),
        };

    private HashMap<Seq<Key>, Tweened> Landing(HashMap<Seq<Key>, Tweened> tweened, Key pane)
        => tweened.AddOrUpdateRange(Flights.Values.ToSeq().Filter(path => path.Head == Some(pane)).Map(path => (path, tweened.Find(path).IfNone(static () => new Tweened()) with { Opacity = Some(0f) })));

    private static Seq<TouchShape> Touching(PaneTree tree)
        => tree.Index.Values.ToSeq()
            .Filter(layout => layout.HasBackground && !layout.Path.Inits.Exists(prefix => prefix.Count > 0 && prefix.Count < layout.Path.Count && tree.Index.Find(prefix).Exists(static above => above.HasBackground)))
            .Choose(layout => from frame in tree.Frame(layout.Path)
                              let inner = layout.Preorder
                              let menu = inner.Exists(static held => !held.View.Behavior.Menu.IsEmpty || held.View is View.Opening { Trigger: Trigger.Secondary or Trigger.Held })
                              let scroll = inner.Exists(static held => held.View.Scrolling.IsSome || held.View.Behavior.Part.Exists(static part => part is Part.Navigate))
                              let zoom = inner.Exists(static held => held.View.Behavior.Part.Exists(static part => part is Part.Navigate))
                              select new TouchShape(frame, layout.Corners, Touches.Press | (menu ? Touches.Menu : Touches.None) | (scroll ? Touches.Scroll : Touches.None) | (zoom ? Touches.Magnify : Touches.None)));

    private CursorShape Pointing(HitMap map)
        => Refusal.Match(
            Some: static _ => CursorShape.NotAllowed,
            None: () => Routing.Capture.Match(
                Some: static capture => capture switch {
                    PointerCapture.Part part => part.Track.Cursor,
                    PointerCapture.Handle => CursorShape.Default,
                    PointerCapture.Pane grip => grip.Cursor,
                },
                None: () => ((from at in Routing.Pointer
                              from held in Movable(map, at.Pane)
                              where Edge(held.Frame, held.Tree, at.At).IsSome
                              select CursorShape.Resizing(PhysicalAxis.Horizontal))
                    | (from path in Hover.Head from at in Routing.Pointer select Prospective(map, path, at.At))).IfNone(CursorShape.Default)));

    private CursorShape Prospective(HitMap map, Seq<Key> path, SKPoint pointer)
        => (Thumb(map, path).IsSome, path.Inits.Rev().Choose(map.PartAt).Head.Exists(static owner => !owner.Enabled)) switch {
            (true, _) => CursorShape.Default,
            (false, true) => CursorShape.NotAllowed,
            (false, false) => map.Owners(path).Choose(owner => map.Tree(owner.Path).Bind(tree => owner.Part.Began(new Gesture.Press(pointer, None, PointerButton.Primary, 1) { Modifiers = Routing.Modifiers }, new HitTarget(tree, owner, path))))
                .Map(static reply => reply.Track.Map(static track => track.Cursor).IfNone(CursorShape.Default))
                .Head
                .IfNone(CursorShape.Default),
        };

    private HashSet<LiveState> Active() {
        HitMap map = Map;
        return toHashSet(
            (Hover.Head.Filter(path => map.Tree(path).Bind(tree => tree.Index.Find(path)).Exists(static layout => !layout.Style.Phase.Has(StyleState.Disabled))).ToSeq()
                + Frames.Choose(frame => Trees.Find(frame.Pane)).Bind(static tree => tree.Highlighted)).Map(static path => new LiveState(path, StyleState.Hovered))
            + Routing.Pressed.Map(static path => new LiveState(path, StyleState.Pressed)).ToSeq()
            + toSeq(Busy).Map(static path => new LiveState(path, StyleState.Busy))
            + Routing.Part.Filter(static part => part.Press.Dragged.IsSome).Map(static part => new LiveState(part.Owner, StyleState.Dragged)).ToSeq()
            + Routing.Focus.Filter(focus => focus.Traversed && Stage.Activity == Activity.Active).Map(static focus => new LiveState(focus.Node, StyleState.Focused)).ToSeq()
            + ((Stage.Activity == Activity.Inactive) switch {
                true => Frames.Map(static frame => new LiveState(Seq(frame.Pane), StyleState.Inactive)),
                false => [],
            }));
    }

    private Seq<Seq<Key>> Clocks()
        => (Frames.Choose(frame => Trees.Find(frame.Pane)).Bind(static tree => tree.Timed.Map(static layout => layout.Path)) + toSeq(Animated)).Filter(path =>
            path.Head.Bind(Trees.Find).Bind(tree => tree.Index.Find(path)).Exists(layout => layout.Style.Motion.Map(
                full: true,
                less: path.Inits.Exists(above => above.Head.Bind(Trees.Find).Bind(tree => tree.Index.Find(above)).Exists(static held => held.Style.Phase.Has(StyleState.Busy))),
                none: false)));

    private HashMap<Seq<Key>, View> Overlays(HitMap map)
        => toHashMap((from near in Nearest
                      from layout in map.Tree(near.Plot).Bind(tree => tree.Index.Find(near.Plot))
                      from crosshair in layout.View switch {
                          View.Plotted { Crosshair: var cross } => cross,
                          View => None,
                      }
                      select (near.Plot, crosshair(near))).ToSeq())
            .AddOrUpdateRange((from part in Routing.Part
                               from overlay in Previewed(map, part) | part.Track.Preview.Map(figure => Selected(map, part.Owner, figure))
                               select (part.Owner, overlay)).ToSeq());

    private static View Selected(HitMap map, Seq<Key> owner, Figure figure) {
        View.Mark mark = new(figure) { Style = new Style(StyleRole.Selection) };
        return map.Tree(owner).Bind(tree => tree.At(owner)).Bind(static held => held.Place.Plotted(held.Layout)).Map<View>(_ => mark)
            .IfNone(() => new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(Vector2.Zero, mark) { Span = Vector2.One }).Grown);
    }

    private static Option<View> Previewed(HitMap map, PointerCapture.Part part)
        => from lifting in part.Track.Lifted
           from tree in map.Tree(part.Owner)
           from held in tree.At(part.Owner)
           from lift in held.Layout.View.Behavior.Lift
           from preview in lift.Preview
           from local in held.Place.Local(part.Press.At)
           from at in held.Place.Plotted(held.Layout).Match(Some: plot => plot.At(local), None: () => Some((Vector2)(local - held.Frame.Location)))
           select preview(at);

    // --- [ROUTES]

    private Mount Begun => Unhandled with { Busy = [] };

    private Mount Unhandled => this with { Turn = Output.Empty, Damaged = [], Noticed = [] };

    private Mount Handled => this with { Turn = Turn with { Taken = true } };

    private Mount WithEffects(Seq<IO<Unit>> effects) => this with { Turn = Turn with { Effects = Turn.Effects + effects } };

    private Mount Ran(Option<Seq<Key>> node, Seq<IO<Unit>> effects)
        => node.Filter(_ => !effects.IsEmpty).Map(path => this with { Busy = Busy.TryAdd(path) }).IfNone(this).WithEffects(effects);

    private Mount Asked(PaneChange change) => this with { Turn = Turn with { Changes = Turn.Changes.Add(change) } };

    private Mount Lifting(IO<PaneChange> change) => this with { Turn = Turn with { Lifted = Turn.Lifted.Add(change) } };

    private Mount Told(Key pane, AccessibilityNotice notice) => this with { Noticed = Noticed.AddOrUpdate(pane, held => held.Add(notice), () => [notice]) };

    private Mount Damaging(Key pane, Seq<SKRect> areas) => this with { Damaged = Damaged.AddOrUpdate(pane, held => held.Combine(new Damage(areas)), () => new Damage(areas)) };

    private Mount Applied(Reconciliation change)
        => Trees.Find(change.Tree.Pane).Exists(held => ReferenceEquals(held, change.Tree)) switch {
            true => this,
            false => (this with { Trees = Trees.AddOrUpdate(change.Tree.Pane, change.Tree) }).Damaging(change.Tree.Pane, change.Damage.Areas).Respoken([change.Tree.Pane]),
        };

    private Mount Then(Func<Mount, Mount> next) {
        Mount after = next(Unhandled);
        return after with {
            Turn = Turn.Combine(after.Turn),
            Damaged = toSeq(after.Damaged.AsIterable()).Fold(Damaged, static (held, entry) => held.AddOrUpdate(entry.Key, prior => prior.Combine(entry.Value), () => entry.Value)),
            Noticed = toSeq(after.Noticed.AsIterable()).Fold(Noticed, static (held, entry) => held.AddOrUpdate(entry.Key, prior => prior + entry.Value, () => entry.Value)),
        };
    }
}

internal sealed record Focus(Seq<Key> Node, bool Traversed);

internal sealed record FocusOrder(Seq<Seq<AccessibilityNode>> Stops) {

    // --- [CONSTANTS]

    private const float AlignWeight = 5f;
    private const float HorizontalOrthogonalWeight = 30f;
    private const float VerticalOrthogonalWeight = 2f;

    // --- [ORDER]

    internal static FocusOrder Of(Seq<(PaneFrame Frame, AccessibilityTree Tree)> panes)
        => new(panes.Bind(static pane => pane.Tree.Roots.Bind(Stopped).Map(stop => stop.Map(node => node with { Frame = SKRect.Create(node.Frame.Location + pane.Frame.Frame.Location, node.Frame.Size) }))).Strict());

    internal Option<Seq<Key>> Traversed(Option<Seq<Key>> focused, int sign, bool cycles)
        => from target in focused.Bind(Holding).Map(index => index + sign)
                         | (Stops.IsEmpty, sign) switch {
                             (true, _) => None,
                             (false, > 0) => Some(0),
                             (false, _) => Some(Stops.Count - 1),
                         }
           where cycles || (target >= 0 && target < Stops.Count)
           from stop in Stops.At(MathNet.Numerics.Euclid.Modulus(target, Stops.Count))
           from entry in Entry(stop, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => from index in Holding(focused)
           from origin in Stops[index].Find(node => node.Path == focused)
           let candidates = Stops.Map((stop, at) => (at == index) switch {
               true => stop.Filter(node => node.Path != focused),
               false => Entry(stop, toward.Sign).ToSeq(),
           }).Flatten()
           from target in Toward(origin.Frame, candidates.Map(static node => (node.Path, node.Frame)), toward)
           select target;

    internal static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward)
        => toSeq(candidates.Choose(candidate => Distance(origin, candidate.Frame, toward).Map(distance => (candidate.Item, Distance: distance))).MinItemsBy(static held => held.Distance))
            .Head.Map(static held => held.Item);

    // --- [STOPS]

    private Option<int> Holding(Seq<Key> path)
        => Stops.FindIndex(stop => stop.Exists(node => node.Path == path)) switch {
            >= 0 and var index => Some(index),
            _ => None,
        };

    private static Option<AccessibilityNode> Entry(Seq<AccessibilityNode> stop, int sign)
        => stop.Find(static node => node.Phase.Has(StyleState.Chosen)) || sign switch {
            > 0 => stop.Head,
            _ => stop.Last,
        };

    private static Seq<Seq<AccessibilityNode>> Stopped(AccessibilityNode node)
        => node.Role.Composite switch {
            true => (AccessibilityTree.Empty with { Roots = node.Children }).Flattened.Filter(Focusable) switch {
                { IsEmpty: true } when Focusable(node) => [[node]],
                { IsEmpty: true } => [],
                var members => [members],
            },
            false => Focusable(node) switch {
                true => [[node], .. node.Children.Bind(Stopped)],
                false => node.Children.Bind(Stopped),
            },
        };

    private static bool Focusable(AccessibilityNode node) => !node.Phase.Has(StyleState.Disabled) && !node.Actions.IsEmpty;

    private static Option<float> Distance(SKRect origin, SKRect candidate, Bearing toward) {
        SKRect Facing(SKRect rect)
            => new SKRect(toward.Sign * toward.Along.Of(rect.Location), toward.Along.Cross.Of(rect.Location), toward.Sign * toward.Along.End(rect), toward.Along.Cross.End(rect)).Standardized;
        (SKRect exit, SKRect entry) = (Facing(origin), Facing(candidate));
        float overlap = float.Min(exit.Right, entry.Right) - float.Max(exit.Left, entry.Left);
        float aligned = float.Min(exit.Bottom, entry.Bottom) - float.Max(exit.Top, entry.Top);
        float gap = float.Max(0f, float.Max(entry.Top - exit.Bottom, exit.Top - entry.Bottom));
        float weight = toward.Along.Map(horizontal: HorizontalOrthogonalWeight, vertical: VerticalOrthogonalWeight);
        float ahead = float.Hypot(float.Max(0f, entry.Left - exit.Right), gap);
        return (Ahead: entry.Left >= exit.Right || (entry.Left >= exit.Left && entry.Right > exit.Right && aligned > 0f), Aligned: aligned, Overlap: overlap) switch {
            (false, _, _) => None,
            (true, > 0f, > 0f) => Some(ahead + gap * weight - AlignWeight * float.Min(aligned / exit.Height, 1f) - MathF.Sqrt(overlap * aligned)),
            (true, > 0f, _) => Some(ahead + gap * weight - AlignWeight * float.Min(aligned / exit.Height, 1f)),
            (true, _, _) => Some(ahead + (gap + exit.Height / 2f) * weight),
        };
    }
}

internal sealed record OpenedView(LayoutNode Owner, View.Opening Opening) {
    internal Key Pane => new Key.Path(Owner.Path);
    internal Seq<Key> Anchor => Owner.Path;
    internal Seq<Act> Acts => Opening.Trigger.Acts;
    internal Option<NodaTime.Duration> Delay => Opening.Trigger.Hovered;
    internal bool Dismisses => Opening.Dismissed.IsSome || !Acts.IsEmpty || Opening.Trigger is Trigger.Typed;

    internal bool Holds(Seq<Key> path) => path.Head == Some(Pane);
}

internal sealed record Openings {

    // --- [STATE]

    internal static Openings Idle { get; } = new();

    private static readonly Snapshot<Unit> s_commands = new([unit], static (_, _) => unitIO);

    internal HashMap<Seq<Key>, Option<SKPoint>> Open { get; init; }
    internal HashMap<Seq<Key>, Focus> Returns { get; init; }

    // --- [VIEWS]

    internal static Seq<OpenedView> Triggered(HitMap map)
        => map.Panes.Filter(pane => !map.Inert(pane.Tree.Pane)).Bind(static pane => pane.Tree.Layout.Preorder).Choose(static layout => layout.View switch {
            View.Opening opening => Some(new OpenedView(layout, opening)),
            { Behavior.Menu.IsEmpty: false } view => Some(new OpenedView(layout, new View.Opening(view, new Lazy<View>(() => new Controls.Menu<Unit>(view.Behavior.Menu.Map(static Row<Unit> (command) => command), s_commands))) {
                Trigger = new Trigger.Secondary(),
                Tier = Tier.Menu,
            })),
            View => None,
        }).Strict();

    internal Seq<OpenedView> Layers(HitMap map) => Triggered(map).Filter(held => Open.ContainsKey(held.Anchor));

    internal static Seq<OpenedView> Anchoring(HitMap map, Seq<Key> path) => Triggered(map).Filter(held => held.Anchor == path);

    internal Seq<PaneContent> Panes(HitMap map, Stage stage)
        => Layers(map).Filter(held => map.Staged(held.Anchor).Exists(owner => owner.IntersectsWith(stage.Bounds))).Map(held => new PaneContent(held.Pane, Open.Find(held.Anchor).Flatten().Match(
                Some: static _ => (Place)new Place.Pointer(),
                None: () => new Place.Beside(Some(held.Pane))),
            held.Opening.Tier, held.Opening.Opened.Value) {
            Entrance = Some<Entrance>(new Entrance.Grow(new Key.Path(held.Anchor))),
        });

    // --- [TRANSITIONS]

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Toggled(Seq<OpenedView> shown, OpenedView held, Option<SKPoint> at) {
        Option<SKPoint> pointed = at.Filter(_ => held.Opening.Trigger.AtPointer);
        (Openings Next, Seq<IO<Unit>> Dismissed) others = Closed(shown.Filter(open => open.Dismisses && open.Anchor != held.Anchor && !open.Holds(held.Anchor)));
        return (Open.ContainsKey(held.Anchor), pointed.IsSome) switch {
            (true, false) => Closed([held]),
            _ => (others.Next with { Open = others.Next.Open.AddOrUpdate(held.Anchor, pointed) }, others.Dismissed),
        };
    }

    internal (Openings Next, Seq<IO<Unit>> Dismissed) Closed(Seq<OpenedView> closing)
        => (this with { Open = Open.RemoveRange(closing.Map(static held => held.Anchor)) }, closing.Filter(held => Open.ContainsKey(held.Anchor)).Choose(static held => held.Opening.Dismissed));

    internal Openings Typed(HitMap map, Seq<Key> focus)
        => this with { Open = Triggered(map).Filter(held => held.Opening.Trigger is Trigger.Typed && focus.StartsWith(held.Anchor)).Fold(Open, static (open, held) => open.TryAdd(held.Anchor, None)) };

    internal Seq<OpenedView> Picked(HitMap map, Seq<Key> owner)
        => Layers(map).Filter(held => held.Holds(owner) && owner.Inits.Exists(prefix =>
            map.Tree(prefix).Bind(tree => tree.Index.Find(prefix)).Exists(static layout => layout.View.Spoken.Role.Exists(static role => role.Picks))));

    // --- [TIMING]

    internal bool Over(HitMap map, OpenedView held, Option<(Key Pane, SKPoint At)> pointer)
        => pointer.Exists(at => Contains(map, held.Anchor, at) || (Open.ContainsKey(held.Anchor) && map.Frame(held.Pane).Exists(frame => frame.Pane == at.Pane)));

    internal HashMap<Seq<Key>, NodaTime.Duration> Pending(HitMap map, Option<(Key Pane, SKPoint At)> pointer)
        => toHashMap(Triggered(map).Filter(held => !Open.ContainsKey(held.Anchor) && Over(map, held, pointer)).Choose(static held => held.Delay.Map(delay => (held.Anchor, delay))));

    private static bool Contains(HitMap map, Seq<Key> path, (Key Pane, SKPoint At) at)
        => map.Tree(path).Exists(tree => tree.Pane == at.Pane && tree.Visible(path).Exists(shown => shown.Contains(at.At)));
}
