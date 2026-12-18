using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PaneTree {

    // --- [STATE]

    private readonly LayoutPass _pass;
    private readonly Lazy<Seq<(Seq<Key> Path, ItemPicture.Live Picture, SKSize Footprint, FootprintPolicy Policy, ImageFit Fit, SKRect Frame, SKRect Clip)>> _pictured;
    private readonly Lazy<(Seq<BackdropShape> Backdrops, HashMap<Key, (SKRect Frame, SKRect Clip)> Placed, Seq<(SKRect Reach, SKRect Bounds)> Sampling)> _hosting;
    private readonly Lazy<(HashMap<Seq<Key>, Scroller> Scrollers, HashMap<Seq<Key>, SKPoint> Shifts)> _scrolling;
    private readonly Lazy<SpatialIndex<PlacedNode>> _spatial;

    internal PaneTree(Key pane, Tier tier, LayoutPass pass, LayoutNode layout, HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, float> offsets, HashMap<Seq<Key>, LayoutNode> fragments,
        Option<Slot<OutlineKey, Outline>> outlines = default) {
        (Pane, Tier, _pass, Outlines, Layout, Index, Fragments) = (pane, tier, pass,
            outlines.IfNone(static () => new Slot<OutlineKey, Outline>(static value => value.Dispose())), layout, index, fragments);
        Offsets = toHashMap(Bearing(NodeTrait.Scrolling).Choose(held => Scroller.Of(held, None, offsets))
            .Filter(scroller => offsets.ContainsKey(scroller.Stored)).DistinctBy(static scroller => scroller.Stored)
            .Select(static scroller => (scroller.Stored, scroller.Held(scroller.Value))));
    }

    internal Key Pane { get; }
    internal Tier Tier { get; }
    internal Slot<OutlineKey, Outline> Outlines { get; }
    internal LayoutNode Layout { get; }
    internal HashMap<Seq<Key>, LayoutNode> Index { get; }
    internal Placements Places { get; private init; }
    internal HashMap<Seq<Key>, LayoutNode> Fragments { get; private init; }

    internal HashMap<Seq<Key>, float> Offsets {
        get;
        [MemberNotNull(nameof(_hosting), nameof(_pictured), nameof(_scrolling), nameof(_spatial), nameof(Places))]
        private init {
            field = value;
            Places = new Placements(Index, value, Window);
            _hosting = new(Hosting);
            _scrolling = new(() => (toHashMap(Bearing(NodeTrait.Scrolling).Choose(layout => ScrollerAt(layout.Path).Map(scroller => (layout.Path, scroller)))),
                toHashMap(Bearing(NodeTrait.Shifting).Bind(parent => parent.Children.Map(child => (child.Path, Shift: Shift(parent, child))))
                    .Filter(static held => !held.Shift.IsEmpty))));
            _pictured = new(() => Bearing(NodeTrait.LivePicture).Choose(layout =>
                from live in layout.View.Case<LivePicture>()
                from at in At(layout.Path)
                let footprint = live.EffectiveFootprint.IfNone(() => AncestorFootprint(layout.Path, layout.Frame.Size))
                select (layout.Path, live.Picture, footprint, live.EffectivePolicy, live.Rules.Fit,
                    at.Place.Transform.MapRect(at.Frame), at.Place.Transform.MapRect(at.Place.Clip))).Strict());
            _spatial = new(BuildSpatial);
        }
    }

    private SKSize AncestorFootprint(Seq<Key> path, SKSize fallback)
        => path.Inits.Rev().Tail.Choose(prefix =>
            from ancestor in Index.Find(prefix)
            from envelope in ancestor.View switch {
                LivePicture live => live.EffectiveFootprint,
                View.Image image => image.Rules.Footprint,
                _ => Option<SKSize>.None,
            }
            where ancestor.Frame is { Width: > 0f, Height: > 0f }
            select new SKSize(
                fallback.Width * (envelope.Width / ancestor.Frame.Width),
                fallback.Height * (envelope.Height / ancestor.Frame.Height))).Head.IfNone(fallback);

    private SpatialIndex<PlacedNode> BuildSpatial() => !Layout.Visible || Index.Count <= 24
        ? SpatialIndex<PlacedNode>.Empty
        : SpatialIndex.Of(toSeq(SuperEnumerable.TraverseDepthFirst(new PlacedNode(Layout, NodePlace.Root(Layout, Window)),
            parent => parent.Layout.PaintOrder.Filter(static child => child.Visible)
                .Map(child => new PlacedNode(child, parent.Place.Within(parent.Layout, child, Offsets)))))
            .Map(static placed => (placed.Place.Transform.MapRect(NodePlace.Absolute(placed.Layout.Touch, placed.Place.Origin)), placed)));

    // --- [DERIVED]

    internal PaneColors Colors => Layout.Cascade.Colors;
    internal SKRect Window => SKRect.Create(Layout.Frame.Size);

    internal HashMap<Seq<Key>, HashSet<StyleState>> Live => _pass.Live;
    internal Seq<LayoutNode> Timed => Bearing(NodeTrait.Timed);
    internal Seq<LayoutNode> Expiring => Bearing(NodeTrait.Expiring);
    internal Seq<LayoutNode> Pointing => Bearing(NodeTrait.Pointing).Rev();
    internal Seq<LayoutNode> Watching => Bearing(NodeTrait.Watching);
    internal Seq<LayoutNode> Transiting => Bearing(NodeTrait.Transiting);
    internal Seq<LayoutNode> Shortcuts => Bearing(NodeTrait.Shortcut);
    internal Seq<Seq<Key>> Highlighted => Bearing(NodeTrait.Highlighted).Map(static layout => layout.Path);
    internal Seq<BackdropShape> Backdrops => _hosting.Value.Backdrops;
    internal HashMap<Key, (SKRect Frame, SKRect Clip)> Placed => _hosting.Value.Placed;
    internal Seq<(SKRect Reach, SKRect Bounds)> Sampling => _hosting.Value.Sampling;
    internal Seq<(Seq<Key> Path, ItemPicture.Live Picture, SKSize Footprint, FootprintPolicy Policy, ImageFit Fit, SKRect Frame, SKRect Clip)> Pictured => _pictured.Value;

    internal SpatialIndex<PlacedNode> Spatial => _spatial.Value;

    internal HashMap<Seq<Key>, Scroller> Scrollers => _scrolling.Value.Scrollers;

    internal HashMap<Seq<Key>, SKRect> Shown
        => toHashMap(Bearing(NodeTrait.Listing).Choose(layout => At(layout.Path).Map(static held => (held.Layout.Path,
            Seen: NodePlace.Absolute(SKRect.Intersect(held.Frame, held.Place.Clip), SKPoint.Empty - held.Frame.Location))))
            .Filter(static held => !held.Seen.IsEmpty));

    internal HashMap<Seq<Key>, SKPoint> Shifts => _scrolling.Value.Shifts;

    private Seq<LayoutNode> Bearing(NodeTrait trait) => Layout.Bearing(trait).Choose(Index.Find).Strict();

    public bool Equals([NotNullWhen(true)] PaneTree? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [TRANSITIONS]

    internal Reconciliation Adjust(Seq<Key> path, Func<float, float> move)
        => (from scroller in ScrollerAt(path)
            let value = scroller.Overflow.Clamped(move(scroller.Value))
            where value.CompareTo(scroller.Value) is not 0
            select Offset(Offsets.AddOrUpdate(scroller.Stored, scroller.Held(value)), Seq(scroller.Stored)))
        .IfNone(() => Reconciliation.Unchanged(this));

    internal Reconciliation Reveal(Seq<Key> path)
        => (Frame(path) | (from key in path.Last
                           from list in At(path.Init)
                           from node in list.Layout.View.Case<View.List>()
                           from reserved in Layouts.Reserved(list.Layout, node, key)
                           select NodePlace.Absolute(reserved, list.Frame.Location))).Map(target => ScrollAncestors(path).Fold(
                (Offsets, Target: target, Moved: Seq<Seq<Key>>()),
                (held, scroller) => At(scroller.Owner).Map(owner => scroller.Revealing(NodePlace.Absolute(owner.Layout.ContentBox, owner.Frame.Location), held.Target))
                    .Filter(static moved => moved.CompareTo(0f) is not 0).Match(
                        Some: moved => (held.Offsets.AddOrUpdate(scroller.Stored, scroller.Held(scroller.Value + moved)),
                            NodePlace.Absolute(held.Target, (SKPoint)scroller.Axis.With(Vector2.Zero, -moved)), held.Moved.Add(scroller.Stored)),
                        None: () => held)))
            .Filter(static revealed => !revealed.Moved.IsEmpty)
            .Match(Some: revealed => Offset(revealed.Offsets, revealed.Moved), None: () => Reconciliation.Unchanged(this));

    internal (Reconciliation Change, HashSet<Seq<Key>> Scrolls) Revealed(Option<PaneTree> prior)
        => Watching.Choose(layout => prior.Bind(held => held.Index.Find(layout.Path)) switch {
            var was when was.Exists(held => ReferenceEquals(held, layout)) => None,
            var was => layout.Lead.Filter(lead => was.Bind(static held => held.Lead) != Some(lead)),
        })
            .Fold((Change: Reconciliation.Unchanged(this), Scrolls: HashSet<Seq<Key>>()), static (held, lead) => {
                Reconciliation shown = held.Change.Tree.Reveal(lead);
                return (shown with { Damage = held.Change.Damage.Combine(shown.Damage) },
                    held.Scrolls.Union(held.Change.Tree.ScrollAncestors(lead).Map(static scroller => scroller.Stored)));
            });

    private Seq<Scroller> ScrollAncestors(Seq<Key> path) => path.Inits.Rev().Tail.Choose(ScrollerAt);

    internal Reconciliation Fragment(Seq<Key> plot, Option<View> overlay) {
        Option<LayoutNode> was = Fragments.Find(plot);
        Option<LayoutNode> now = from node in overlay from layout in Index.Find(plot) select Fragmented(_pass, layout, node, was);
        return new Reconciliation(this with { Fragments = now.Match(Some: laid => Fragments.AddOrUpdate(plot, laid), None: () => Fragments.Remove(plot)) },
            new Damage((was.ToSeq() + now.ToSeq()).Choose(laid => Damage.Reached(this, plot, laid))));
    }

    internal PaneTree Sampled(HashMap<Seq<Key>, SKRect> frames) => Sampled(frames, [], [], [], []);

    internal PaneTree Sampled(
        HashMap<Seq<Key>, SKRect> frames,
        HashMap<Seq<Key>, SKMatrix> transforms,
        HashMap<Seq<Key>, Fraction> opacities,
        HashMap<Seq<Key>, PlotPlane> planes,
        HashMap<Seq<Key>, Figure> figures) {
        HashSet<Seq<Key>> paths = toHashSet(
            (toSeq(frames.Keys) + toSeq(transforms.Keys) + toSeq(opacities.Keys) + toSeq(planes.Keys) + toSeq(figures.Keys))
            .Bind(static path => path.Inits));
        if (paths.IsEmpty) return this;
        LayoutNode root = Drawn(Layout).Cornered();
        return ReferenceEquals(root, Layout) ? this : new PaneTree(Pane, Tier, _pass, root,
            toHashMap(root.Preorder.Map(static node => (node.Path, node))),
            Offsets, Fragments, Some(Outlines));

        LayoutNode Drawn(LayoutNode node) {
            if (!paths.Contains(node.Path)) return node;
            LayoutNode current = node;

            if (planes.Find(node.Path).Case is PlotPlane plane && current.View is View.Plotted plotted && plotted.Plane != plane)
                current = Layouts.Framed(_pass, current with { View = plotted with { Plane = plane } }, current.Frame);

            if (frames.Find(node.Path).Case is SKRect frame && frame != current.Frame)
                current = frame.Size != current.Frame.Size
                    ? Layouts.Framed(_pass, current, frame)
                    : current with { Frame = frame };

            if (transforms.Find(node.Path).Case is SKMatrix transform)
                current = current with { View = current.View with { Style = current.View.Style with { Transform = Some(transform) } } };

            if (opacities.Find(node.Path).Case is Fraction alpha)
                current = current with { View = current.View with { Style = current.View.Style with { Opacity = alpha } } };

            if (figures.Find(node.Path).Case is Figure figure && current.View is View.Mark mark)
                current = current with { View = mark with { Figure = figure } };

            return WithChildren(current, Drawn);
        }
    }

    internal static LayoutNode WithChildren(LayoutNode node, Func<LayoutNode, LayoutNode> draw) {
        Seq<LayoutNode> children = node.Children.Map(draw).Strict();
        return children == node.Children ? node : node with {
            Children = children,
            Members = node.Members.Map((member, index) => node.Children.At(index).Filter(original => ReferenceEquals(member, original))
                .Bind(_ => children.At(index)).IfNone(member)).Strict(),
        };
    }

    internal PaneTree Flown(Key pane, LayoutNode node) {
        LayoutNode rooted = (node with { Frame = SKRect.Create(node.Frame.Size) }).Cornered();
        return new PaneTree(pane, Tier, _pass, rooted,
            toHashMap(rooted.Preorder.Map(static held => (held.Path, held))), [], []);
    }

    internal static LayoutNode Fragmented(LayoutPass pass, LayoutNode plot, View overlay, Option<LayoutNode> held)
        => Layouts.Framed(pass, Layouts.Built(pass, plot.Inner, plot.Path.Add(Key.Slot.Fragment), overlay, held),
            overlay is View.Plotted && plot.View is View.Plotted ? plot.Data : SKRect.Create(plot.Frame.Size)).Cornered(plot.Plotted(SKPoint.Empty));

    private Reconciliation Offset(HashMap<Seq<Key>, float> offsets, Seq<Seq<Key>> stored) {
        Seq<Seq<Key>> moved = Bearing(NodeTrait.Scrolling).Filter(layout => layout.View.Case<View.Scroll>()
            .Exists(scroll => stored.Exists(key => key == Scroller.KeyOf(layout, scroll)))).Map(static layout => layout.Path).Strict();
        PaneTree next = this with { Offsets = offsets };
        return new Reconciliation(next, new Damage(moved.Choose(next.Bounds)));
    }

    // --- [QUERIES]

    internal Option<SKRect> Frame(Seq<Key> path) => At(path).Map(static held => held.Place.Transform.MapRect(InteractionFrame(held)));

    private static SKRect InteractionFrame(PlacedNode node)
        => (from figure in node.Layout.View.Traced.Filter(_ => node.Layout.View.Behavior != Behavior.None)
            from plot in node.Place.Plot
            select SKRect.Inflate(Painted(figure, plot), node.Layout.Style.HalfStroke, node.Layout.Style.HalfStroke)).IfNone(node.Frame);

    private static SKRect Painted(Figure figure, PlotFrame plot) {
        using Outline.Traced trace = Outline.Of(path => figure.Edges(path, plot, Pen.Hit));
        return trace.Path.Bounds;
    }

    internal Option<SKRect> Bounds(Seq<Key> path) => At(path).Map(static held => Damage.Painted(held.Layout, held.Place));

    internal Option<SKRect> Visible(Seq<Key> path) => At(path).Map(static held => held.Place.Transform.MapRect(SKRect.Intersect(held.Frame, held.Place.Clip))).Filter(static shown => !shown.IsEmpty);

    internal SKSize Preferred(SKSize offered) => Layouts.Preferred(_pass with { Prior = [] }, Layout, offered);

    internal Option<PlacedNode> FocusRing(Seq<Key> path) => At(path).Map(static held => held with { Style = held.Layout.Styled(StyleRole.FocusRing) });

    internal Option<Scroller> ScrollerAt(Seq<Key> path)
        => Index.Find(path).Bind(layout => layout.IsHandle switch {
            true => Index.Find(path.Init).Bind(owner => Scroller.Of(owner, Some(layout), Offsets)),
            false => Scroller.Of(layout, None, Offsets),
        });

    internal SKPoint Shift(LayoutNode parent, LayoutNode child)
        => child.View.BoxSizing.Sticks.Bind(_ => Places.Find(parent.Path))
            .Map(place => place.Within(parent, child, Offsets).Origin - NodePlace.Absolute(parent.Frame, place.Origin).Location)
            .IfNone(() => NodePlace.Scrolled(parent, child, Offsets));

    internal bool Owned(Seq<Key> path) => Owner(path).IsSome;

    internal Option<Seq<Key>> Owner(Seq<Key> path) => path.Inits.Rev().Find(prefix => Index.Find(prefix).Exists(static layout => layout.View.Behavior.Part.IsSome));

    internal Option<PlacedNode> At(Seq<Key> path)
        => (from layout in Index.Find(path) from place in Places.Find(path) select new PlacedNode(layout, place))
            || (from span in path.Last.Bind(static key => key.Place)
                from held in At(path.Init)
                from text in held.Layout.TextNode
                from runs in text.Typeset.Parts.Find(span)
                let lines = runs.Map(static run => run.Bounds)
                from laid in lines.Head.Map(first => lines.Tail.Fold(first, SKRect.Union))
                select held with { Frame = SKRect.Create(held.Frame.Location + text.Origin + laid.Location, laid.Size) });

    // --- [HOSTING]

    private (Seq<BackdropShape> Backdrops, HashMap<Key, (SKRect Frame, SKRect Clip)> Placed, Seq<(SKRect Reach, SKRect Bounds)> Sampling) Hosting() {
        Seq<PlacedNode> hosting = Bearing(NodeTrait.Hosting).Choose(layout => At(layout.Path)).Strict();
        SolvedTheme theme = Layout.Cascade.Theme;
        Seq<(PlacedNode Node, BackdropShape Shape)> backdrops = hosting.Choose(held => held.Layout.Style.Backdrop.Map(backdrop => (held, backdrop switch {
            Backdrop.Blur blur => new BackdropShape(backdrop, held.Frame, held.Layout.Corners, held.Layout.Style.Curve, Colors.Ground) { Radius = theme.Points(blur.Radius) },
            Backdrop.Glass glass => new BackdropShape(backdrop, held.Frame, held.Layout.Corners,
                held.Layout.Style.Curve, Colors.Ground) { Spacing = theme.Points(glass.Spacing) },
            Backdrop.Solid => new BackdropShape(backdrop, held.Frame, held.Layout.Corners, held.Layout.Style.Curve, Colors.Ground),
        }))).Strict();
        return (
            backdrops.Map(static held => held.Shape with { Frame = held.Node.Place.Transform.MapRect(held.Shape.Frame) }).Strict(),
            toHashMap(hosting.Choose(static held => held.Layout.View.Case<View.Native>().Map(native => (native.Control, (held.Frame, held.Place.Clip))))),
            backdrops.Choose(static held =>
                from sampled in held.Shape.Sampling(held.Node.Place.Clip)
                let transform = held.Node.Place.Transform
                select (transform.MapRect(sampled), Damage.Painted(held.Node.Layout, held.Node.Place))).Strict());
    }
}

internal sealed record Reconciliation(PaneTree Tree, Damage Damage) {

    // --- [PAIRING]

    internal static Fin<Reconciliation> Of(Option<PaneTree> prior, PaneContent content, Cascade root, SKSize size, LayoutPass pass,
        HashMap<Seq<Key>, Fin<ImageSource>> pictures) {
        LayoutNode arranged = Layouts.Arrange(pass, root, content.Pane, content.Content, size);
        LayoutNode resolved = arranged.HasTrait(NodeTrait.LivePicture) ? Pictured(arranged, None).Cornered() : arranged;
        return Layouts.Unique(resolved, pass.Prior).Map(main => prior
            .Filter(tree => tree.Tier == content.Tier && ReferenceEquals(tree.Layout, main)).Map(Unchanged)
            .IfNone(() => Laid(prior, content, pass, main)));

        LayoutNode Pictured(LayoutNode node, Option<(SKSize Frame, SKSize Envelope)> ancestorEnvelope) {
            if (!node.HasTrait(NodeTrait.LivePicture)) return node;
            Option<(SKSize Frame, SKSize Envelope)> nextEnvelope = node.View switch {
                LivePicture live when live.EffectiveFootprint.Case is SKSize fp && node.Frame is { Width: > 0f, Height: > 0f } => Some((node.Frame.Size, fp)),
                View.Image image when image.Rules.Footprint.Case is SKSize fp && node.Frame is { Width: > 0f, Height: > 0f } => Some((node.Frame.Size, fp)),
                _ => ancestorEnvelope,
            };
            return node.View.Case<LivePicture>().Map(live => {
                Option<Fin<ImageSource>> shown = pictures.Find(node.Path) | live.Shown;
                Option<LivePicture> priorLive = pass.Prior.Find(node.Path).Bind(static held => held.View.Case<LivePicture>());
                bool sameFamily = priorLive.Exists(was => Equals(was.EffectiveFamily, live.EffectiveFamily));
                Option<ImageSource> previous = priorLive.Filter(_ => sameFamily).Bind(static was => was.ReadyImage);
                bool switchedFamily = priorLive.Exists(was => !Equals(was.EffectiveFamily, live.EffectiveFamily) && (was.ReadyImage.IsSome || was.AwaitingReplacement));
                bool hasReady = shown.Exists(static result => result.IsSucc);
                bool awaiting = !hasReady && (switchedFamily || (sameFamily && priorLive.Exists(static was => was.AwaitingReplacement)));
                bool replaced = hasReady && (switchedFamily || (sameFamily && priorLive.Exists(static was => was.AwaitingReplacement)));
                Option<SKSize> propagated = live.EffectiveFootprint
                    | ancestorEnvelope.Map(env => new SKSize(
                        node.Frame.Width * (env.Envelope.Width / env.Frame.Width),
                        node.Frame.Height * (env.Envelope.Height / env.Frame.Height)));
                LivePicture updated = live with {
                    Shown = shown,
                    Previous = previous,
                    Replaced = replaced,
                    AwaitingReplacement = awaiting,
                    Footprint = propagated,
                };
                return updated == live
                    ? node
                    : Layouts.Framed(pass, Layouts.Built(pass, node.Cascade, node.Path, updated, pass.Prior.Find(node.Path)), node.Frame);
            }).IfNone(() => PaneTree.WithChildren(node, child => Pictured(child, nextEnvelope)));
        }
    }

    internal static Reconciliation Unchanged(PaneTree tree) => new(tree, Damage.Empty);

    private static Reconciliation Laid(Option<PaneTree> prior, PaneContent content, LayoutPass pass, LayoutNode main) {
        SKRect window = SKRect.Create(main.Frame.Size);
        SKRect was = prior.Map(static held => held.Window).IfNone(window);
        HashMap<Seq<Key>, float> offsets = Scroller.Anchored(prior.Map(static held => held.Layout), main, prior.Map(static held => held.Offsets).IfNone([]));
        WalkState walked = Matched(prior.Map(static held => held.Layout).ToSeq(), [main], layout => NodePlace.Root(layout, was), layout => NodePlace.Root(layout, window),
            new WalkState(offsets, prior.Exists(held => !held.Layout.Cascade.Theme.Equals(main.Cascade.Theme)),
                Covered: false, prior.Map(static held => held.Index).IfNone([]), []));
        Seq<(Seq<Key> Plot, Option<SKRect> Was, LayoutNode Laid)> fragments = prior.Map(held => toSeq(held.Fragments.AsIterable()).Choose(entry =>
            walked.Index.Find(entry.Key).Map(plot => (entry.Key, Damage.Reached(held, entry.Key, entry.Value),
                PaneTree.Fragmented(pass, plot, entry.Value.View, Some(entry.Value)))))).IfNone([]).Strict();
        PaneTree tree = new(content.Pane, content.Tier, pass, main, walked.Index,
            offsets, toHashMap(fragments.Map(static held => (held.Plot, held.Laid))),
            prior.Map(static held => held.Outlines));
        return new(tree, new Damage(walked.Damage + fragments.Bind(held => Damage.Reached(tree, held.Plot, held.Laid) switch {
            var now when now == held.Was => Seq<SKRect>(),
            var now => held.Was.ToSeq() + now.ToSeq(),
        })));
    }

    // --- [WALK]

    private sealed record WalkState(HashMap<Seq<Key>, float> Offsets, bool Restyled, bool Covered, HashMap<Seq<Key>, LayoutNode> Index, Seq<SKRect> Damage) {
        internal WalkState Damaged(Seq<SKRect> reach)
            => Covered switch {
                true => this,
                false => this with { Damage = Damage + reach },
            };
    }

    private static WalkState Walk(LayoutNode before, LayoutNode after, NodePlace was, NodePlace now, WalkState state) {
        bool replotted = (before.View, after.View) switch {
            (View.Plotted { Plane: var prior }, View.Plotted { Plane: var next }) => prior != next,
            (View, View) => false,
        };
        bool moved = state.Restyled || was != now || before.Frame != after.Frame || replotted || before.Alpha != after.Alpha;
        return (Same: ReferenceEquals(before, after), moved) switch {
            (true, false) => state,
            (true, true) => state.Damaged(Reaching()),
            (false, true) => Inside(state.Damaged(Reaching()) with { Covered = true }) with { Covered = state.Covered },
            (false, false) => Inside((before.Corners != after.Corners || !before.Style.Equals(after.Style)
                || (before.Children.IsEmpty && after.Children.IsEmpty && !Layouts.VisuallySame(before.View, after.View))) switch {
                    true => state.Damaged([Damage.Painted(before, was), Damage.Painted(after, now)]),
                    false => state,
                }),
        };

        Seq<SKRect> Reaching() => Seq(Damage.Extents(before, was), Damage.Extents(after, now)).Somes().Strict();

        WalkState Inside(WalkState held)
            => Matched(before.Children, after.Children, child => was.Within(before, child, held.Offsets), child =>
                now.Within(after, child, held.Offsets), held with { Index = held.Index.AddOrUpdate(after.Path, after) });
    }

    private static WalkState Matched(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, NodePlace> was, Func<LayoutNode, NodePlace> now, WalkState state) {
        Lazy<ILookup<Seq<Key>, LayoutNode>> prior = new(() => before.ToLookup(static held => held.Path));
        Seq<(LayoutNode Laid, Option<LayoutNode> Was)> paired = after.Map((laid, index) =>
            (laid, before.At(index).Filter(held => ReferenceEquals(held, laid) || held.Path == laid.Path) || toSeq(prior.Value[laid.Path]).Head)).Strict();
        Seq<LayoutNode> kept = paired.Choose(static pair => pair.Was).Strict();
        return (kept.Count == before.Count ? [] : toSeq(before.Except(kept))).Fold(
            paired.Fold(state, (held, pair) => pair.Was.Match(Some: matched => Walk(matched, pair.Laid,
                was(matched), now(pair.Laid), held), None: () => Added(pair.Laid, now(pair.Laid), held))),
            (held, gone) => Removed(gone, was(gone), held));
    }

    private static WalkState Added(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held))) }).Damaged(Damage.Extents(layout, place).ToSeq());

    private static WalkState Removed(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.RemoveRange(layout.Preorder.Map(static held => held.Path)) }).Damaged(Damage.Extents(layout, place).ToSeq());
}

