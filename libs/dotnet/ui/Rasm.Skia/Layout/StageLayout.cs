using System.Collections.Concurrent;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LaidPane(PaneFrame Frame, PaneContent Content, PaneTree Tree) {
    internal Key Pane => Frame.Pane;
}

internal sealed record PaneFade(Seq<Seq<Key>> Kept, Animation<Fraction> Opacity);

internal sealed record StageLayout(Stage Stage, SolvedTheme Theme, FontCatalog Fonts) {
    internal object Identity { get; init; } = new();
    internal HashMap<Seq<Key>, Fin<ImageSource>> Pictures { get; init; }
    internal Seq<PaneContent> Contents { get; init; }
    internal Seq<LaidPane> Panes { get; private init { field = value; _trees = TreeIndex(); } }
    internal HashMap<Key, (PaneFrame Frame, PaneTree Tree, bool Captured, Option<Seq<Key>> Landing)> Closing { get; private init { field = value; _trees = TreeIndex(); } }
    private readonly Lazy<HashMap<Key, PaneTree>>? _trees;
    private (NodaTime.Duration At, Tweens Tweens, object? Trees) SampledFrom { get; init; } = (NodaTime.Duration.Zero, Tweens.Idle, null);
    private HashSet<Seq<Key>> SpokenOpenings { get; init; }
    internal HashMap<Key, SkiaReason> Unfit { get; init; }
    internal Openings Openings { get; init; } = Openings.Idle;
    internal Tweens Tweens { get; init; } = Tweens.Idle;
    private HashMap<Key, PaneFade> Fading { get; init; }
    internal NodaTime.Duration LastTick { get; init; }

    internal HitMap Map { get; private init; } = new([]);

    internal FocusOrder Order { get; private init; } = new([], []);

    internal HashMap<Key, PaneTree> Trees => _trees?.Value ?? [];
    private Lazy<HashMap<Key, PaneTree>> TreeIndex() => new(() => toHashMap(
        Panes.Map(static pane => (pane.Pane, pane.Tree)) + Closing.Values.ToSeq().Map(static pane => (pane.Frame.Pane, pane.Tree))));
    private Seq<Seq<Key>> Landings => Closing.Values.ToSeq().Choose(static pane => pane.Landing);
    internal HashMap<Key, AccessibilityTree> Accessibility => Map.Accessibility;

    // --- [QUERIES]

    internal Seq<(Seq<Key> Path, ItemPicture.Live Picture, SKSizeI Size, SKRect Frame, SKRect Clip)> Pictured(LivePicturePolicy policy)
        => (from pane in Panes
            let frame = pane.Frame
            let tree = pane.Tree
            let shownTree = Map.Sampled.Find(frame.Pane).IfNone(tree)
            let shownFrame = Map.SampledFrames.Find(frame.Pane).IfNone(frame)
            let sampledWells = ReferenceEquals(shownTree, tree)
                ? HashMap<Seq<Key>, (SKRect Frame, SKRect Clip)>()
                : toHashMap(shownTree.Pictured.Map(static item => (item.Path, (item.Frame, item.Clip))))
            from well in tree.Pictured
            let rules = well.Live.Rules
            let pixels = well.Live.Registration.ResolvePixels(well.Footprint, Stage.Scale,
                rules with { Footprint = None, FootprintPolicy = policy.Resolved(rules.FootprintPolicy) })
            where pixels is { Width: > 0, Height: > 0 }
            let liveGeometry = sampledWells.Find(well.Path).IfNone((well.Frame, well.Clip))
            select (well.Path, well.Live.Picture, pixels,
                NodePlace.Absolute(liveGeometry.Frame, shownFrame.Frame.Location),
                NodePlace.Absolute(liveGeometry.Clip, shownFrame.Frame.Location))).Strict();

    internal Seq<Seq<Key>> Clocks
        => Panes.Bind(static pane => pane.Tree.Timed.Map(static layout => layout.Path))
            .Filter(path => path.Head.Bind(Trees.Find).Bind(tree => tree.Index.Find(path))
                .Exists(static layout => layout.Style.Motion == MotionLevel.Full) && IsConservativelyVisible(path));

    internal bool FadesWhileHeld => Panes.Exists(static pane => pane.Content.WhileHeld.IsSome);

    internal bool IsFading(NodaTime.Duration now) => Fading.Exists((_, fade) => !fade.Opacity.Settled(now));

    internal bool HasVisibleMotion
        => Tweens.Running && (
            !Tweens.Panes.IsEmpty
            || !Closing.IsEmpty
            || Tweens.Fades.Keys.Any(state => IsConservativelyVisible(state.Path))
            || Tweens.AnimatedPaths.Exists(IsConservativelyVisible)
            || Tweens.Leaving.AsIterable().Any(entry => IsExitVisible(entry.Key, entry.Value)));

    internal Option<SKSize> Preferred(Key pane, SKSize offered) => Trees.Find(pane).Map(tree => tree.Preferred(offered));

    internal Option<(PaneFrame Frame, PaneTree Tree)> Movable(Key pane)
        => PaneAt(pane).Filter(static item => item.Content.Place is Place.Floating { Movable: true }).Map(static item => (item.Frame, item.Tree));

    internal Option<PaneContent> Content(Key pane) => PaneAt(pane).Map(static item => item.Content);

