using System.Collections.Concurrent;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Presentation.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StageLayout(Stage Stage, SolvedTheme Theme, Shaping Shaping) {

    // --- [STATE]

    internal HashMap<Seq<Key>, Fin<ImageSource>> Pictures { get; init; }
    internal Seq<PaneContent> Contents { get; init; }
    internal HashMap<Key, PaneContent> Asked { get; init; }
    internal HashMap<Key, PaneTree> Trees { get; private init; }
    internal Seq<PaneFrame> Frames { get; private init; }
    internal HashMap<Key, PaneFrame> Closing { get; init; }
    internal HashMap<Key, Seq<Key>> Flights { get; init; }
    internal HashMap<Key, AccessibilityTree> Spoken { get; init; }
    private HashMap<Key, PaneTree> SpokenTrees { get; init; }
    private HashSet<Seq<Key>> SpokenOpenings { get; init; }
    internal HashMap<Key, PresentationReason> Unfit { get; init; }
    internal Openings Openings { get; init; } = Openings.Idle;
    internal Tweens Tweens { get; init; } = Tweens.Idle;
    internal HashSet<Seq<Key>> Animated { get; init; }
    internal NodaTime.Duration LastTick { get; init; }

    // --- [DERIVED]

    internal StageLayout Revealed => (this with {
        Tweens = Tweens.Idle,
        Closing = [],
        Trees = Trees.RemoveRange(Closing.Keys),
        Asked = Asked.RemoveRange(Closing.Keys),
        Flights = [],
    }).Indexed([], []);

    internal HitMap Map { get; private init; } = new([]);

    internal FocusOrder Order { get; private init; } = new([], []);

    internal Seq<(Seq<Key> Path, ItemPicture.Live Picture, SKSizeI Size, SKRect Frame, SKRect Clip)> Pictured(LivePicturePolicy policy)
        => (from frame in Frames
            from tree in Trees.Find(frame.Pane).ToSeq()
            let shownTree = Map.Sampled.Find(frame.Pane).IfNone(tree)
            let shownFrame = Map.SampledFrames.Find(frame.Pane).IfNone(frame)
            let sampledWells = ReferenceEquals(shownTree, tree)
                ? HashMap<Seq<Key>, (SKRect Frame, SKRect Clip)>()
                : toHashMap(shownTree.Pictured.Map(static item => (item.Path, (item.Frame, item.Clip))))
            from well in tree.Pictured
            let pixels = policy.Resolved(well.Policy).ResolvePixels(well.Footprint, Stage.Scale, Some(well.Fit))
            where pixels is { Width: > 0, Height: > 0 }
            let liveGeometry = sampledWells.Find(well.Path).IfNone((well.Frame, well.Clip))
            select (well.Path, well.Picture, pixels,
                NodePlace.Absolute(liveGeometry.Frame, shownFrame.Frame.Location),
                NodePlace.Absolute(liveGeometry.Clip, shownFrame.Frame.Location))).Strict();

    internal Seq<Seq<Key>> Clocks
        => (Frames.Choose(frame => Trees.Find(frame.Pane)).Bind(static tree => tree.Timed.Map(static layout => layout.Path)) + toSeq(Animated))
            .Filter(path => Node(path).Exists(static layout => layout.Style.Motion == MotionLevel.Full) && IsConservativelyVisible(path));

    internal bool HasVisibleMotion
        => Tweens.Running && (
            !Tweens.Panes.IsEmpty
            || !Closing.IsEmpty
            || Tweens.Fades.Keys.Any(state => IsConservativelyVisible(state.Path))
            || Tweens.Transitions.Keys.Any(IsConservativelyVisible)
            || Tweens.Transforms.Keys.Any(IsConservativelyVisible)
            || Tweens.Planes.Keys.Any(IsConservativelyVisible)
            || Tweens.Figures.Keys.Any(IsConservativelyVisible)
            || Tweens.Leaving.AsIterable().Any(entry => IsExitVisible(entry.Key, entry.Value)));

    internal Option<SKSize> Preferred(Key pane, SKSize offered) => Trees.Find(pane).Map(tree => tree.Preferred(offered));

    internal Option<(PaneFrame Frame, PaneTree Tree)> Movable(Key pane)
        => from content in Asked.Find(pane)
           where content.Place is Place.Floating { Movable: true }
           from frame in Map.Frame(pane)
           from tree in Trees.Find(pane)
           select (frame, tree);

    internal Option<Seq<Key>> Resolved(Key key) => Trees.Values.ToSeq().Bind(static tree => tree.Index.Keys.ToSeq()).Find(key.Ends);

    internal bool IsConservativelyVisible(Seq<Key> path)
        => Stage.Activity != Activity.Hidden && path.Head.Exists(pane => Closing.ContainsKey(pane)
            || Openings.Open.Keys.Any(anchor => anchor.StartsWith(path))
            || Map.Frame(pane).Exists(target =>
                Trees.Find(pane).Exists(tree => VisibleIn(tree, target, path))
                || Map.Sampled.Find(pane).Exists(tree => VisibleIn(tree, Map.SampledFrames.Find(pane).IfNone(target), path))));

    private bool VisibleIn(PaneTree tree, PaneFrame frame, Seq<Key> path) {
        SKRect bounds = Stage.Detached(frame.Region).IfNone(Stage.Bounds);
        return (from layout in tree.Index.Find(path)
                from place in tree.Places.Find(path)
                from extents in Damage.Extents(layout, place)
                select extents).Exists(extents =>
            NodePlace.Absolute(extents, frame.Frame.Location).IntersectsWith(bounds)
            || tree.Sampling.Exists(glass => glass.Reach.IntersectsWith(extents)
                && NodePlace.Absolute(glass.Bounds, frame.Frame.Location).IntersectsWith(bounds)));
    }

    internal bool IsExitVisible(Seq<Key> path, Exit exit)
        => Stage.Activity != Activity.Hidden && path.Head.Exists(pane => Closing.ContainsKey(pane)
            || Map.PresentedFrame(pane).Exists(frame => Damage.Extents(exit.Last, exit.Place)
                .Exists(extents => NodePlace.Absolute(extents, frame.Frame.Location)
                    .IntersectsWith(Stage.Detached(frame.Region).IfNone(Stage.Bounds)))));

    private bool IsPaneVisible(PaneFrame frame, NodaTime.Duration now) {
        SKRect stageBounds = Stage.Detached(frame.Region).IfNone(Stage.Bounds);
        return Stage.Activity != Activity.Hidden && (frame.Frame.IntersectsWith(stageBounds)
            || Tweens.Pane(frame.Pane, new Tween(frame.Frame, Fraction.MaxValue), now).Bounds().IntersectsWith(stageBounds));
    }

    private Option<(SKRect At, Option<Key> Region)> Located(Key key)
        => Stage.Targets.Find(key).Map(static point => (At: SKRect.Create(point, SKSize.Empty), Region: Option<Key>.None)) | Resolved(key).Bind(Staged);

    private Option<(SKRect At, Option<Key> Region)> Staged(Seq<Key> path) => Map.Staged(path).Map(at => (At: at, Region: Map.Region(path)));

    private Option<LayoutNode> Node(Seq<Key> path) => path.Head.Bind(Trees.Find).Bind(tree => tree.Index.Find(path));

    // --- [ARRANGEMENT]

    internal Fin<(StageLayout Next, Dispatch Dispatch)> Arranged(Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now, bool resizing)
        => Arranged(Wanted(pointers), pointers, live, now, resizing);

    private Fin<(StageLayout Next, Dispatch Dispatch)> Arranged(Seq<PaneContent> asked, Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now, bool resizing)
        => Laid(asked, pointers, live, now, resizing).Bind(Fin<(StageLayout Next, Dispatch Dispatch)> (laid) => laid.Next.Wanted(pointers) switch {
            var wanted when wanted.Map(static content => content.Pane) == asked.Map(static content => content.Pane) => laid,
            var wanted => laid.Next.Arranged(wanted, pointers, live, now, resizing).Map(next => (next.Next, laid.Dispatch.Combine(next.Dispatch))),
        });

    private Seq<PaneContent> Wanted(Pointers pointers)
        => (Contents.Filter(content => content.Place is not Place.Pointer pointer
                || (!Stage.Moving && pointers.Capture.IsNone && (pointer.Anchor.IsSome || pointers.Pointer.IsSome)))
            + pointers.Help.Map(help => new PaneContent(Key.Slot.Help, new Place.Beside(Some(Key.Slot.Help)), Tier.Tag,
                new View.Layers(help.Content) { Style = new(StyleRole.Tooltip) })).ToSeq()
            + pointers.Rejected(Map).Map(refusal => new PaneContent(Key.Slot.Refusal, new Place.Beside(Some(Key.Slot.Refusal)), Tier.Tag,
                new View.Layers(new View.Text(refusal.Reason.Message) { Role = TypeRole.Note }) {
                    Style = new Look(StyleRole.Tag) { States = [StyleState.Refused] },
                })).ToSeq()
            + Openings.Panes(this))
            .Bind(content => (content.Tier == Tier.Modal) switch {
                true => Seq(Scrim(content.Pane), content),
                false => Seq(content),
            });

    private static PaneContent Scrim(Key pane)
        => new(Key.Slot.Scrim.Under(pane), new Place.Floating(UnitPoint.Center) { Region = Region.Stage, Overlaps = true }, Tier.Body,
            new View.Layers { Style = new Look(StyleRole.Scrim), BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) }) {
            Width = Sizing.Fill,
            Height = Sizing.Fill,
            Entrance = Some<Entrance>(new Entrance.Fade()),
        };

    private Fin<(StageLayout Next, Dispatch Dispatch)> Laid(Seq<PaneContent> asked, Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now, bool resizing) {
        HashMap<Key, OpenedView> views = toHashMap(Openings.Layers(Map).Map(static view => (view.Pane, view)));
        HashSet<LiveState> states = live(this);
        Option<Seq<Key>> hovered = pointers.Hover.Head;
        HashMap<Key, PaneContent> byPane = toHashMap(asked.Map(static content => (content.Pane, content)));
        ConcurrentDictionary<(Key Pane, float Width), LayoutNode> fitted = new();
        (Seq<PaneFrame> frames, HashMap<Key, PresentationReason> unfit) = PaneLayout.Of(Stage, Theme, Theme.Host.Format.Culture,
            asked.Map(content => Asking(views.Find(content.Pane), content, pointers, states, fitted)));
        return frames.Choose(frame => byPane.Find(frame.Pane).Map(content => Keyed(frame, content)))
            .Traverse(held => Reconciled(held.Frame, held.Content, states, hovered, fitted).Map(laid => (held.Frame, held.Content, Laid: laid)))
            .As()
            .Map(laid => (this with { Unfit = unfit }).Framed(laid, pointers.Grip, now, resizing));
    }

    private PaneAsk Asking(Option<OpenedView> opening, PaneContent content, Pointers pointers, HashSet<LiveState> live,
        ConcurrentDictionary<(Key Pane, float Width), LayoutNode> fitted) {
        Option<(SKRect At, Option<Key> Region)> source = Source(opening, content, pointers);
        PaneAsk ask = new(content.Pane, content.Place, content.Tier, content.Width, width => Fitted(content, width, live, pointers.Hover.Head, fitted)) {
            Height = content.Height,
            Source = source.Map(static held => held.At),
            Region = source.Bind(static held => held.Region),
        };
        PaneAsk opened = opening.Match(
            Some: view => ask with { Side = view.Opening.Side, Flips = view.Opening.Flips, Gap = view.Opening.Gap },
            None: () => ask);
        return pointers.Grip.Filter(grip => grip.Owner.Head == Some(content.Pane)).Match(
            Some: grip => opened with { Moved = grip.At, Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new Metric.Points(width))).IfNone(opened.Width) },
            None: () => opened);
    }

    private Option<(SKRect At, Option<Key> Region)> Source(Option<OpenedView> opening, PaneContent content, Pointers pointers)
        => opening.Bind(Option<(SKRect At, Option<Key> Region)> (view) =>
                Openings.Open.Find(view.Anchor).Flatten().Map(point => (At: SKRect.Create(point, SKSize.Empty), Region: Map.Region(view.Anchor))) | Staged(view.Anchor))
            | pointers.Help.Filter(_ => content.Pane == Key.Slot.Help).Bind(help => Staged(help.Node))
            | pointers.Rejected(Map).Filter(_ => content.Pane == Key.Slot.Refusal).Bind(refusal => Staged(refusal.Node))
            | content.Place switch {
                Place.Beside { Source: var source } => source.Bind(Located),
                Place.Pointer pointer => pointer.Anchor.Map(static spot => (At: SKRect.Create((SKPoint)spot.Point, SKSize.Empty), Region: Some(spot.Region)))
                    || pointers.Pointer.Bind(at => Map.PresentedFrame(at.Pane).Map(frame => (At: SKRect.Create(frame.Frame.Location + at.At, SKSize.Empty), frame.Region))),
                Place.Panel or Place.Floating or Place.Modal => None,
            };

    private SKSize Fitted(PaneContent content, float width, HashSet<LiveState> live, Option<Seq<Key>> hovered, ConcurrentDictionary<(Key Pane, float Width), LayoutNode> fitted) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        LayoutPass pass = Pass(prior, content, width, live, hovered);
        Cascade root = Cascade.Root(Theme, prior.Map(static tree => tree.Colors).IfNone(() => Theme.Over(content.Tier, None)), content.Tier);
        LayoutNode built = Layouts.Built(pass, root, Seq(content.Pane), content.Content, prior.Map(static tree => tree.Layout));
        fitted[(content.Pane, width)] = built;
        return Layouts.Preferred(pass, built, new SKSize(width, Stage.Bounds.Height));
    }

    private Fin<Reconciliation> Reconciled(PaneFrame frame, PaneContent content, HashSet<LiveState> live, Option<Seq<Key>> hovered,
        Option<ConcurrentDictionary<(Key Pane, float Width), LayoutNode>> fitted = default) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        Cascade root = Cascade.Root(Theme, Theme.Over(content.Tier, Beneath(frame)), content.Tier);
        LayoutPass pass = Pass(prior, content, frame.Frame.Width, live, hovered);
        LayoutPass prepared = fitted.Bind(cache => cache.TryGetValue((content.Pane, frame.Frame.Width), out LayoutNode? prebuilt)
                ? Some(prebuilt) : None)
            .Filter(prebuilt => prebuilt.Cascade.Equals(root))
            .Map(prebuilt => pass with { Prior = pass.Prior.AddOrUpdateRange(prebuilt.Preorder.Map(static node => (node.Path, node))) })
            .IfNone(pass);
        return Reconciliation.Of(prior, content, root, frame.Frame.Size, prepared, Pictures);
    }

    private LayoutPass Pass(Option<PaneTree> prior, PaneContent content, float width, HashSet<LiveState> live, Option<Seq<Key>> hovered)
        => prior.Fold(
            new LayoutPass(
                [],
                live.Filter(state => state.Path.Head == Some(content.Pane))
                    .Fold(HashMap<Seq<Key>, HashSet<StyleState>>(), static (held, state) =>
                        held.AddOrUpdate(state.Path, tones => tones.TryAdd(state.Tone), () => HashSet(state.Tone))),
                Shaping,
                Theme.Host.Format,
                content.Tier,
                width) { Hovered = hovered.Filter(path => path.Head == Some(content.Pane)) },
            static (pass, tree) => pass with {
                Prior = tree.Index,
                Shown = tree.Shown,
                Changed = toHashSet((toHashSet(tree.Pass.Live.Keys).Union(pass.Live.Keys).ToSeq().Filter(path => tree.Pass.Live.Find(path) != pass.Live.Find(path))
                    + (tree.Pass.Hovered == pass.Hovered ? [] : Seq(tree.Pass.Hovered, pass.Hovered).Somes())
                    + tree.Window.Width.CompareTo(pass.Width) switch { 0 => [], _ => tree.Layout.Bearing(NodeTrait.Drawing) }).Bind(static path => path.Inits)),
            });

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

    private (StageLayout Next, Dispatch Dispatch) Framed(Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid,
        Option<PointerCapture.Pane> grip, NodaTime.Duration now, bool resizing) {
        bool reduced = Theme.Motion == MotionLevel.None;
        HashMap<Key, PaneTree> trees = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Tree)));
        Seq<(PaneFrame Frame, PaneTree Tree, PaneContent Content, TimingCurve Curve)> exits = reduced ? [] :
            (from frame in Frames
             where !trees.ContainsKey(frame.Pane)
             from tree in Trees.Find(frame.Pane).ToSeq()
             from content in Asked.Find(frame.Pane).ToSeq()
             let curve = Curve(content, frame, tree.Layout)
             where curve.Animates && IsPaneVisible(frame, now)
             select (frame, tree, content, curve)).Strict();
        HashMap<Key, PaneFrame> leaving = toHashMap(exits.Map(static exit => (exit.Frame.Pane, exit.Frame)));
        Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> flights = reduced ? [] : Flying(trees, laid);
        Tweens entered = reduced ? Tweens.Idle : laid.Fold(Tweens, (held, pane) => Trees.Find(pane.Frame.Pane).Match(
            Some: prior => resizing ? held.Sized(pane.Frame.Pane) : held.Started(Some(prior), pane.Laid.Tree, now).Restyled(prior, pane.Laid.Tree, now),
            None: () => held).Moved(
                pane.Frame.Pane,
                (Map.Frame(pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now))
                    | Closing.Find(pane.Frame.Pane).Map(was => held.Pane(pane.Frame.Pane, new Tween(was.Frame, Fraction.MaxValue), now)))
                    .IfNone(() => Entered(pane.Frame, pane.Content, pane.Laid.Tree.Layout)),
                new Tween(pane.Frame.Frame, Fraction.MaxValue),
                (Map.Frame(pane.Frame.Pane).IsSome || Closing.ContainsKey(pane.Frame.Pane),
                    Thrown(pane.Content), resizing || grip.Exists(held => held.Owner.Head == Some(pane.Frame.Pane)), pane.Laid.Tree.Layout.Style.Motion == MotionLevel.Full) switch {
                        (_, _, true, _) or (true, _, false, false) => new TimingCurve.Instant(),
                        (true, true, false, true) => Tweens.Timed(pane.Laid.Tree.Layout).Throw,
                        (true, false, false, true) => Tweens.Timed(pane.Laid.Tree.Layout).Move,
                        (false, _, false, _) => Curve(pane.Content, pane.Frame, pane.Laid.Tree.Layout),
                    },
                now));
        Tweens tweens = reduced ? Tweens.Idle : flights.Fold(exits.Fold(entered, (held, exit) =>
                held.Closing(exit.Tree, Entered(exit.Frame, exit.Content, exit.Tree.Layout), exit.Curve, now)),
            (held, flight) => held.Flying(flight.Pane, flight.Left, new Tween(flight.From, Fraction.MaxValue), new Tween(flight.To, Fraction.MaxValue), flight.Curve, now));
        return ((this with {
            Trees = reduced ? trees : trees.AddOrUpdateRange(Trees.Filter((pane, _) => leaving.ContainsKey(pane)
                || Closing.ContainsKey(pane)).Filter((pane, _) => !trees.ContainsKey(pane)).AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Tree))),
            Frames = laid.Map(static held => held.Frame).Strict(),
            Closing = reduced ? [] : Closing.Filter((pane, _) => !trees.ContainsKey(pane)).AddOrUpdateRange(leaving.AsIterable())
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane, new PaneFrame(flight.Pane, flight.From, PanePlane.Above, Side.Near)))),
            Asked = (reduced ? HashMap<Key, PaneContent>() : Asked.Filter((pane, _) => leaving.ContainsKey(pane) || Closing.ContainsKey(pane)))
                .AddOrUpdateRange(laid.Map(static held => (held.Frame.Pane, held.Content))),
            Flights = reduced ? [] : Flights.AddOrUpdateRange(flights.Map(static flight => (flight.Pane, flight.Lands))),
            Tweens = tweens,
        }).Indexed(), Dispatch.Empty with { Damaged = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Damage))) });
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
            where gone.Tree.Pane != pane.Frame.Pane && layout.Style.Motion == MotionLevel.Full
            from at in pane.Laid.Tree.Frame(layout.Path)
            let curve = layout.Style.Transition.IfNone(() => Tweens.Timed(layout).Move)
            where curve.Animates
            let flight = new Key.Path(layout.Path).Under(Key.Slot.Flight)
            select (flight, layout.Path, gone.Node.Path, gone.Tree.Flown(flight, gone.Node), gone.At, NodePlace.Absolute(at, pane.Frame.Frame.Location), curve))).Strict();
    }

    private bool Thrown(PaneContent content)
        => Asked.Find(content.Pane).Exists(was => was.Place is Place.Floating { Movable: true } held
            && content.Place is Place.Floating { Movable: true } next && held.At != next.At);

    private Tween Entered(PaneFrame frame, PaneContent content, LayoutNode root) {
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
            (true, Entrance.Grow grow) => new Tween(Located(grow.Out).Map(static held => held.At).IfNone(frame.Frame), Fraction.MinValue),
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

    internal (StageLayout Next, Dispatch Dispatch) Applied(Reconciliation change)
        => Trees.Find(change.Tree.Pane).Exists(held => ReferenceEquals(held, change.Tree)) switch {
            true => (this, Dispatch.Empty),
            false => ((this with { Trees = Trees.AddOrUpdate(change.Tree.Pane, change.Tree) })
                .Indexed(), Dispatch.Empty.Damaging(change.Tree.Pane, change.Damage)),
        };

    internal (StageLayout Next, Dispatch Dispatch) Relaid(Seq<Key> panes, Func<StageLayout, HashSet<LiveState>> live, Option<Seq<Key>> hovered)
        => panes.Fold((Next: this, Dispatch: Dispatch.Empty), (held, pane) =>
            (from frame in held.Next.Map.Frame(pane)
             from content in held.Next.Asked.Find(pane)
             from laid in held.Next.Reconciled(frame, content, live(held.Next), hovered).ToOption()
             let applied = held.Next.Applied(laid)
             select (applied.Next, held.Dispatch.Combine(applied.Dispatch))).IfNone(held));

    internal (StageLayout Next, Dispatch Dispatch) Listing(StageLayout prior, Func<StageLayout, HashSet<LiveState>> live, Option<Seq<Key>> hovered) {
        HashSet<LiveState> states = live(this);
        return Relaid(Frames.Choose(frame => Trees.Find(frame.Pane)).Filter(tree => !prior.Trees.Find(tree.Pane).Exists(held => ReferenceEquals(held, tree)))
            .Filter(tree => Asked.Find(tree.Pane).Exists(content => !Layouts.Listed(Pass(Some(tree), content, tree.Window.Width, states, hovered), tree.Layout)))
            .Map(static tree => tree.Pane), live, hovered);
    }

    internal (StageLayout Next, Dispatch Dispatch) Overlaid(HashMap<Seq<Key>, View> wanted)
        => toSeq(wanted.Keys).Concat(Trees.Values.ToSeq().Bind(static tree => tree.Fragments.Keys.ToSeq())).Distinct().Fold((Next: this, Dispatch: Dispatch.Empty), (held, path) =>
            (from tree in path.Head.Bind(held.Next.Trees.Find)
             where wanted.Find(path) != tree.Fragments.Find(path).Map(static layout => layout.View)
             let applied = held.Next.Applied(tree.Fragment(path, wanted.Find(path)))
             select (applied.Next, held.Dispatch.Combine(applied.Dispatch))).IfNone(held));

    private StageLayout Indexed() => Indexed(Map.Sampled, Map.SampledFrames);

    private StageLayout Indexed(HashMap<Key, PaneTree> sampled, HashMap<Key, PaneFrame> sampledFrames) {
        Seq<(PaneFrame Frame, PaneTree Tree)> panes = Frames.Rev().Choose(frame => Trees.Find(frame.Pane).Map(tree => (frame, tree))).Strict();
        HashSet<Seq<Key>> open = toHashSet(Openings.Open.Keys);
        return open == SpokenOpenings && panes == Map.Panes && sampled == Map.Sampled && sampledFrames == Map.SampledFrames
            ? this : SpokenLayout(panes, open, sampled, sampledFrames);
    }

    private StageLayout SpokenLayout(Seq<(PaneFrame Frame, PaneTree Tree)> panes, HashSet<Seq<Key>> open,
        HashMap<Key, PaneTree> sampled, HashMap<Key, PaneFrame> sampledFrames) {
        HitMap map = new(panes) { Sampled = sampled, SampledFrames = sampledFrames };
        HashSet<Key> expanded = toHashSet(open.SymmetricExcept(SpokenOpenings).ToSeq().Choose(static path => path.Head));
        HashMap<Key, (AccessibilityTree Tree, PaneTree Source)> built = toHashMap(map.Panes.Map(held => {
            Key pane = held.Tree.Pane;
            PaneTree presented = sampled.Find(pane).IfNone(held.Tree);
            AccessibilityTree tree = Spoken.Find(pane).Filter(_ => !expanded.Contains(pane) && map.Inert(pane) == Map.Inert(pane)
                && SpokenTrees.Find(pane).Exists(prior => ReferenceEquals(prior.Layout, presented.Layout) && prior.Offsets == presented.Offsets))
                .IfNone(() => AccessibilityTree.Of(map, presented, open));
            return (pane, (tree, presented));
        }));
        HashMap<Key, AccessibilityTree> spoken = built.Map(static entry => entry.Tree);
        HashMap<Key, PaneTree> spokenTrees = built.Map(static entry => entry.Source);
        bool Reused(Key pane, AccessibilityTree tree) => Spoken.Find(pane).Exists(prior => ReferenceEquals(prior, tree));
        HashMap<Key, HashSet<Seq<Key>>> paths = toHashMap(spoken.AsIterable().Select(entry => (entry.Key,
            Map.Spoken.Find(entry.Key).Filter(_ => Reused(entry.Key, entry.Value))
                .IfNone(() => toHashSet(entry.Value.Flattened.Map(static node => node.Path))))));
        bool retained = Map.Panes.Map(static held => held.Frame) == map.Panes.Map(static held => held.Frame)
            && Spoken.Count == spoken.Count && spoken.AsIterable().All(entry => Reused(entry.Key, entry.Value));
        return this with {
            Map = map with { Spoken = paths },
            Spoken = spoken,
            SpokenTrees = spokenTrees,
            SpokenOpenings = open,
            Order = retained ? Order : new(Frames, spoken),
        };
    }

    internal StageLayout Animating(Key pane, HashSet<Key> nodes)
        => this with {
            Animated = Animated.Filter(path => path.Head != Some(pane))
                .Union(Trees.Find(pane).Map(tree => toHashSet(tree.Index.Keys.Filter(path => nodes.Exists(node => node.Ends(path))))).IfNone([])),
        };

    // --- [MOTION]

    internal (StageLayout Next, Dispatch Dispatch) Faded(StageLayout prior, HashSet<LiveState> was, HashSet<LiveState> active, NodaTime.Duration now)
        => Theme.Motion == MotionLevel.None
            ? (Revealed, Dispatch.Empty)
            : Frames.Choose(frame => Trees.Find(frame.Pane)).Fold(
                (Next: this with { Tweens = Tweens.Pruned(Trees) }, Dispatch: Dispatch.Empty),
                (held, tree) => {
                    (Tweens next, Damage damage) = held.Next.Tweens.Fading(prior.Trees.Find(tree.Pane).IfNone(tree), tree, was, active, now);
                    return (held.Next with { Tweens = next }, held.Dispatch.Damaging(tree.Pane, damage));
                });

    internal StageLayout Sampled(NodaTime.Duration now)
        => (Theme.Motion == MotionLevel.None, Tweens.Running || !Closing.IsEmpty || !Flights.IsEmpty || !Map.Sampled.IsEmpty || !Map.SampledFrames.IsEmpty) switch {
            (true, true) => Revealed,
            (true, false) => this,
            (false, _) => Interpolated(now),
        };

    private StageLayout Interpolated(NodaTime.Duration now) {
        Tweens activeTweens = Tweens.Culled(this);
        HashMap<Key, PaneTree> sampled = activeTweens.Transitions.IsEmpty && activeTweens.Transforms.IsEmpty
            && activeTweens.Planes.IsEmpty && activeTweens.Figures.IsEmpty
            ? []
            : toHashMap(Trees.Values.ToSeq().Choose(tree => activeTweens.Sampled(tree, now).Map(shown => (shown.Pane, shown))));
        HashMap<Key, PaneFrame> sampledFrames = activeTweens.Panes.IsEmpty
            ? []
            : toHashMap(Frames.Choose(frame => activeTweens.Panes.Find(frame.Pane).Map(morph => {
                Tween tween = morph.At(now);
                return (frame.Pane, frame with { Frame = SKRect.Create(tween.Frame.Location, frame.Frame.Size) });
            })));
        StageLayout updated = ReferenceEquals(activeTweens, Tweens) ? this : this with { Tweens = activeTweens };
        return updated.Indexed(sampled, sampledFrames);
    }

    internal (StageLayout Next, Dispatch Dispatch) Ticked(NodaTime.Duration now)
        => Theme.Motion == MotionLevel.None ? Settled(now) : Advanced(now);

    private (StageLayout Next, Dispatch Dispatch) Settled(NodaTime.Duration now) {
        StageLayout settled = Revealed with { LastTick = now };
        return (settled, settled.Damaged(Flights.Values.ToSeq(), []));
    }

    private (StageLayout Next, Dispatch Dispatch) Advanced(NodaTime.Duration now) {
        StageLayout nextSampled = Sampled(now);
        HashSet<Key> offscreenClosing = toHashSet(Closing.AsIterable()
            .Filter(entry => !IsPaneVisible(entry.Value, now))
            .Select(static entry => entry.Key));
        (Tweens ticked, HashMap<Key, Damage> reach) = nextSampled.Tweens.Tick(
            Trees, Map.Sampled, nextSampled.Map.Sampled, toHashSet(Closing.Keys).Except(offscreenClosing), now);
        HashSet<Key> closed = toHashSet(Closing.Keys.Filter(pane => offscreenClosing.Contains(pane) || ticked.Closed(pane, now)));
        Seq<Seq<Key>> landed = Flights.Filter((pane, _) => closed.Contains(pane)).Values.ToSeq().Strict();
        StageLayout after = (nextSampled with {
            Tweens = ticked with { Leaving = ticked.Leaving.RemoveRange(closed.Map(static pane => Seq(pane))), Panes = ticked.Panes.RemoveRange(closed) },
            Closing = Closing.RemoveRange(closed),
            Trees = Trees.RemoveRange(closed),
            Asked = Asked.RemoveRange(closed),
            Flights = Flights.RemoveRange(closed),
            LastTick = now,
        }).Sampled(now);
        return (after, after.Damaged(after.Clocks + landed, reach));
    }

    private Dispatch Damaged(Seq<Seq<Key>> changed, HashMap<Key, Damage> motion)
        => (toSeq(motion.AsIterable()).Map(static entry => (Pane: entry.Key, Damage: entry.Value))
            + changed.Choose(path => path.Head.Bind(Map.Presented)
                .Bind(tree => tree.Bounds(path).Map(bounds => (tree.Pane, Damage: new Damage([bounds]))))))
            .Fold(Dispatch.Empty, static (held, entry) => held.Damaging(entry.Pane, entry.Damage));

    // --- [PAINTING]

    internal Painting Painted(Key pane, View view, NodaTime.Duration now) {
        LayoutPass pass = new([], [], Shaping, Theme.Host.Format, Tier.Tag, Stage.Bounds.Width);
        Cascade root = Cascade.Root(Theme, Trees.Find(pane).Map(static tree => tree.Colors).IfNone(() => Theme.Over(Tier.Tag, None)), Tier.Tag);
        return new(Layouts.Arrange(pass, root, pane, view, Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(pane), view, None), Stage.Bounds.Size)), Shaping, now);
    }

    internal MountedPane Mounted(PaneFrame frame, PaneTree tree, HashSet<LiveState> active,
        Option<Focus> focus, Pointers pointers, Option<TextSession> entering, NodaTime.Duration now) {
        Option<PaneTree> sampled = Map.Sampled.Find(frame.Pane);
        PaneTree shown = sampled.IfNone(tree);
        Tween tween = Tweens.Pane(frame.Pane, new Tween(frame.Frame, Fraction.MaxValue), now);
        return new MountedPane(frame.Pane, frame.Plane, SKRect.Create(tween.Frame.Location, frame.Frame.Size), tween.Frame, (float)tween.Alpha,
            new Painting(shown.Layout, Shaping, now) {
                PlacementIndex = shown.Places,
                Shifts = shown.Shifts,
                Scrollers = shown.Scrollers,
                Tweens = Landing(Tweens.Tweened(shown, now, sampled.IsSome), shown.Pane),
                Leaving = Tweens.Departures(shown.Pane, now).Filter(departure => !(Closing.ContainsKey(shown.Pane) && ReferenceEquals(departure.Last, tree.Layout))),
                Overlays = toHashMap(toSeq(shown.Fragments.AsIterable()).Choose(entry => shown.At(entry.Key).Map(plot => (entry.Key, (plot, entry.Value))))),
                Tones = Tweens.Tones(shown.Pane, active, now),
                Ring = focus.Filter(held => held.Traversed && held.Node.Head == Some(shown.Pane) && Stage.Activity == Activity.Active)
                    .Bind(held => shown.FocusRing(held.Node)
                        .Map(ring => (ring, Tweens.Fades.Find(new LiveState(held.Node, StyleState.Focused)).Map(fade => (float)fade.At(now)).IfNone(1f)))),
                Pointer = from at in pointers.At(shown.Pane) from path in pointers.Hover.Head select (path, at),
                Backed = toHashSet(shown.Index.Values.ToSeq().Filter(static layout => layout.Style.Backdrop.IsSome).Map(static layout => layout.Path)),
                Entering = entering.Filter(session => session.Pane == shown.Pane),
            }) {
            Region = frame.Region,
            Backdrops = shown.Backdrops,
            Captured = Asked.Find(frame.Pane).Exists(static content => content.Captured),
        };
    }

    private HashMap<Seq<Key>, Tweened> Landing(HashMap<Seq<Key>, Tweened> tweened, Key pane)
        => tweened.AddOrUpdateRange(Flights.Values.ToSeq().Filter(path => path.Head == Some(pane))
            .Map(path => (path, tweened.Find(path).IfNone(static () => new Tweened()) with { Opacity = Some(0f) })));
}