internal sealed record Damage(Seq<SKRect> Areas) : Monoid<Damage> {
    public static Damage Empty { get; } = new(Seq<SKRect>());

    public Damage Combine(Damage rhs) => new(Areas + rhs.Areas);

    internal Damage Sampled(PaneTree tree) => new(Areas + tree.Sampling.Filter(glass => Areas.Exists(rect => rect.IntersectsWith(glass.Reach))).Map(static glass => glass.Bounds));

    internal static Option<SKRect> Extents(LayoutNode layout, NodePlace place) {
        SKRect expanded = Filter.Expand(layout.Style.Filters, NodePlace.Absolute(layout.SubtreeBounds, place.Origin));
        SKRect clipped = SKRect.Intersect(expanded, place.Clip);
        if (clipped.IsEmpty) return None;
        SKRect mapped = place.Transform.MapRect(clipped);
        (float fx, float fy) = Filter.Outset(layout.Style.Filters, place.Transform);
        return Some(fx > 0f || fy > 0f ? SKRect.Inflate(mapped, fx, fy) : mapped);
    }

    internal static SKRect Painted(LayoutNode layout, NodePlace place) {
        SKRect expanded = Filter.Expand(layout.Style.Filters, NodePlace.Absolute(layout.Painted, place.Origin));
        SKRect clipped = SKRect.Intersect(expanded, place.Clip);
        if (clipped.IsEmpty) return SKRect.Empty;
        SKRect mapped = place.Transform.MapRect(clipped);
        (float fx, float fy) = Filter.Outset(layout.Style.Filters, place.Transform);
        return fx > 0f || fy > 0f ? SKRect.Inflate(mapped, fx, fy) : mapped;
    }

    internal static Option<SKRect> Reached(PaneTree tree, Seq<Key> plot, LayoutNode fragment) => tree.At(plot).Bind(held => Extents(fragment, held.Place.Within(held.Layout, fragment, tree.Offsets)));
}