    private Option<LaidPane> PaneAt(Key pane) => Panes.Find(item => item.Pane == pane);

    internal Option<Seq<Key>> Resolved(Key key) {
        Option<Seq<Key>> exact = key is Key.Path full
            ? full.Segments.Head.Bind(Trees.Find).Bind(tree => full.Segments.Count is 1 ? Some(tree.Content.Path)
                : Seq(full.Segments, (tree.Content.Path + full.Segments.Tail).Strict()).Find(tree.Index.ContainsKey))
            : Trees.Find(key).Map(static tree => tree.Content.Path);
        return exact || (Map.Panes.Filter(pane => !Map.Inert(pane.Tree.Pane)).Map(static pane => pane.Tree)
            + Map.Panes.Filter(pane => Map.Inert(pane.Tree.Pane)).Map(static pane => pane.Tree)
            + Closing.Values.ToSeq().Map(static closing => closing.Tree))
            .Bind(static tree => tree.Index.Keys.ToSeq()).Find(key.Ends);
    }

    internal bool IsConservativelyVisible(Seq<Key> path)
        => Stage.Phase != StagePhase.Hidden && path.Head.Exists(pane => Closing.ContainsKey(pane)
            || Openings.Open.Keys.Any(anchor => anchor.StartsWith(path))
            || Map.Frame(pane).Exists(target =>
                Trees.Find(pane).Exists(tree => VisibleIn(tree, target, path))
                || Map.Sampled.Find(pane).Exists(tree => VisibleIn(tree, Map.SampledFrames.Find(pane).IfNone(target), path))));

    private SKRect VisibleBounds(PaneFrame frame)
        => frame.Plane == PanePlane.Docked
            ? Stage.Panel.Map(static panel => panel.Frame).IfNone(frame.Frame)
            : frame.Plane == PanePlane.Window ? frame.Frame : Stage.Detached(frame.Region).IfNone(Stage.Bounds);

    private bool VisibleIn(PaneTree tree, PaneFrame frame, Seq<Key> path) {
        SKRect bounds = VisibleBounds(frame);
        return (from layout in tree.Index.Find(path)
                from place in tree.Places.Find(path)
                from extents in Damage.Extents(layout, place)
                select extents).Exists(extents =>
            NodePlace.Absolute(extents, frame.Frame.Location).IntersectsWith(bounds)
            || tree.Sampling.Exists(glass => glass.Reach.IntersectsWith(extents)
                && NodePlace.Absolute(glass.Bounds, frame.Frame.Location).IntersectsWith(bounds)));
    }

    internal bool IsExitVisible(Seq<Key> path, Departure departure)
        => Stage.Phase != StagePhase.Hidden && path.Head.Exists(pane => Closing.ContainsKey(pane)
            || Map.PresentedFrame(pane).Exists(frame => Damage.Extents(departure.Last, departure.Place)
                .Exists(extents => NodePlace.Absolute(extents, frame.Frame.Location)
                    .IntersectsWith(VisibleBounds(frame)))));

    private bool IsPaneVisible(PaneFrame frame, NodaTime.Duration now) {
        SKRect stageBounds = VisibleBounds(frame);
        return Stage.Phase != StagePhase.Hidden && (frame.Frame.IntersectsWith(stageBounds)
            || Tweens.Pane(frame.Pane, new Tween(frame.Frame), now).Bounds().IntersectsWith(stageBounds));
    }

    internal Option<(SKRect At, Option<Key> Region)> Located(Key key)
        => Stage.Targets.Find(key).Map(static point => (At: SKRect.Create(point, SKSize.Empty), Region: Option<Key>.None)) | Resolved(key).Bind(Staged);

    private Option<(SKRect At, Option<Key> Region)> Staged(Seq<Key> path) => Map.Staged(path).Map(at => (At: at, Region: Map.Region(path)));

    // --- [ARRANGEMENT]

    internal Fin<(StageLayout Next, Dispatch Dispatch)> Arranged(Pointers pointers, Func<StageLayout, HashSet<LiveState>> live, NodaTime.Duration now, bool resizing,
        HashSet<Seq<Key>> seen = default) {
        Seq<PaneContent> asked = Wanted(pointers).Strict();
        HashSet<Seq<Key>> visited = seen.TryAdd(asked.Map(static content => content.Pane).Strict());
        return Laid(asked, pointers, live, now, resizing).Bind(Fin<(StageLayout Next, Dispatch Dispatch)> (laid) =>
            visited.Contains(laid.Next.Wanted(pointers).Map(static content => content.Pane)) ? laid
                : laid.Next.Arranged(pointers, live, now, resizing, visited).Map(next => (next.Next, laid.Dispatch.Combine(next.Dispatch))));
    }

    private Seq<PaneContent> Wanted(Pointers pointers)
        => (Contents.Filter(content => content.Place switch {
            Place.Pointer pointer => !Stage.Moving && pointers.Capture.IsNone && (pointer.Anchor.IsSome || pointers.Pointer.IsSome),
            Place.Beside { Source: var source } => source.ForAll(key => Located(key).IsSome),
            Place.Panel or Place.Floating or Place.Modal => true,
        })
            + pointers.Help.Map(help => new PaneContent(Slots.Help, new Place.Beside(Some(Slots.Help)), Tier.Tag,
                new View.Layers(help.Content) { Style = StyleRole.Tooltip })).ToSeq()
            + pointers.Rejected(Map).Map(refusal => new PaneContent(Slots.Refusal, new Place.Beside(Some(Slots.Refusal)), Tier.Tag,
                new View.Layers(new View.Text(refusal.Reason.Message) { Role = TypeRole.Note }) {
                    Style = new ElementStyle(StyleRole.Tag) { States = [StyleState.Refused] },
                })).ToSeq()
            + Openings.Panes(this))
            .Bind(content => (content.Tier == Tier.Modal) switch {
                true => Seq(Scrim(content.Pane), content),
                false => Seq(content),
            });

