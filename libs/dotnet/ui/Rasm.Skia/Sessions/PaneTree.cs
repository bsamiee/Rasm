using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PaneTree {
    private readonly Lazy<Seq<(Seq<Key> Path, LivePicture Live, SKSize Footprint, SKRect Frame, SKRect Clip)>> _pictured;
    private readonly Lazy<(HashMap<Seq<Key>, BackdropShape> Backed, Seq<BackdropShape> Backdrops, HashMap<Key, (SKRect Frame, SKRect Clip)> Placed, Seq<(SKRect Reach, SKRect Bounds)> Sampling)> _hosting;
    private readonly Lazy<(HashMap<Seq<Key>, Scroller> Scrollers, HashMap<Seq<Key>, SKPoint> Shifts)> _scrolling;
    private readonly Lazy<SpatialIndex<PlacedNode>> _spatial;

    internal Key Pane { get; }
    internal Tier Tier { get; }
    internal ResourceCache<HitShape, Outline> Outlines { get; }
    internal LayoutNode Layout { get; }
    internal LayoutPass Pass { get; }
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
                select (layout.Path, live, live.Rules.Footprint.IfNone(() => AncestorFootprint(layout.Path, layout.Frame.Size)),
                    at.Place.Transform.MapRect(at.Frame), at.Place.Transform.MapRect(at.Place.Clip))).Strict());
            _spatial = new(() => SpatialIndex.Of(Index.Count <= SpatialIndex.TreeThreshold ? [] : Places.PaintOrder(Layout)
                .Map(static placed => (placed.Place.Transform.MapRect(NodePlace.Absolute(placed.Layout.Touch, placed.Place.Origin)), placed))));
        }
    }

    internal PaneTree(Key pane, Tier tier, LayoutPass pass, LayoutNode layout, HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, float> offsets, HashMap<Seq<Key>, LayoutNode> fragments,
        Option<ResourceCache<HitShape, Outline>> outlines = default) {
        (Pane, Tier, Pass, Outlines, Layout, Index, Fragments) = (pane, tier, pass.Retained(),
            outlines.IfNone(static () => new ResourceCache<HitShape, Outline>(static value => value.Dispose())), layout, index, fragments);
        Offsets = toHashMap(Bearing(NodeTrait.Scrolling).Choose(held => Scroller.Of(held, None, offsets))
            .Filter(scroller => offsets.ContainsKey(scroller.Stored)).DistinctBy(static scroller => scroller.Stored)
            .Select(static scroller => (scroller.Stored, scroller.Held(scroller.Value))));
    }

    internal LayoutNode Content => SolvedTheme.IsGround(Layout.View) && Layout.Children is [var content] ? content : Layout;
    internal PaneColors Colors => Layout.Cascade.Colors;
    internal SKRect Window => SKRect.Create(Layout.Frame.Size);

    internal Seq<LayoutNode> Timed => Bearing(NodeTrait.Timed);
    internal Seq<LayoutNode> Expiring => Bearing(NodeTrait.Expiring);
    internal Seq<LayoutNode> Pointing => Bearing(NodeTrait.Pointing).Rev();
    internal Seq<LayoutNode> Watching => Bearing(NodeTrait.Watching);
    internal Seq<LayoutNode> Transiting => Bearing(NodeTrait.Transiting);
    internal Seq<LayoutNode> Shortcuts => Bearing(NodeTrait.Shortcut);
    internal Seq<Seq<Key>> Highlighted => Bearing(NodeTrait.Highlighted).Map(static layout => layout.Path);

    internal HashMap<Seq<Key>, BackdropShape> Backed => _hosting.Value.Backed;
    internal Seq<BackdropShape> Backdrops => _hosting.Value.Backdrops;
    internal HashMap<Key, (SKRect Frame, SKRect Clip)> Placed => _hosting.Value.Placed;
    internal Seq<(SKRect Reach, SKRect Bounds)> Sampling => _hosting.Value.Sampling;

    internal Seq<(Seq<Key> Path, LivePicture Live, SKSize Footprint, SKRect Frame, SKRect Clip)> Pictured => _pictured.Value;
    internal SpatialIndex<PlacedNode> Spatial => _spatial.Value;
    internal HashMap<Seq<Key>, Scroller> Scrollers => _scrolling.Value.Scrollers;
    internal HashMap<Seq<Key>, SKPoint> Shifts => _scrolling.Value.Shifts;

    internal HashMap<Seq<Key>, SKRect> Shown
        => toHashMap(Bearing(NodeTrait.Listing).Choose(layout => At(layout.Path).Map(static held => (held.Layout.Path,
            Seen: NodePlace.Absolute(SKRect.Intersect(held.Frame, held.Place.Clip), SKPoint.Empty - held.Frame.Location))))
            .Filter(static held => !held.Seen.IsEmpty));

    private Seq<LayoutNode> Bearing(NodeTrait trait) => Layout.Bearing(trait).Strict();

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
        => (Frame(path) || path.Inits.Rev().Tail.Choose(prefix =>
                from list in At(prefix)
                from node in list.Layout.View.Case<View.List>()
                from key in path.At(prefix.Count)
                from reserved in Lattice.Reserved(list.Layout, node, key)
                select NodePlace.Absolute(reserved, list.Frame.Location)).Head).Map(target => ScrollAncestors(path).Fold(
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

    internal Reconciliation Fragment(Seq<Key> plot, Option<View> overlay) {
        Option<LayoutNode> was = Fragments.Find(plot);
        Option<LayoutNode> now = from node in overlay from layout in Index.Find(plot) select Fragmented(Pass, layout, node, was);
        return new Reconciliation(this with { Fragments = now.Match(Some: laid => Fragments.AddOrUpdate(plot, laid), None: () => Fragments.Remove(plot)) },
            new Damage((was.ToSeq() + now.ToSeq()).Choose(laid => Damage.Reached(this, plot, laid))));
    }

    internal PaneTree Sampled(Seq<Seq<Key>> animated, Func<LayoutNode, (SKRect Frame, View View)> sample) {
        HashSet<Seq<Key>> affected = toHashSet(animated.Bind(static path => path.Inits));
        LayoutNode root = affected.IsEmpty ? Layout : Sampled(Layout).Cornered();
        return ReferenceEquals(root, Layout) ? this : new PaneTree(Pane, Tier, Pass, root, Reindexed(Index, root), Offsets, Fragments, Some(Outlines));

        static HashMap<Seq<Key>, LayoutNode> Reindexed(HashMap<Seq<Key>, LayoutNode> index, LayoutNode node) {
            return index.Find(node.Path).Match(
                Some: held => ReferenceEquals(held, node) ? index : Replaced(index.RemoveRange(Gone(held).Bind(static gone => gone.Preorder).Map(static gone => gone.Path))),
                None: () => Replaced(index));

            HashMap<Seq<Key>, LayoutNode> Replaced(HashMap<Seq<Key>, LayoutNode> kept) => node.Children.Fold(kept.AddOrUpdate(node.Path, node), Reindexed);

            Seq<LayoutNode> Gone(LayoutNode held) {
                HashSet<Seq<Key>> shown = toHashSet(node.Children.Map(static child => child.Path));
                return held.Children.Filter(child => !shown.Contains(child.Path)).Strict();
            }
        }

        LayoutNode Sampled(LayoutNode node) => affected.Contains(node.Path) ? Reframed(node) : node;

        LayoutNode Reframed(LayoutNode node) {
            (SKRect frame, View view) = sample(node);
            bool replotted = (node.View, view) is (View.Plotted before, View.Plotted after) && before.Plane != after.Plane;
            bool resized = float.Abs(frame.Width - node.Frame.Width) >= Tween.Rounding || float.Abs(frame.Height - node.Frame.Height) >= Tween.Rounding;
            LayoutNode shown = resized || replotted
                ? Layouts.Framed(Pass with { Adapts = false }, node with { View = view }, frame)
                : frame != node.Frame || view != node.View ? node with { Frame = SKRect.Create(frame.Location, node.Frame.Size), View = view } : node;
            return shown.WithChildren(shown.Children.Map(Sampled).Strict());
        }
    }

    internal PaneTree Flown(Key pane, LayoutNode node) {
        LayoutNode rooted = (node with { Frame = SKRect.Create(node.Frame.Size) }).Cornered();
        return new PaneTree(pane, Tier, Pass, rooted,
            toHashMap(rooted.Preorder.Map(static held => (held.Path, held))), [], []);
    }

    internal static LayoutNode Fragmented(LayoutPass pass, LayoutNode plot, View overlay, Option<LayoutNode> held) {
        SKRect frame = overlay is View.Plotted && plot.View is View.Plotted ? plot.Data : SKRect.Create(plot.Frame.Size);
        return Layouts.Framed(pass, Layouts.Built(pass, plot.Inner, plot.Path.Add(Slots.Fragment), overlay, held, Some(frame.Size)), frame)
            .Cornered(plot.Plotted(SKPoint.Empty));
    }

    private Seq<Scroller> ScrollAncestors(Seq<Key> path) => path.Inits.Rev().Tail.Choose(ScrollerAt);

    private Reconciliation Offset(HashMap<Seq<Key>, float> offsets, Seq<Seq<Key>> stored) {
        Seq<Seq<Key>> moved = Bearing(NodeTrait.Scrolling).Filter(layout => layout.View.Case<View.Scroll>()
            .Exists(scroll => stored.Exists(key => key == Scroller.KeyOf(layout, scroll)))).Map(static layout => layout.Path).Strict();
        PaneTree next = this with { Offsets = offsets };
        return new Reconciliation(next, new Damage(moved.Choose(next.Bounds)));
    }

    // --- [QUERIES]

    internal Option<SKRect> Frame(Seq<Key> path) => At(path).Map(static held => held.Place.Transform.MapRect(InteractionFrame(held)));

    internal Seq<Seq<Key>> WithLabel(Seq<Key> path)
        => path.Cons(Index.Find(path).Bind(static layout => layout.View.Accessibility.LabelledBy).Bind(label =>
            toSeq(Index.Keys).Filter(held => held != path && label.Ends(held))
                .Map(held => (Path: Some(held), Shared: path.AsSpan().CommonPrefixLength(held.AsSpan())))
                .DefaultIfEmpty().MaxBy(static held => held.Shared).Path).ToSeq()).Strict();

    internal Seq<(SKRect Frame, Corners Corners, Touches Takes)> Touching() {
        return Within(Layout);

        Seq<(SKRect Frame, Corners Corners, Touches Takes)> Within(LayoutNode layout)
            => layout.View.Behavior switch {
                _ when !layout.Visible => [],
                var behavior when layout.HasBackground || behavior.Interaction.IsSome || behavior.Lift.IsSome || behavior.Drop.IsSome || !behavior.Menu.IsEmpty || layout.View is View.Opening
                    => Frame(layout, TouchKinds(layout)),
                _ => (layout.View.Hovers ? Frame(layout, Touches.None) : []) + layout.Children.Bind(Within),
            };

        Seq<(SKRect Frame, Corners Corners, Touches Takes)> Frame(LayoutNode layout, Touches kinds)
            => Visible(layout.Path).Map(frame => (frame, layout.Corners, kinds)).ToSeq();

        static Touches TouchKinds(LayoutNode layout)
            => layout.Preorder.Fold(Touches.Press, static (flags, node) =>
                flags | (!node.View.Behavior.Menu.IsEmpty || node.View is View.Opening { Trigger: Trigger.Secondary or Trigger.Held }
                    || node.View.Behavior.Interaction.Exists(static part => part is Interaction.Press { Secondary.IsSome: true }) ? Touches.Menu : Touches.None)
                    | (node.View.Behavior.Interaction.Exists(static part => part is Interaction.Navigate or Interaction.Drag) ? Touches.Scroll | Touches.Magnify
                        : node.View is View.Scroll ? Touches.Scroll : Touches.None));
    }

    internal Option<SKRect> Bounds(Seq<Key> path) => At(path).Map(static held => Damage.Painted(held.Layout, held.Place));
    internal Option<SKRect> Visible(Seq<Key> path) => At(path).Map(static held => held.Place.Transform.MapRect(SKRect.Intersect(held.Frame, held.Place.Clip))).Filter(static shown => !shown.IsEmpty);
    internal SKSize Preferred(SKSize offered) => Layouts.Preferred(Pass, Layout, new SKSize(float.Max(Layout.MinimumWidth, offered.Width), offered.Height)).Size;
    internal Option<PlacedNode> FocusRing(Seq<Key> path) => At(path).Map(static held => held with { Style = held.Layout.Styled(StyleRole.FocusRing) });

    internal Option<Scroller> ScrollerAt(Seq<Key> path)
        => Index.Find(path).Bind(layout => layout.IsHandle switch {
            true => Index.Find(path.Init).Bind(owner => Scroller.Of(owner, Some(layout), Offsets)),
            false => Scroller.Of(layout, None, Offsets),
        });

    internal SKPoint Shift(LayoutNode parent, LayoutNode child)
        => (from owner in Places.At(parent.Path)
            from placed in Places.At(child.Path)
            select placed.Place.Origin - owner.Frame.Location).IfNone(SKPoint.Empty);

    internal bool Owned(Seq<Key> path) => Owner(path).IsSome;
    internal Option<Seq<Key>> Owner(Seq<Key> path) => path.Inits.Rev().Find(prefix => Index.Find(prefix).Exists(static layout => layout.View.Behavior.Interaction.IsSome));

    internal Option<InteractionOwner> InteractionAt(Seq<Key> path)
        => from owned in (from layout in Index.Find(path) from part in layout.View.Behavior.Interaction select (Layout: layout, Interaction: part))
                         | (from key in path.Last
                            from layout in Index.Find(path.Init)
                            from place in SpanAt(key)
                            from text in layout.TextNode
                            from spanned in text.Written.Spans.At(place)
                            from part in spanned.Interaction
                            select (Layout: layout, Interaction: part))
           from bounds in Frame(path)
           select new InteractionOwner(path, owned.Layout, owned.Interaction, bounds);

    internal Option<PlacedNode> At(Seq<Key> path)
        => Places.At(path)
            || (from span in path.Last.Bind(SpanAt)
                from held in At(path.Init)
                from text in held.Layout.TextNode
                from runs in text.Typeset.Groups.Find(span)
                let lines = runs.Map(static run => run.Box)
                from laid in lines.Head.Map(first => lines.Tail.Fold(first, SKRect.Union))
                select held with { Frame = SKRect.Create(held.Frame.Location + text.Origin + laid.Location, laid.Size) });

    internal static Option<SKSize> Footprint(View view)
        => view.Case<LivePicture>().Bind(static live => live.Rules.Footprint)
            || view.Case<View.Image>().Bind(static image => image.Rules.Footprint);

    private static SKRect InteractionFrame(PlacedNode node)
        => (from figure in node.Layout.View.Traced.Filter(_ => node.Layout.View.Behavior != Behavior.None)
            from plot in node.Place.Plot
            select SKRect.Inflate(Painted(figure, plot), node.Layout.Style.HalfStroke, node.Layout.Style.HalfStroke)).IfNone(node.Frame);

    private static SKRect Painted(Figure figure, PlotFrame plot) {
        using SKPath trace = Outline.Built(path => figure.Edges(path, plot, Pen.Hit));
        return trace.Bounds;
    }

    private static Option<int> SpanAt(Key key) => key is Key.Position { Index: <= int.MaxValue and var index } ? Some((int)index) : None;

    private SKSize AncestorFootprint(Seq<Key> path, SKSize fallback)
        => path.Inits.Rev().Tail.Choose(prefix =>
            from ancestor in Index.Find(prefix)
            from envelope in Footprint(ancestor.View)
            where ancestor.Frame is { Width: > 0f, Height: > 0f }
            select new SKSize(
                fallback.Width * (envelope.Width / ancestor.Frame.Width),
                fallback.Height * (envelope.Height / ancestor.Frame.Height))).Head.IfNone(fallback);

    private (HashMap<Seq<Key>, BackdropShape> Backed, Seq<BackdropShape> Backdrops, HashMap<Key, (SKRect Frame, SKRect Clip)> Placed,
        Seq<(SKRect Reach, SKRect Bounds)> Sampling) Hosting() {
        Seq<PlacedNode> hosting = Bearing(NodeTrait.Hosting).Choose(layout => At(layout.Path)).Strict();
        SolvedTheme theme = Layout.Cascade.Theme;
        Seq<(PlacedNode Node, BackdropShape Shape)> backdrops = hosting.Choose(held => held.Layout.Style.Backdrop.Map(backdrop => (held, backdrop switch {
            Backdrop.Blur blur => new BackdropShape(backdrop, held.Frame, held.Layout.Corners, held.Layout.Style.Curve, Colors.Ground) { Radius = theme.Points(blur.Radius) },
            Backdrop.Glass glass => new BackdropShape(backdrop, held.Frame, held.Layout.Corners,
                held.Layout.Style.Curve, Colors.Ground) {
                Spacing = theme.Points(glass.Spacing),
                Transmission = glass.Sheet.Bind(static sheet => sheet.Tint).Bind(tint => held.Layout.Style.Pigment(tint)),
            },
            Backdrop.Solid => new BackdropShape(backdrop, held.Frame, held.Layout.Corners, held.Layout.Style.Curve, Colors.Ground),
        }))).Strict();
        Seq<(Seq<Key> Path, BackdropShape Shape)> placed = backdrops.Map(static held => (held.Node.Layout.Path,
            Shape: held.Shape with { Frame = held.Node.Place.Transform.MapRect(held.Shape.Frame) })).Strict();
        return (
            toHashMap(placed),
            placed.Map(static held => held.Shape).Strict(),
            toHashMap(hosting.Choose(static held => held.Layout.View.Case<View.Native>().Map(native =>
                (native.Control, (held.Place.Transform.MapRect(held.Frame), held.Place.Transform.MapRect(held.Place.Clip)))))),
            backdrops.Choose(static held =>
                from sampled in held.Shape.Sampling(held.Node.Place.Clip)
                let transform = held.Node.Place.Transform
                select (transform.MapRect(sampled), Damage.Painted(held.Node.Layout, held.Node.Place))).Strict());
    }
}

internal sealed record Reconciliation(PaneTree Tree, Damage Damage) {
    private sealed record WalkState(HashMap<Seq<Key>, float> Before, HashMap<Seq<Key>, float> After, bool Restyled, bool Covered,
        HashMap<Seq<Key>, LayoutNode> Index, Seq<SKRect> Damage) {
        internal WalkState Damaged(Seq<SKRect> reach)
            => Covered switch {
                true => this,
                false => this with { Damage = Damage + reach },
            };
    }

    // --- [PAIRING]

    internal static Fin<Reconciliation> Of(Option<PaneTree> prior, PaneContent content, Cascade root, SKSize size, LayoutPass pass,
        HashMap<Seq<Key>, Fin<ImageSource>> pictures, Option<LayoutNode> measured = default) {
        LayoutNode arranged = Layouts.Arrange(pass, root, content.Pane, root.Theme.Grounded(content.Tier, content.Content), size, measured);
        LayoutNode resolved = arranged.HasTrait(NodeTrait.LivePicture) ? Pictured(arranged, None).Cornered() : arranged;
        return Layouts.Unique(resolved, pass.Prior).Map(main => prior
            .Filter(tree => tree.Tier == content.Tier && ReferenceEquals(tree.Layout, main)).Map(Unchanged)
            .IfNone(() => Laid(prior, content, pass, main)));

        LayoutNode Pictured(LayoutNode node, Option<(SKSize Frame, SKSize Envelope)> ancestorEnvelope)
            => !node.HasTrait(NodeTrait.LivePicture) ? node : node.View.Case<LivePicture>().Map(live => {
                Option<Fin<ImageSource>> shown = pictures.Find(node.Path) | live.Shown;
                Option<LivePicture> priorLive = pass.Prior.Find(node.Path).Bind(static held => held.View.Case<LivePicture>());
                bool sameFamily = priorLive.Exists(was => Equals(was.EffectiveFamily, live.EffectiveFamily));
                Option<ImageSource> previous = priorLive.Filter(_ => sameFamily).Bind(static was => was.ReadyImage);
                bool switchedFamily = priorLive.Exists(was => !Equals(was.EffectiveFamily, live.EffectiveFamily) && (was.ReadyImage.IsSome || was.AwaitingReplacement));
                bool hasReady = shown.Exists(static result => result.IsSucc);
                bool replacement = switchedFamily || (sameFamily && priorLive.Exists(static was => was.AwaitingReplacement));
                Option<SKSize> propagated = live.Rules.Footprint
                    | ancestorEnvelope.Map(env => new SKSize(
                        node.Frame.Width * (env.Envelope.Width / env.Frame.Width),
                        node.Frame.Height * (env.Envelope.Height / env.Frame.Height)));
                LivePicture updated = live with {
                    Shown = shown,
                    Previous = previous,
                    Replaced = hasReady && replacement,
                    AwaitingReplacement = !hasReady && replacement,
                    Rules = live.Rules with { Footprint = propagated },
                };
                return updated == live
                    ? node
                    : Layouts.Framed(pass, Layouts.Built(pass, node.Cascade, node.Path, updated, pass.Prior.Find(node.Path), Some(node.Frame.Size)), node.Frame);
            }).IfNone(() => {
                Option<(SKSize Frame, SKSize Envelope)> nextEnvelope = PaneTree.Footprint(node.View)
                    .Filter(_ => node.Frame is { Width: > 0f, Height: > 0f })
                    .Map(footprint => (Frame: node.Frame.Size, Envelope: footprint)) || ancestorEnvelope;
                return node.WithChildren(node.Children.Map(child => Pictured(child, nextEnvelope)).Strict());
            });
    }

    internal static Reconciliation Unchanged(PaneTree tree) => new(tree, Damage.Empty);

    private static Reconciliation Laid(Option<PaneTree> prior, PaneContent content, LayoutPass pass, LayoutNode main) {
        SKRect window = SKRect.Create(main.Frame.Size);
        SKRect was = prior.Map(static held => held.Window).IfNone(window);
        HashMap<Seq<Key>, float> previous = prior.Map(static held => held.Offsets).IfNone([]);
        HashMap<Seq<Key>, LayoutNode> existing = prior.Map(static held => held.Index).IfNone([]);
        HashMap<Seq<Key>, float> offsets = Scroller.Anchored(existing, pass.Shown, main, previous);
        WalkState walked = Matched(prior.Map(static held => held.Layout).ToSeq(), [main], layout => NodePlace.Root(layout, was), layout => NodePlace.Root(layout, window),
            new WalkState(previous, offsets, prior.Exists(held => !held.Layout.Cascade.Theme.Equals(main.Cascade.Theme)), Covered: false, existing, []));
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

    private static WalkState Walk(LayoutNode before, LayoutNode after, NodePlace was, NodePlace now, WalkState state, bool reordered = false) {
        bool replotted = (before.View, after.View) switch {
            (View.Plotted { Plane: var prior }, View.Plotted { Plane: var next }) => prior != next,
            (View, View) => false,
        };
        bool moved = reordered || state.Restyled || was != now || before.Frame != after.Frame || replotted || before.Alpha != after.Alpha
            || ((before.View, after.View) is (View.Scroll left, View.Scroll right)
                && state.Before.Find(Scroller.KeyOf(before, left)) != state.After.Find(Scroller.KeyOf(after, right)));
        bool same = ReferenceEquals(before, after);
        return (same, moved || (!same && (!before.Filters.IsEmpty || !after.Filters.IsEmpty))) switch {
            (true, false) => state,
            (true, true) => state.Damaged(Reaching()),
            (false, true) => Inside(state.Damaged(Reaching()) with { Covered = true }) with { Covered = state.Covered },
            (false, false) => Inside((before.Corners != after.Corners || !before.Style.Equals(after.Style)
                || (before.Children.IsEmpty && after.Children.IsEmpty && !ViewComparison.SameLook(before.View, after.View))) switch {
                    true => state.Damaged([Damage.Painted(before, was), Damage.Painted(after, now)]),
                    false => state,
                }),
        };

        Seq<SKRect> Reaching() => Seq(Damage.Extents(before, was), Damage.Extents(after, now)).Somes().Strict();

        WalkState Inside(WalkState held)
            => Matched(before.PaintOrder, after.PaintOrder, child => was.Within(before, child, held.Before), child =>
                now.Within(after, child, held.After), held with { Index = held.Index.AddOrUpdate(after.Path, after) });
    }

    private static WalkState Matched(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, NodePlace> was, Func<LayoutNode, NodePlace> now, WalkState state) {
        Lazy<HashMap<Seq<Key>, (LayoutNode Node, int Index)>> prior = new(() => before.Fold(
            (Index: 0, Map: HashMap<Seq<Key>, (LayoutNode Node, int Index)>()),
            static (acc, held) => (acc.Index + 1, acc.Map.TryAdd(held.Path, (held, acc.Index)))).Map);
        Seq<(LayoutNode Laid, Option<(LayoutNode Node, int Index)> Was)> paired = after.Map((laid, index) =>
            (laid, before.At(index).Filter(held => ReferenceEquals(held, laid) || held.Path == laid.Path).Map(held => (Node: held, Index: index))
                || prior.Value.Find(laid.Path))).Strict();
        bool flipped = paired.Fold((Last: -1, Flipped: false), static (acc, pair) => pair.Was.Match(
            Some: matched => (int.Max(acc.Last, matched.Index), acc.Flipped || matched.Index < acc.Last),
            None: () => acc)).Flipped;
        HashSet<int> inverted = flipped ? Inverted(paired) : [];
        HashSet<int> kept = toHashSet(paired.Choose(static pair => pair.Was.Map(static held => held.Index)));
        WalkState walked = paired.Fold(state, (held, pair) => pair.Was.Match(
            Some: matched => Walk(matched.Node, pair.Laid, was(matched.Node), now(pair.Laid), held, inverted.Contains(matched.Index)),
            None: () => Added(pair.Laid, now(pair.Laid), held)));
        return kept.Count == before.Count
            ? walked
            : before.Map(static (node, index) => (Node: node, Index: index))
                .Filter(held => !kept.Contains(held.Index))
                .Fold(walked, (held, gone) => Removed(gone.Node, was(gone.Node), held));

        static HashSet<int> Inverted(Seq<(LayoutNode Laid, Option<(LayoutNode Node, int Index)> Was)> pairs) {
            Seq<int> indices = pairs.Choose(static pair => pair.Was.Map(static held => held.Index)).Strict();
            HashSet<int> lowered = indices.Fold((Max: int.MinValue, Marked: HashSet<int>()), static (acc, index) =>
                (int.Max(acc.Max, index), index < acc.Max ? acc.Marked.TryAdd(index) : acc.Marked)).Marked;
            return indices.Rev().Fold((Min: int.MaxValue, Marked: lowered), static (acc, index) =>
                (int.Min(acc.Min, index), index > acc.Min ? acc.Marked.TryAdd(index) : acc.Marked)).Marked;
        }
    }

    private static WalkState Added(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held))) }).Damaged(Damage.Extents(layout, place).ToSeq());

    private static WalkState Removed(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.RemoveRange(layout.Preorder.Map(static held => held.Path)) }).Damaged(Damage.Extents(layout, place).ToSeq());
}

