using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StageLayout(Stage Stage, SolvedTheme Theme, Shaping Shaping) {

    // --- [STATE]

    private static readonly Key s_scrim = new Key.Named("scrim");
    private static readonly Key s_help = new Key.Named("help");
    private static readonly Key s_refusal = new Key.Named("refusal");
    private static readonly Key s_flight = new Key.Named("flight");

    internal HashMap<Seq<Key>, Fin<ImageSource>> Pictures { get; init; }
    internal Seq<PaneContent> Contents { get; init; }
    internal HashMap<Key, PaneContent> Asked { get; init; }
    internal HashMap<Key, PaneTree> Trees { get; init; }
    internal Seq<PaneFrame> Frames { get; init; }
    internal HashMap<Key, PaneFrame> Closing { get; init; }
    internal HashMap<Key, Seq<Key>> Flights { get; init; }
    internal HashMap<Key, AccessibilityTree> Spoken { get; init; }
    internal HashMap<Key, Error> Unfit { get; init; }
    internal Openings Openings { get; init; } = Openings.Idle;
    internal Tweens Tweens { get; init; } = Tweens.Idle;
    internal HashSet<Seq<Key>> Animated { get; init; }
    internal NodaTime.Duration LastTick { get; init; }

    // --- [DERIVED]

    internal HitMap Map => new(Frames.Rev().Choose(frame => Trees.Find(frame.Pane).Map(tree => (frame, tree))));

    internal FocusOrder Order => FocusOrder.Of(Frames.Choose(frame => Spoken.Find(frame.Pane).Map(tree => (frame, tree))));

    internal Seq<(Seq<Key> Path, ItemPicture.Live Picture, SKSizeI Size, SKRect Frame, SKRect Clip)> Pictured
        => (from frame in Frames
            from tree in Trees.Find(frame.Pane).ToSeq()
            from well in tree.Pictured
            let pixels = Capture.Pixels(well.Size, Stage.Scale)
            where pixels is { Width: > 0, Height: > 0 }
            select (well.Path, well.Picture, pixels, NodePlace.Absolute(well.Frame, frame.Frame.Location), NodePlace.Absolute(well.Clip, frame.Frame.Location))).Strict();

    internal Seq<Seq<Key>> Clocks
        => (Frames.Choose(frame => Trees.Find(frame.Pane)).Bind(static tree => tree.Timed.Map(static layout => layout.Path)) + toSeq(Animated)).Filter(path =>
            Node(path).Exists(layout => layout.Style.Motion.Map(
                full: true,
                less: path.Inits.Exists(above => Node(above).Exists(static held => held.Style.Phase.Has(StyleState.Busy))),
                none: false)));

    internal Option<SKSize> Preferred(Key pane, SKSize offered) => Trees.Find(pane).Map(tree => tree.Preferred(offered));

    internal Option<(PaneFrame Frame, PaneTree Tree)> Movable(HitMap map, Key pane)
        => from content in Asked.Find(pane)
           where content.Place is Place.Floating { Movable: true }
           from frame in map.Frame(pane)
           from tree in Trees.Find(pane)
           select (frame, tree);

    internal Option<Seq<Key>> Resolved(Key key) => Trees.Values.ToSeq().Bind(static tree => tree.Index.Keys.ToSeq()).Find(path => Named(path, key));

    internal Option<(SKRect At, Option<Key> Region)> Located(HitMap map, Key key)
        => Stage.Targets.Find(key).Map(static point => (At: SKRect.Create(point, SKSize.Empty), Region: Option<Key>.None)) | Resolved(key).Bind(path => Staged(map, path));

    private static Option<(SKRect At, Option<Key> Region)> Staged(HitMap map, Seq<Key> path) => map.Staged(path).Map(at => (At: at, Region: map.Region(path)));

    internal static bool Named(Seq<Key> path, Key key) => new Key.Path(path) == key || path.Last == Some(key);

    private Option<LayoutNode> Node(Seq<Key> path) => path.Head.Bind(Trees.Find).Bind(tree => tree.Index.Find(path));

    // --- [ARRANGEMENT]

    internal Fin<(StageLayout Next, Turn Turn)> Arranged(Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now)
        => Arranged(Wanted(Map, pointers), pointers, live, now);

    private Fin<(StageLayout Next, Turn Turn)> Arranged(Seq<PaneContent> asked, Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now)
        => Laid(asked, pointers, live, now).Bind(Fin<(StageLayout Next, Turn Turn)> (laid) => laid.Next.Wanted(laid.Next.Map, pointers) switch {
            var wanted when wanted.Map(static content => content.Pane) == asked.Map(static content => content.Pane) => laid,
            var wanted => laid.Next.Arranged(wanted, pointers, live, now).Map(next => (next.Next, laid.Turn.Combine(next.Turn))),
        });

    private Seq<PaneContent> Wanted(HitMap map, Pointers pointers)
        => (Contents.Filter(content => content.Place is not Place.Pointer || (!Stage.Moving && pointers.Capture.IsNone && pointers.Pointer.IsSome))
            + pointers.Help.Map(help => new PaneContent(s_help, new Place.Beside(Some(s_help)), Tier.Tag, help.Content)).ToSeq()
            + pointers.Rejected(map).Map(refusal => new PaneContent(s_refusal, new Place.Beside(Some(s_refusal)), Tier.Tag,
                new View.Layers(new View.Text(refusal.Reason.Message) { Role = TypeRole.Note }) {
                    Style = new Look(StyleRole.Tag) { States = [StyleState.Refused] },
                })).ToSeq()
            + Openings.Panes(map, Stage))
            .Bind(content => (content.Tier == Tier.Modal) switch {
                true => Seq(Scrim(content.Pane), content),
                false => Seq(content),
            });

    private static PaneContent Scrim(Key pane)
        => new(s_scrim.Under(pane), new Place.Floating(UnitPoint.Center) { Region = Region.Stage }, Tier.Body,
            new View.Layers { Style = new Look(StyleRole.Scrim), BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) }) {
            Width = Sizing.Fill,
            Entrance = Some<Entrance>(new Entrance.Fade()),
        };

    private Fin<(StageLayout Next, Turn Turn)> Laid(Seq<PaneContent> asked, Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now) {
        HitMap map = Map;
        Seq<OpenedView> views = Openings.Layers(map);
        HashMap<Key, PaneContent> byPane = toHashMap(asked.Map(static content => (content.Pane, content)));
        (Seq<PaneFrame> frames, HashMap<Key, Error> unfit) = PaneLayout.Of(Stage, Theme, Theme.Host.Format.Culture, asked.Map(content => Asking(map, views, content, pointers, live)));
        return frames.Choose(frame => byPane.Find(frame.Pane).Map(content => Keyed(frame, content)))
            .Traverse(held => Reconciled(held.Frame, held.Content, live).Map(laid => (held.Frame, held.Content, Laid: laid)))
            .As()
            .Map(laid => (this with { Unfit = unfit }).Framed(map, laid, pointers.Grip, now));
    }

    private PaneAsk Asking(HitMap map, Seq<OpenedView> views, PaneContent content, Pointers pointers, Func<StageLayout, HashSet<LiveState>> live) {
        Option<(SKRect At, Option<Key> Region)> source = Source(map, views, content, pointers);
        PaneAsk ask = new(content.Pane, content.Place, content.Tier, content.Width, width => Fitted(content, width, live)) {
            Height = content.Height,
            Source = source.Map(static held => held.At),
            Region = source.Bind(static held => held.Region),
        };
        PaneAsk opened = views.Find(view => view.Pane == content.Pane).Match(
            Some: view => ask with { Side = view.Opening.Side, Flips = view.Opening.Flips, Gap = view.Opening.Gap },
            None: () => ask);
        return pointers.Grip.Filter(grip => grip.Owner.Head == Some(content.Pane)).Match(
            Some: grip => opened with { Moved = grip.At, Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new Metric.Points(width))).IfNone(opened.Width) },
            None: () => opened);
    }

    private Option<(SKRect At, Option<Key> Region)> Source(HitMap map, Seq<OpenedView> views, PaneContent content, Pointers pointers)
        => views.Find(view => view.Pane == content.Pane).Bind(Option<(SKRect At, Option<Key> Region)> (view) =>
                Openings.Open.Find(view.Anchor).Flatten().Map(point => (At: SKRect.Create(point, SKSize.Empty), Region: map.Region(view.Anchor))) | Staged(map, view.Anchor))
            | pointers.Help.Filter(_ => content.Pane == s_help).Bind(help => Staged(map, help.Node))
            | pointers.Rejected(map).Filter(_ => content.Pane == s_refusal).Bind(refusal => Staged(map, refusal.Node))
            | content.Place switch {
                Place.Beside { Source: var source } => source.Bind(key => Located(map, key)),
                Place.Pointer => pointers.Pointer.Bind(at => map.Frame(at.Pane).Map(frame => (At: SKRect.Create(frame.Frame.Location + at.At, SKSize.Empty), frame.Region))),
                Place.Panel or Place.Floating or Place.Modal => None,
            };

    private SKSize Fitted(PaneContent content, float width, Func<StageLayout, HashSet<LiveState>> live) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        LayoutPass pass = Pass(prior, content, width, live);
        Cascade root = Cascade.Root(Theme, prior.Map(static tree => tree.Colors).IfNone(() => Theme.Over(content.Tier, None)), content.Tier);
        return Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(content.Pane), content.Content, prior.Map(static tree => tree.Layout)), new SKSize(width, Stage.Bounds.Height));
    }

    private Fin<Reconciliation> Reconciled(PaneFrame frame, PaneContent content, Func<StageLayout, HashSet<LiveState>> live) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        return Reconciliation.Of(prior, content, Cascade.Root(Theme, Theme.Over(content.Tier, Beneath(frame)), content.Tier), frame.Frame.Size, Pass(prior, content, frame.Frame.Width, live), Pictures);
    }

    private LayoutPass Pass(Option<PaneTree> prior, PaneContent content, float width, Func<StageLayout, HashSet<LiveState>> live)
        => prior.Fold(
            new LayoutPass(
                [],
                live(this).Filter(state => state.Path.Head == Some(content.Pane))
                    .Fold(HashMap<Seq<Key>, HashSet<StyleState>>(), static (held, state) => held.AddOrUpdate(state.Path, tones => tones.TryAdd(state.Tone), () => HashSet(state.Tone))),
                Shaping,
                Theme.Host.Format,
                content.Tier,
                width),
            static (pass, tree) => pass with { Prior = tree.Index, Shown = tree.Shown });

    private Option<(float Darkest, float Lightest)> Beneath(PaneFrame frame) {
        Option<SKRect> window = Stage.Detached(frame.Region);
        Seq<(float Darkest, float Lightest)> under = Stage.Regions
            .Filter(region => region.Window == window && region.Frame.IntersectsWith(frame.Frame))
            .Choose(region => region.Beneath.Bind(field => field.Over(frame.Frame))).Strict();
        return under.Head.Map(first => under.Tail.Fold(first, static (held, next) =>
            (float.Min(held.Darkest, next.Darkest), float.Max(held.Lightest, next.Lightest))));
    }

    private static (PaneFrame Frame, PaneContent Content) Keyed(PaneFrame frame, PaneContent content)
        => frame.Region.Filter(_ => content.Place is Place.Floating { Region: var spread } && spread == Region.Each).Match(
            Some: region => (frame with { Pane = region.Under(content.Pane) }, content with { Pane = region.Under(content.Pane) }),
            None: () => (frame, content));

    private (StageLayout Next, Turn Turn) Framed(HitMap map, Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid, Option<PointerCapture.Pane> grip, NodaTime.Duration now) {
        HashMap<Key, PaneTree> trees = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Tree)));
        HashMap<Key, PaneFrame> leaving = toHashMap(Frames.Filter(frame => !trees.ContainsKey(frame.Pane)).Map(static frame => (frame.Pane, frame)));
        Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> flights = Flying(trees, laid);
        Tweens entered = laid.Fold(Tweens, (held, pane) => Trees.Find(pane.Frame.Pane).Match(
            Some: prior => held.Started(Some(prior), pane.Laid.Tree, now).Restyled(prior, pane.Laid.Tree, now),
            None: () => held).Moved(
                pane.Frame.Pane,
                (Frames.Find(frame => frame.Pane == pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now))
                    | Closing.Find(pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now)))
                    .IfNone(() => Entered(map, pane.Frame, pane.Content, pane.Laid.Tree.Layout)),
                new Tween(pane.Frame.Frame, Fraction.MaxValue),
                (Frames.Exists(frame => frame.Pane == pane.Frame.Pane) || Closing.ContainsKey(pane.Frame.Pane), Thrown(pane.Content), grip.Exists(held => held.Owner.Head == Some(pane.Frame.Pane))) switch {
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
        return ((this with {
            Trees = trees.AddOrUpdateRange(Trees.Filter((pane, _) => leaving.ContainsKey(pane) || Closing.ContainsKey(pane)).Filter((pane, _) => !trees.ContainsKey(pane)).AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Tree))),
            Frames = laid.Map(static held => held.Frame).Strict(),
            Closing = Closing.Filter((pane, _) => !trees.ContainsKey(pane)).AddOrUpdateRange(leaving.AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, new PaneFrame(flight.Pane, flight.From, PanePlane.Above, Side.Near)))),
            Asked = Asked.Filter((pane, _) => leaving.ContainsKey(pane) || Closing.ContainsKey(pane)).AddOrUpdateRange(laid.Map(static held => (held.Frame.Pane, held.Content))),
            Flights = Flights.AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Lands))),
            Tweens = tweens,
        }).Respoken(laid.Map(static held => held.Frame.Pane)), Turn.Empty with { Damaged = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Damage))) });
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
        float middle = Stage.Detached(frame.Region).IfNone(Stage.Bounds).MidX;
        return (root.Style.Motion == MotionLevel.Full, Arrival(content, frame)) switch {
            (_, Entrance.Cut) => final,
            (false, Entrance) or (true, Entrance.Fade) => final with { Alpha = Fraction.MinValue },
            (true, Entrance.Slide slide) => final with {
                Frame = NodePlace.Absolute(frame.Frame, slide.From.Map(
                    near: new SKPoint(frame.Frame.MidX < middle ? -frame.Frame.Width : frame.Frame.Width, 0f),
                    far: new SKPoint(frame.Frame.MidX < middle ? frame.Frame.Width : -frame.Frame.Width, 0f),
                    top: new SKPoint(0f, -frame.Frame.Height),
                    bottom: new SKPoint(0f, frame.Frame.Height))),
            },
            (true, Entrance.Grow grow) => new Tween(Located(map, grow.Out).Map(static held => held.At).IfNone(frame.Frame), Fraction.MinValue),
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

    // --- [RECONCILIATION]

    internal (StageLayout Next, Turn Turn) Applied(Reconciliation change)
        => Trees.Find(change.Tree.Pane).Exists(held => ReferenceEquals(held, change.Tree)) switch {
            true => (this, Turn.Empty),
            false => ((this with { Trees = Trees.AddOrUpdate(change.Tree.Pane, change.Tree) }).Respoken([change.Tree.Pane]), Turn.Empty.Damaging(change.Tree.Pane, change.Damage)),
        };

    internal (StageLayout Next, Turn Turn) Relaid(Seq<Key> panes, Func<StageLayout, HashSet<LiveState>> live)
        => panes.Fold((Next: this, Turn: Turn.Empty), (held, pane) =>
            (from frame in held.Next.Frames.Find(frame => frame.Pane == pane)
             from content in held.Next.Asked.Find(pane)
             from laid in held.Next.Reconciled(frame, content, live).ToOption()
             let applied = held.Next.Applied(laid)
             select (applied.Next, held.Turn.Combine(applied.Turn))).IfNone(held));

    internal (StageLayout Next, Turn Turn) Listing(StageLayout prior, Func<StageLayout, HashSet<LiveState>> live)
        => Relaid(Frames.Choose(frame => Trees.Find(frame.Pane)).Filter(tree => !prior.Trees.Find(tree.Pane).Exists(held => ReferenceEquals(held, tree)))
            .Filter(tree => Asked.Find(tree.Pane).Exists(content => !Layouts.Listed(Pass(Some(tree), content, tree.Window.Width, live), tree.Layout)))
            .Map(static tree => tree.Pane), live);

    internal (StageLayout Next, Turn Turn) Overlaid(HashMap<Seq<Key>, View> wanted)
        => toSeq(wanted.Keys).Concat(Trees.Values.ToSeq().Bind(static tree => tree.Fragments.Keys.ToSeq())).Distinct().Fold((Next: this, Turn: Turn.Empty), (held, path) =>
            (from tree in path.Head.Bind(held.Next.Trees.Find)
             where wanted.Find(path) != tree.Fragments.Find(path).Map(static layout => layout.View)
             let applied = held.Next.Applied(tree.Fragment(path, wanted.Find(path)))
             select (applied.Next, held.Turn.Combine(applied.Turn))).IfNone(held));

    internal StageLayout Respoken(Seq<Key> panes) {
        HitMap map = Map;
        HashSet<Seq<Key>> open = toHashSet(Openings.Open.Keys);
        return this with { Spoken = Spoken.AddOrUpdateRange(panes.Choose(pane => Trees.Find(pane).Map(tree => (pane, AccessibilityTree.Of(map, tree, open))))) };
    }

    internal StageLayout Animating(Key pane, HashSet<Key> nodes)
        => this with {
            Animated = Animated.Filter(path => path.Head != Some(pane))
                .Union(Trees.Find(pane).Map(tree => toHashSet(tree.Index.Keys.Filter(path => nodes.Exists(node => Named(path, node))))).IfNone([])),
        };

    // --- [MOTION]

    internal (StageLayout Next, Turn Turn) Faded(StageLayout prior, HashSet<LiveState> was, HashSet<LiveState> active, NodaTime.Duration now)
        => Frames.Choose(frame => Trees.Find(frame.Pane)).Fold(
            (Next: this with { Tweens = Tweens.Pruned(Trees) }, Turn: Turn.Empty),
            (held, tree) => {
                (Tweens next, Damage damage) = held.Next.Tweens.Fading(prior.Trees.Find(tree.Pane).IfNone(tree), tree, was, active, now);
                return (held.Next with { Tweens = next }, held.Turn.Damaging(tree.Pane, damage));
            });

    internal (StageLayout Next, Turn Turn) Ticked(NodaTime.Duration now) {
        HitMap map = Map;
        (Tweens ticked, HashMap<Key, Damage> reach) = Tweens.Tick(Trees, toHashSet(Closing.Keys), LastTick, now);
        HashSet<Key> closed = toHashSet(Closing.Keys.Filter(pane => ticked.Closed(pane, now)));
        Seq<Seq<Key>> landed = Flights.Filter((pane, _) => closed.Contains(pane)).Values.ToSeq().Strict();
        return (this with {
                Tweens = ticked with { Leaving = ticked.Leaving.RemoveRange(closed.Map(static pane => Seq(pane))), Panes = ticked.Panes.RemoveRange(closed) },
                Closing = Closing.RemoveRange(closed),
                Trees = Trees.RemoveRange(closed),
                Asked = Asked.RemoveRange(closed),
                Flights = Flights.RemoveRange(closed),
                LastTick = now,
            },
            (toSeq(reach.AsIterable()).Map(static entry => (Pane: entry.Key, Damage: entry.Value))
                + (Clocks + landed).Choose(path => map.Tree(path).Bind(tree => tree.Bounds(path).Map(bounds => (tree.Pane, Damage: new Damage([bounds]))))))
                .Fold(Turn.Empty, static (held, entry) => held.Damaging(entry.Pane, entry.Damage)));
    }

    // --- [PAINTING]

    internal Painting Painted(Key pane, View view, NodaTime.Duration now) {
        LayoutPass pass = new([], [], Shaping, Theme.Host.Format, Tier.Tag, Stage.Bounds.Width);
        Cascade root = Cascade.Root(Theme, Trees.Find(pane).Map(static tree => tree.Colors).IfNone(() => Theme.Over(Tier.Tag, None)), Tier.Tag);
        return new(Layouts.Arrange(pass, root, pane, view, Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(pane), view, None), Stage.Bounds.Size)), Shaping, now);
    }

    internal MountedPane Mounted(PaneFrame frame, PaneTree tree, HashSet<LiveState> active, Option<Focus> focus, Pointers pointers, Option<TextSession> entering, NodaTime.Duration now) {
        Tween tween = Tweens.Pane(frame.Pane, new Tween(frame.Frame, Fraction.MaxValue), now);
        return new MountedPane(frame.Pane, frame.Plane, SKRect.Create(tween.Frame.Location, frame.Frame.Size), tween.Frame, (float)tween.Alpha,
            new Painting(tree.Layout, Shaping, now) {
                Shifts = tree.Shifts,
                Scrollers = tree.Scrollers,
                Tweens = Landing(Tweens.Tweened(tree, now), tree.Pane),
                Leaving = Tweens.Departures(tree.Pane, now).Filter(departure => !(Closing.ContainsKey(tree.Pane) && ReferenceEquals(departure.Last, tree.Layout))),
                Overlays = toHashMap(toSeq(tree.Fragments.AsIterable()).Choose(entry => tree.At(entry.Key).Map(plot => (entry.Key, (plot, entry.Value))))),
                Tones = Tweens.Tones(tree.Pane, active, now),
                Ring = focus.Filter(held => held.Traversed && held.Node.Head == Some(tree.Pane) && Stage.Activity == Activity.Active)
                    .Bind(held => tree.FocusRing(held.Node).Map(ring => (ring, Tweens.Fades.Find(new LiveState(held.Node, StyleState.Focused)).Map(fade => (float)fade.At(now)).IfNone(1f)))),
                Pointer = from at in pointers.At(tree.Pane) from path in pointers.Hover.Head select (path, at),
                Backed = toHashSet(tree.Index.Values.ToSeq().Filter(static layout => layout.Style.Backdrop.IsSome).Map(static layout => layout.Path)),
                Entering = entering.Filter(session => session.Pane == tree.Pane),
            }) {
            Region = frame.Region,
            Backdrops = tree.Backdrops,
            Captured = Asked.Find(frame.Pane).Exists(static content => content.Captured),
        };
    }

    private HashMap<Seq<Key>, Tweened> Landing(HashMap<Seq<Key>, Tweened> tweened, Key pane)
        => tweened.AddOrUpdateRange(Flights.Values.ToSeq().Filter(path => path.Head == Some(pane)).Map(path => (path, tweened.Find(path).IfNone(static () => new Tweened()) with { Opacity = Some(0f) })));
}