    private static PaneContent Scrim(Key pane)
        => new(Slots.Scrim.Under(pane), new Place.Floating(UnitPoint.Center) { Region = Region.Stage, Overlaps = true }, Tier.Body,
            new View.Layers { Style = StyleRole.Scrim, Width = Sizing.Fill, Height = Sizing.Fill }) {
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
        (Seq<PaneFrame> frames, HashMap<Key, SkiaReason> unfit) = PaneLayout.Of(Stage, Theme, Theme.Host.Format.Culture,
            asked.Map(content => Asking(views.Find(content.Pane), content, pointers, states, fitted)));
        return frames.Choose(frame => byPane.Find(frame.Pane).Map(content => Keyed(frame, content)))
            .Traverse(held => Reconciled(held.Frame, held.Content, states, hovered, fitted).Map(laid => (held.Frame, held.Content, Laid: laid)))
            .As()
            .Map(laid => (this with { Unfit = unfit }).Framed(laid, pointers.Grip, now, resizing));
    }

    private PaneAsk Asking(Option<OpenedView> opening, PaneContent content, Pointers pointers, HashSet<LiveState> live,
        ConcurrentDictionary<(Key Pane, float Width), LayoutNode> fitted) {
        Option<(SKRect At, Option<Key> Region)> source = Source(opening, content, pointers);
        PaneAsk ask = new(content, width => Fitted(content, width, live, pointers.Hover.Head, fitted)) {
            Source = source.Map(static held => held.At),
            Region = source.Bind(static held => held.Region),
            Kept = Panes.Filter(held => held.Pane == content.Pane || held.Frame.Region.Exists(region => region.Under(content.Pane) == held.Pane))
                .Choose(static held => held.Frame.At.Map(at => (held.Frame.Region, At: at))),
        };
        PaneAsk opened = opening.Match(
            Some: view => ask with { Side = view.Opening.Side, Flips = view.Opening.Flips, Gap = view.Opening.Gap },
            None: () => content.Place is Place.Beside beside ? Standing(ask, beside) : ask);
        return pointers.Grip.Filter(grip => grip.Owner.Head == Some(content.Pane)).Match(
            Some: grip => opened with {
                Moved = grip.At,
                Dragged = Some(grip.Frame.Location),
                Content = content with { Width = grip.Width.Map(static width => (Sizing)new Sizing.Fixed(new StyleLength(width))).IfNone(content.Width) },
            },
            None: () => opened);
    }

    private PaneAsk Standing(PaneAsk ask, Place.Beside place) {
        PaneAsk stated = ask with { Side = place.Side.IfNone(UnitPoint.Bottom), Flips = place.Flips, Gap = place.Gap };
        return place.Side.IsSome ? stated : (
            from source in ask.Source
            from pane in place.Source.Bind(Resolved).Bind(static path => path.Head).Filter(held => held != ask.Content.Pane)
            from host in Map.PresentedFrame(pane).Map(static held => held.Frame)
            let bounds = Stage.Detached(ask.Region).IfNone(Stage.Bounds)
            let across = host.Width > host.Height
            select stated with {
                Side = (across, host.MidX <= bounds.MidX, host.MidY <= bounds.MidY) switch {
                    (true, _, true) => UnitPoint.Bottom,
                    (true, _, false) => UnitPoint.Top,
                    (false, true, _) => UnitPoint.Trailing,
                    (false, false, _) => UnitPoint.Leading,
                },
                Source = across ? new SKRect(source.Left, host.Top, source.Right, host.Bottom) : new SKRect(host.Left, source.Top, host.Right, source.Bottom),
            }).IfNone(stated);
    }

    private Option<(SKRect At, Option<Key> Region)> Source(Option<OpenedView> opening, PaneContent content, Pointers pointers)
        => opening.Bind(Option<(SKRect At, Option<Key> Region)> (view) =>
                Openings.Open.Find(view.Identity).Flatten().Map(point => (At: SKRect.Create(point, SKSize.Empty), Region: Map.Region(view.Anchor))) | Staged(view.Anchor))
            | pointers.Help.Filter(_ => content.Pane == Slots.Help).Bind(help => Staged(help.Node))
            | pointers.Rejected(Map).Filter(_ => content.Pane == Slots.Refusal).Bind(refusal => Staged(refusal.Node))
            | content.Place switch {
                Place.Beside { Source: var source } => source.Bind(Located),
                Place.Pointer pointer => pointer.Anchor.Map(static spot => (At: SKRect.Create((SKPoint)spot.Point, SKSize.Empty), Region: Some(spot.Region)))
                    || pointers.Pointer.Bind(at => Map.PresentedFrame(at.Pane).Map(frame => (At: SKRect.Create(frame.Frame.Location + at.At, SKSize.Empty), frame.Region))),
                Place.Panel or Place.Floating or Place.Modal => None,
            };