internal sealed record Damage(Seq<SKRect> Areas) : Monoid<Damage> {
    public static Damage Empty { get; } = new(Seq<SKRect>());

    public Damage Combine(Damage rhs) => new(Areas + rhs.Areas);

    internal Damage Sampled(PaneTree tree) {
        return Areas.IsEmpty || tree.Sampling.IsEmpty ? this : Propagated(Areas, tree.Sampling);

        static Damage Propagated(Seq<SKRect> areas, Seq<(SKRect Reach, SKRect Bounds)> remaining) {
            (Seq<(SKRect Reach, SKRect Bounds)> hit, Seq<(SKRect Reach, SKRect Bounds)> rest) = remaining.Partition(glass =>
                areas.Exists(rect => rect.IntersectsWith(glass.Reach)));
            return hit.IsEmpty ? new Damage(areas) : Propagated(areas + hit.Map(static glass => glass.Bounds), rest);
        }
    }

    internal static Option<SKRect> Extents(LayoutNode layout, NodePlace place) => Projected(layout.SubtreeBounds, place);
    internal static SKRect Painted(LayoutNode layout, NodePlace place) => Projected(layout.Painted, place).IfNone(SKRect.Empty);
    internal static Option<SKRect> Reached(PaneTree tree, Seq<Key> plot, LayoutNode fragment) => tree.At(plot).Bind(held => Extents(fragment, held.Place.Within(held.Layout, fragment, tree.Offsets)));

    private static Option<SKRect> Projected(SKRect bounds, NodePlace place)
        => Some(SKRect.Intersect(NodePlace.Absolute(bounds, place.Origin), place.Clip))
            .Filter(static clipped => !clipped.IsEmpty).Map(place.Transform.MapRect);
}