    private SKSize Fitted(PaneContent content, float width, HashSet<LiveState> live, Option<Seq<Key>> hovered, ConcurrentDictionary<(Key Pane, float Width), LayoutNode> fitted) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        SKSize offered = new(width, Stage.Bounds.Height);
        LayoutPass pass = Pass(prior, content, width, live, hovered) with { Height = offered.Height };
        Cascade root = Cascade.Root(Theme, prior.Map(static tree => tree.Colors).IfNone(() => Theme.Over(content.Tier, None)), content.Tier);
        LayoutNode built = Layouts.Built(pass, root, Seq(content.Pane), Theme.Grounded(content.Tier, content.Content), prior.Map(static tree => tree.Layout), Some(offered));
        fitted[(content.Pane, width)] = built;
        return Layouts.Preferred(pass, built, offered);
    }

    private Fin<Reconciliation> Reconciled(PaneFrame frame, PaneContent content, HashSet<LiveState> live, Option<Seq<Key>> hovered,
        Option<ConcurrentDictionary<(Key Pane, float Width), LayoutNode>> fitted = default) {
        Option<PaneTree> prior = Trees.Find(content.Pane);
        Cascade root = Cascade.Root(Theme, Theme.Over(content.Tier, Beneath(frame)), content.Tier);
        LayoutPass pass = Pass(prior, content, frame.Frame.Width, live, hovered) with { Height = frame.Frame.Height };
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
                Fonts,
                Theme.Host.Format,
                content.Tier,
                width) { Hovered = hovered.Filter(path => path.Head == Some(content.Pane)), Layout = content.Layout },
            static (pass, tree) => pass with {
                Prior = tree.Index,
                Shown = tree.Shown,
                Changed = toHashSet((toHashSet(tree.Pass.Live.Keys).Union(pass.Live.Keys).ToSeq().Filter(path => tree.Pass.Live.Find(path) != pass.Live.Find(path))
                    + (tree.Pass.Hovered == pass.Hovered ? [] : Seq(tree.Pass.Hovered, pass.Hovered).Somes())
                    + (tree.Pass.Layout == pass.Layout ? [] : toSeq(tree.Index.AsIterable()).Filter(static node => node.Value.Scope.Exists(static scope => scope.ReadsLayout))
                        .Map(static node => node.Key))).Bind(static path => path.Inits)),
            });

    private Option<LuminanceRange> Beneath(PaneFrame frame) {
        Option<SKRect> window = Stage.Detached(frame.Region);
        return LuminanceRange.Covering(Stage.Regions
            .Filter(region => region.Window == window && region.Frame.IntersectsWith(frame.Frame))
            .Choose(region => region.Beneath.Bind(field => field.Over(frame.Frame))).Strict());
    }

    private static (PaneFrame Frame, PaneContent Content) Keyed(PaneFrame frame, PaneContent content)
        => frame.Region.Filter(_ => content.Place is Place.Floating { Region: var spread } && spread == Region.Each).Map(region => region.Under(content.Pane))
            .Match(Some: pane => (frame with { Pane = pane }, content with { Pane = pane }), None: () => (frame, content));

    private (StageLayout Next, Dispatch Dispatch) Framed(Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid,
        Option<PointerCapture.Pane> grip, NodaTime.Duration now, bool resizing) {
        bool reduced = Theme.Motion == MotionLevel.None;
        HashMap<Key, PaneTree> trees = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Tree)));
        Seq<(PaneFrame Frame, PaneTree Tree, PaneContent Content, TimingCurve Curve)> exits = reduced ? [] :
            (from pane in Panes
             where !trees.ContainsKey(pane.Pane)
             let curve = Curve(pane.Content, pane.Tree.Layout)
             where curve.Animates && IsPaneVisible(pane.Frame, now)
             select (pane.Frame, pane.Tree, pane.Content, curve)).Strict();
        Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> flights = reduced ? [] : Flying(trees, laid);
        Tweens tweens = reduced ? Tweens.Idle : flights.Fold(exits.Fold(laid.Fold(Tweens, Placed), (held, exit) =>
                held.Closing(exit.Tree, exit.Frame.Frame, Entered(exit.Frame, exit.Content, exit.Tree.Layout), exit.Curve, now)),
            (held, flight) => held.Flying(flight.Pane, flight.Left, new Tween(flight.From), new Tween(flight.To), flight.Curve, now));
        return ((this with {
            Panes = laid.Map(static held => new LaidPane(held.Frame, held.Content, held.Laid.Tree)).Strict(),
            Closing = reduced ? [] : Closing.Filter((pane, _) => !trees.ContainsKey(pane))
                .AddOrUpdateRange(exits.Map(static exit => (exit.Frame.Pane, (exit.Frame, exit.Tree, exit.Content.Captured, Option<Seq<Key>>.None))))
                .AddOrUpdateRange(flights.Map(static flight => (flight.Pane,
                    (new PaneFrame(flight.Pane, flight.From, PanePlane.Above), flight.Tree, false, Some(flight.Lands))))),
            Tweens = tweens,
        }).Indexed(), Dispatch.Empty with { Damaged = toHashMap(laid.Map(static held => (held.Frame.Pane, held.Laid.Damage))) });

        Tweens Placed(Tweens held, (PaneFrame Frame, PaneContent Content, Reconciliation Laid) pane) {
            (Key key, PaneTree tree) = (pane.Frame.Pane, pane.Laid.Tree);
            Option<PaneFrame> was = Map.Frame(key) | Closing.Find(key).Map(static closing => closing.Frame);
            return Trees.Find(key).Fold(held, (open, prior) => resizing ? open.Sized(key) : open.Started(prior, tree, now).Restyled(prior, tree, now)).Moved(key,
                was.Map(from => held.Pane(key, new Tween(from.Frame), now)).IfNone(() => Entered(pane.Frame, pane.Content, tree.Layout)), new Tween(pane.Frame.Frame),
                (was.IsSome, Thrown(pane.Content), resizing || grip.Exists(moved => moved.Owner.Head == Some(key)), tree.Layout.Style.Motion == MotionLevel.Full) switch {
                    (_, _, true, _) or (true, _, false, false) => TimingCurve.Instant,
                    (true, true, false, true) => Tweens.Timed(tree.Layout).Throw,
                    (true, false, false, true) => Tweens.Timed(tree.Layout).Move,
                    (false, _, false, _) => Curve(pane.Content, tree.Layout),
                }, now);
        }
    }

    private Seq<(Key Pane, Seq<Key> Lands, Seq<Key> Left, PaneTree Tree, SKRect From, SKRect To, TimingCurve Curve)> Flying(
        HashMap<Key, PaneTree> trees, Seq<(PaneFrame Frame, PaneContent Content, Reconciliation Laid)> laid) {
        HashMap<Key, (PaneTree Tree, LayoutNode Node, SKRect At)> left = Single(Panes.Map(static held => (held.Frame, held.Tree)), trees);
        return toSeq(Single(laid.Map(static held => (held.Frame, held.Laid.Tree)), Trees).AsIterable()).Choose(entry =>
            from gone in left.Find(entry.Key)
            let node = entry.Value.Node
            where gone.Tree.Pane != entry.Value.Tree.Pane && node.Style.Motion == MotionLevel.Full
            let curve = node.Style.Transition.IfNone(() => Tweens.Timed(node).Move)
            where curve.Animates
            let flight = new Key.Path(node.Path).Under(Slots.Flight)
            select (flight, node.Path, gone.Node.Path, gone.Tree.Flown(flight, gone.Node), gone.At, entry.Value.At, curve)).Strict();

        static HashMap<Key, (PaneTree Tree, LayoutNode Node, SKRect At)> Single(Seq<(PaneFrame Frame, PaneTree Tree)> panes, HashMap<Key, PaneTree> others)
            => toHashMap(panes.Bind(pane => pane.Tree.Transiting.Filter(layout => !others.Find(pane.Frame.Pane).Exists(tree => tree.Index.ContainsKey(layout.Path))).Choose(layout =>
                    from key in layout.View.Key
                    from at in pane.Tree.Frame(layout.Path)
                    select (Key: key, Held: (pane.Tree, Node: layout, At: NodePlace.Absolute(at, pane.Frame.Frame.Location)))))
                .GroupBy(static held => held.Key).Where(static group => group.Count() is 1).Select(static group => group.First()));
    }

    private bool Thrown(PaneContent content)
        => Content(content.Pane).Exists(was => was.Place is Place.Floating { Movable: true } held
            && content.Place is Place.Floating { Movable: true } next && held.At != next.At);

    private Tween Entered(PaneFrame frame, PaneContent content, LayoutNode root) {
        Tween final = new(frame.Frame);
        return (root.Style.Motion == MotionLevel.Full, Arrival(content)) switch {
            (_, Entrance.Cut) => final,
            (false, Entrance) or (true, Entrance.Fade) => final with { Alpha = Fraction.MinValue },
            (true, Entrance.Slide slide) => final with {
                Frame = NodePlace.Absolute(frame.Frame, (SKPoint)(2f * new Vector2(frame.Frame.Width, frame.Frame.Height)
                    * (slide.From.IfNone(() => Nearest(frame.Frame, Stage.Detached(frame.Region).IfNone(Stage.Bounds))).Vector - UnitPoint.Center.Vector))),
            },
            (true, Entrance.Grow grow) => new Tween(Located(grow.Out).Map(static held => held.At).IfNone(frame.Frame), Fraction.MinValue),
        };
    }

    private static UnitPoint Nearest(SKRect frame, SKRect bounds)
        => Seq(
                (Edge: UnitPoint.Trailing, Way: bounds.Right - frame.Left),
                (Edge: UnitPoint.Leading, Way: frame.Right - bounds.Left),
                (Edge: UnitPoint.Bottom, Way: bounds.Bottom - frame.Top),
                (Edge: UnitPoint.Top, Way: frame.Bottom - bounds.Top))
            .MinBy(static edge => edge.Way).Edge;

    private static Entrance Arrival(PaneContent content)
        => content.Entrance.IfNone(() => content.Place switch {
            Place.Panel => new Entrance.Slide(),
            Place.Beside beside => beside.Source.Match(Some: static key => (Entrance)new Entrance.Grow(key), None: static () => new Entrance.Slide()),
            Place.Pointer or Place.Floating or Place.Modal => new Entrance.Fade(),
        });

    private static TimingCurve Curve(PaneContent content, LayoutNode root)
        => (root.Style.Motion == MotionLevel.Full, Arrival(content)) switch {
            (_, Entrance.Cut) => TimingCurve.Instant,
            (false, Entrance) or (true, Entrance.Fade) => Tweens.Timed(root).Fade,
            (true, Entrance.Slide or Entrance.Grow) => Tweens.Timed(root).Move,
        };

    // --- [RECONCILIATION]

    internal (StageLayout Next, Dispatch Dispatch) Applied(Reconciliation change)
        => Trees.Find(change.Tree.Pane).Exists(held => ReferenceEquals(held, change.Tree)) switch {
            true => (this, Dispatch.Empty),
            false => ((this with {
                Panes = Panes.Map(pane => pane.Pane == change.Tree.Pane ? pane with { Tree = change.Tree } : pane).Strict(),
                Closing = Closing.Find(change.Tree.Pane).Fold(Closing, (closing, pane) =>
                    closing.AddOrUpdate(change.Tree.Pane, (pane.Frame, change.Tree, pane.Captured, pane.Landing))),
            }).Indexed(), Dispatch.Empty.Damaging(change.Tree.Pane, change.Damage)),
        };

    internal StageLayout Resized(PaneContent content)
        => this with { Contents = Contents.Map(held => held.Pane == content.Pane ? content : held) };

    internal (StageLayout Next, Dispatch Dispatch) Relaid(Seq<Key> panes, Func<StageLayout, HashSet<LiveState>> live, Option<Seq<Key>> hovered, NodaTime.Duration now)
        => panes.Fold((Next: this, Dispatch: Dispatch.Empty), (held, pane) =>
            (from item in held.Next.PaneAt(pane)
             from laid in held.Next.Reconciled(item.Frame, item.Content, live(held.Next), hovered).ToOption()
             let applied = held.Next.Applied(laid)
             let next = Theme.Motion == MotionLevel.None || ReferenceEquals(item.Tree, laid.Tree)
                 ? applied.Next
                 : applied.Next with { Tweens = applied.Next.Tweens.Started(item.Tree, laid.Tree, now) }
             select (next, held.Dispatch.Combine(applied.Dispatch))).IfNone(held));

    internal (StageLayout Next, Dispatch Dispatch) Listing(StageLayout prior, Func<StageLayout, HashSet<LiveState>> live, Option<Seq<Key>> hovered, NodaTime.Duration now) {
        HashSet<LiveState> states = live(this);
        return Relaid(Panes.Filter(pane => !prior.Trees.Find(pane.Pane).Exists(tree => ReferenceEquals(tree, pane.Tree))
            && !Lattice.Covers(Pass(Some(pane.Tree), pane.Content, pane.Frame.Frame.Width, states, hovered), pane.Tree.Layout))
            .Map(static pane => pane.Pane), live, hovered, now);
    }

    internal (StageLayout Next, Dispatch Dispatch) Overlaid(HashMap<Seq<Key>, View> wanted)
        => toSeq(wanted.Keys).Concat(Trees.Values.ToSeq().Bind(static tree => tree.Fragments.Keys.ToSeq())).Distinct().Fold((Next: this, Dispatch: Dispatch.Empty), (held, path) =>
            (from tree in path.Head.Bind(held.Next.Trees.Find)
             where wanted.Find(path) != tree.Fragments.Find(path).Map(static layout => layout.View)
             let applied = held.Next.Applied(tree.Fragment(path, wanted.Find(path)))
             select (applied.Next, held.Dispatch.Combine(applied.Dispatch))).IfNone(held));

    private StageLayout Indexed() => Indexed(Map.Sampled, Map.SampledFrames);

    private StageLayout Indexed(HashMap<Key, PaneTree> sampled, HashMap<Key, PaneFrame> sampledFrames) {
        Seq<(PaneFrame Frame, PaneTree Tree)> panes = Panes.Rev().Map(static pane => (pane.Frame, pane.Tree)).Strict();
        HashSet<Seq<Key>> open = toHashSet(Openings.Open.Keys);
        StageLayout spoken = open == SpokenOpenings && panes == Map.Panes ? this : Spoken();
        return sampled == spoken.Map.Sampled && sampledFrames == spoken.Map.SampledFrames ? spoken
            : spoken with { Map = spoken.Map with { Sampled = sampled, SampledFrames = sampledFrames } };

        StageLayout Spoken() {
            HitMap map = new(panes) { Sampled = Map.Sampled, SampledFrames = Map.SampledFrames };
            HashSet<Key> expanded = toHashSet(open.SymmetricExcept(SpokenOpenings).ToSeq().Choose(static path => path.Head));
            HashMap<Key, AccessibilityTree> trees = toHashMap(panes.Map(held => (held.Frame.Pane, Accessibility.Find(held.Frame.Pane)
                .Filter(_ => !expanded.Contains(held.Frame.Pane) && map.Inert(held.Frame.Pane) == Map.Inert(held.Frame.Pane)
                    && Map.Tree([held.Frame.Pane]).Exists(prior => ReferenceEquals(prior.Layout, held.Tree.Layout) && prior.Offsets == held.Tree.Offsets))
                .IfNone(() => AccessibilityTree.Of(map, held.Tree, open)))));
            Seq<PaneFrame> frames = Panes.Map(static pane => pane.Frame).Strict();
            return this with {
                Map = map with { Accessibility = trees },
                SpokenOpenings = open,
                Order = Map.Panes.Rev().Map(static held => held.Frame) == frames && Accessibility.Count == trees.Count
                    && trees.AsIterable().All(entry => Accessibility.Find(entry.Key).Exists(prior => ReferenceEquals(prior, entry.Value))) ? Order : new(frames, trees),
            };
        }
    }

    // --- [MOTION]

    internal StageLayout Revealed => (this with {
        Tweens = Tweens.Idle,
        Closing = [],
    }).Indexed([], []);

    internal (StageLayout Next, Dispatch Dispatch) Faded(StageLayout prior, HashSet<LiveState> was, HashSet<LiveState> active, NodaTime.Duration now)
        => Theme.Motion == MotionLevel.None
            ? (Revealed, Dispatch.Empty)
            : Panes.Map(static pane => pane.Tree).Fold(
                (Next: this with { Tweens = Tweens.Pruned(Trees) }, Dispatch: Dispatch.Empty),
                (held, tree) => {
                    (Tweens next, Damage damage) = held.Next.Tweens.Fading(prior.Trees.Find(tree.Pane).IfNone(tree), tree, was, active, now);
                    return (held.Next with { Tweens = next }, held.Dispatch.Damaging(tree.Pane, damage));
                });

    internal (StageLayout Next, Dispatch Dispatch) Holding(StageLayout prior, Option<Seq<Key>> held, NodaTime.Duration now) {
        bool holding = held.IsSome || Stage.Holding;
        StageLayout next = this with {
            Fading = holding || !Fading.IsEmpty ? toHashMap(Panes.Choose(pane => Fade(pane).Map(fade => (pane.Pane, fade)))) : Fading,
        };
        return (next, Panes.Filter(pane => prior.Resting(pane.Pane, prior.LastTick) is var was && next.Resting(pane.Pane, now) is var shown
                && was != shown && !(was.Kept.IsEmpty && shown.Kept.IsEmpty))
            .Fold(Dispatch.Empty, static (dispatch, pane) => dispatch.Damaging(pane.Pane, new Damage([pane.Tree.Layout.SubtreeBounds]))));

        Option<PaneFade> Fade(LaidPane pane) {
            Option<PaneFade> open = Fading.Find(pane.Pane);
            Fraction rest = Some(pane.Pane).Filter(_ => holding).Bind(Remaining).IfNone(Fraction.MaxValue);
            TimingCurve curve = Tweens.Timed(pane.Tree.Layout).Fade;
            Animation<Fraction> opacity = open.Map(fade => fade.Opacity.Retargeted(rest, now, curve)).IfNone(() => new Animation<Fraction>(Fraction.MaxValue, rest, now, curve));
            return rest == Fraction.MaxValue && opacity.Settled(now) ? None
                : new PaneFade(holding ? held.Filter(path => path.Head == Some(pane.Pane)).Map(Kept).IfNone([]) : open.Map(static fade => fade.Kept).IfNone([]), opacity);

            Seq<Seq<Key>> Kept(Seq<Key> path)
                => open.Map(static fade => fade.Kept).Filter(kept => kept.Head == Some(path)).IfNone(() => pane.Tree.WithLabel(path));
        }

        Option<Fraction> Remaining(Key pane)
            => Content(pane).Bind(static content => content.WhileHeld)
                || Openings.Layers(Map).Find(layer => layer.Pane == pane).Bind(static layer => layer.Anchor.Head).Bind(Remaining);
    }

    private (Seq<Seq<Key>> Kept, float Opacity) Resting(Key pane, NodaTime.Duration now)
        => Fading.Find(pane).Map(fade => (fade.Kept, Opacity: (float)fade.Opacity.At(now))).IfNone((Kept: [], Opacity: 1f));

    internal StageLayout Sampled(NodaTime.Duration now)
        => (Theme.Motion == MotionLevel.None, Tweens.Running || !Closing.IsEmpty || !Map.Sampled.IsEmpty || !Map.SampledFrames.IsEmpty) switch {
            (true, true) => Revealed,
            (true, false) => this,
            (false, _) => SampledFrom.At == now && ReferenceEquals(SampledFrom.Trees, _trees)
                && SampledFrom.Tweens.Transitions == Tweens.Transitions && SampledFrom.Tweens.Panes == Tweens.Panes ? Indexed() : Interpolated(now),
        };

    private StageLayout Interpolated(NodaTime.Duration now) {
        Tweens shown = Tweens.Culled(this);
        return (this with { Tweens = shown, SampledFrom = (now, shown, _trees) }).Indexed(
            toHashMap(Trees.Values.ToSeq().Map(tree => (Target: tree, Shown: shown.Sampled(tree, now)))
                .Filter(static pane => !ReferenceEquals(pane.Target, pane.Shown)).Map(static pane => (pane.Shown.Pane, pane.Shown))),
            toHashMap(Panes.Choose(pane => shown.Panes.Find(pane.Pane).Map(morph =>
                (pane.Pane, pane.Frame with { Frame = SKRect.Create(morph.At(now).Frame.Location, pane.Frame.Frame.Size) })))));
    }

    internal (StageLayout Next, Dispatch Dispatch) Ticked(NodaTime.Duration now)
        => Theme.Motion == MotionLevel.None && Revealed with { LastTick = now } is var settled ? (settled, settled.Damaged(Landings, [])) : Advanced(now);

    private (StageLayout Next, Dispatch Dispatch) Advanced(NodaTime.Duration now) {
        HashSet<Key> shown = toHashSet(Closing.Filter(closing => IsPaneVisible(closing.Frame, now)).Keys);
        Tweens moving = Tweens.Unsettled(shown, now);
        Seq<Key> closed = Closing.Keys.ToSeq().Filter(pane => !shown.Contains(pane) || moving.Closed(pane, now)).Strict();
        StageLayout after = (this with {
            Tweens = moving with { Leaving = moving.Leaving.RemoveRange(closed.Map(static pane => Seq(pane))), Panes = moving.Panes.RemoveRange(closed) },
            Closing = Closing.RemoveRange(closed),
            LastTick = now,
        }).Sampled(now);
        return (after, after.Damaged(after.Clocks + closed.Choose(pane => Closing.Find(pane).Bind(static closing => closing.Landing)), Trees.Map((pane, tree) =>
            Tweens.Reach(tree, Map.Sampled.Find(pane).IfNone(tree), after.Map.Sampled.Find(pane).IfNone(tree)))));
    }

    private Dispatch Damaged(Seq<Seq<Key>> changed, HashMap<Key, Damage> motion)
        => (toSeq(motion.AsIterable()).Map(static entry => (Pane: entry.Key, Damage: entry.Value))
            + changed.Choose(path => path.Head.Bind(Map.Presented)
                .Bind(tree => tree.Bounds(path).Map(bounds => (tree.Pane, Damage: new Damage([bounds]))))))
            .Fold(Dispatch.Empty, static (held, entry) => held.Damaging(entry.Pane, entry.Damage));

    // --- [PAINTING]

    internal Painting Painted(Key pane, View view, NodaTime.Duration now) {
        SKSize offered = Stage.Bounds.Size;
        LayoutPass pass = new([], [], Fonts, Theme.Host.Format, Tier.Tag, offered.Width) { Height = offered.Height };
        Cascade root = Cascade.Root(Theme, Trees.Find(pane).Map(static tree => tree.Colors).IfNone(() => Theme.Over(Tier.Tag, None)), Tier.Tag);
        return new(Layouts.Arrange(pass, root, pane, view, Layouts.Preferred(pass, Layouts.Built(pass, root, Seq(pane), view, None, Some(offered)), offered)), Fonts, now);
    }

    internal Seq<PresentedPane> Presented(HashSet<LiveState> active, Option<Focus> focus, Pointers pointers, Option<TextSession> entering, NodaTime.Duration now)
        => (Panes.Map(static pane => (pane.Frame, pane.Tree, pane.Content.Captured, Closing: false))
            + Closing.Values.ToSeq().Map(static pane => (pane.Frame, pane.Tree, pane.Captured, Closing: true)))
            .Map(pane => Presented(pane.Frame, pane.Tree, pane.Captured, pane.Closing, active, focus, pointers, entering, now)).Strict();

    private PresentedPane Presented(PaneFrame frame, PaneTree tree, bool captured, bool closing, HashSet<LiveState> active,
        Option<Focus> focus, Pointers pointers, Option<TextSession> entering, NodaTime.Duration now) {
        PaneTree shown = Map.Sampled.Find(frame.Pane).IfNone(tree);
        Tween tween = Tweens.Pane(frame.Pane, new Tween(frame.Frame), now);
        (Seq<Seq<Key>> kept, float rest) = Resting(frame.Pane, now);
        Seq<PlacedNode> held = kept.Choose(shown.At).Strict();
        return new PresentedPane(frame.Pane, frame.Plane, SKRect.Create(tween.Frame.Location, frame.Frame.Size),
            new Painting(shown.Layout, Fonts, now) {
                PlacementIndex = shown.Places,
                Shifts = shown.Shifts,
                Scrollers = shown.Scrollers,
                InFlight = toHashSet(Landings.Filter(path => path.Head == Some(shown.Pane)) + held.Map(static node => node.Layout.Path)),
                Held = held.IsEmpty ? None : Some((held, rest)),
                Leaving = Tweens.Departures(shown.Pane).Filter(departure => !closing || !ReferenceEquals(departure.Last, tree.Layout)),
                Overlays = toHashMap(toSeq(shown.Fragments.AsIterable()).Choose(entry => shown.At(entry.Key).Map(plot => (entry.Key, (plot, entry.Value))))),
                Tones = Tweens.Tones(shown.Pane, active, now),
                Ring = focus.Filter(held => held.Traversed && held.Node.Head == Some(shown.Pane) && Stage.Phase == StagePhase.Active)
                    .Bind(held => shown.FocusRing(held.Node)
                        .Map(ring => (ring, Tweens.Fades.Find(new LiveState(held.Node, StyleState.Focused)).Map(fade => (float)fade.At(now)).IfNone(1f)))),
                Pointer = from at in pointers.At(shown.Pane) from path in pointers.Hover.Head select (path, at),
                Backed = shown.Backed,
                Entering = entering.Filter(session => session.Pane == shown.Pane),
            }) {
            Region = frame.Region,
            Clip = tween.Frame,
            Opacity = (float)tween.Alpha * (held.IsEmpty ? rest : 1f),
            Backdrops = held.IsEmpty ? shown.Backdrops : shown.Backdrops.Map(shape => shape with { Opacity = rest }).Strict(),
            Captured = captured,
        };
    }
}
