using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SceneChange(Scene Scene, Seq<SKRect> Damage);

internal sealed record PartOwner(Seq<Key> Path, LayoutNode Layout, Part Part, SKRect Bounds) {
    internal bool Enabled => !Layout.Style.States.Contains(StyleState.Disabled);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record Scene {

    // --- [STATE]

    private static readonly Key s_overlaid = new Key.Named("fragment");
    private readonly HashMap<Seq<Key>, Option<SKPoint>> _opened;
    private readonly ILookup<Seq<Key>, PlacedLayer> _anchors;
    private readonly Seq<LayoutNode> _reachable;
    private readonly Lazy<Unit> _swept;
    private readonly Lazy<(Seq<Hosted> Hosted, HashSet<Seq<Key>> Backdrops, Seq<(SKRect Reach, SKRect Bounds)> Sampling)> _hosting;
    private readonly Lazy<(Seq<AutomationElement> Tree, HashMap<Seq<Key>, AutomationElement> Elements, Seq<Seq<AutomationElement>> Stops)> _automation;

    private Scene(Host host, LayoutPass pass, Slot<OutlineKey, Outline> outlines, LayoutNode root, Seq<LayoutNode> layers, Placements places, HashMap<Seq<Key>, float> offsets, HashMap<Seq<Key>, LayoutNode> fragments) {
        (Host, Shaping, Outlines, Layout, Layers, Places, Fragments, _opened) = (host, pass.Shaping, outlines, root, layers, places, fragments, pass.Opened);
        _swept = new Lazy<Unit>(fun(outlines.Evict));
        Triggered = root.Cons(layers).Bind(LayerStack.Declared).Map(layer => places.Index.Find(layer.Path).IfNone(layer)).Choose(PlacedLayer.Of).Filter(static held => held.Layer.Trigger.IsSome).Strict();
        _anchors = Triggered.Choose(static layer => layer.Anchor.Map(anchor => (Anchor: anchor, Layer: layer))).ToLookup(static held => held.Anchor, static held => held.Layer);
        _reachable = layers.FindIndex(static layer => layer.View is View.Layer { Modal: true }) < 0 ? [] : toSeq(layers.Rev().TakeUntil(static layer => layer.View is View.Layer { Modal: true })).Strict();
        Popups = toHashMap(layers.Choose(layer => LayerStack.Popup(layer, Window).Map(popup => (layer.Path, popup))));
        (RgbConfiguration gamut, RgbConfiguration standard) = (host.Theme.Configuration.Rgb, RgbConfiguration.StandardRgb);
        Extended = (float)host.Headroom > 1f
            || (gamut.ChromaticityR, gamut.ChromaticityG, gamut.ChromaticityB) != (standard.ChromaticityR, standard.ChromaticityG, standard.ChromaticityB)
            || !Bearing(NodeTrait.Extended).IsEmpty;
        Offsets = toHashMap(Bearing(NodeTrait.Scrolling).Choose(layout => Scroller.Of(layout, None, offsets)).Filter(scroller => offsets.ContainsKey(scroller.Stored)).DistinctBy(static scroller => scroller.Stored)
            .Select(static scroller => (scroller.Stored, scroller.Held(scroller.Value))));
    }

    private Host Host { get; }
    internal Shaping Shaping { get; }
    internal Slot<OutlineKey, Outline> Outlines { get; }
    internal LayoutNode Layout { get; }
    internal Seq<LayoutNode> Layers { get; }
    internal Placements Places { get; private init; }
    internal HashMap<Seq<Key>, LayoutNode> Fragments { get; private init; }
    internal Seq<PlacedLayer> Triggered { get; }
    internal HashMap<Seq<Key>, Hosted> Popups { get; }
    internal bool Extended { get; }

    private HashMap<Seq<Key>, float> Offsets {
        get;
        [MemberNotNull(nameof(_hosting), nameof(_automation))]
        init {
            field = value;
            Places = new Placements(Index, Open, value, Window);
            _hosting = new(Hosting);
            _automation = new(() => {
                Seq<AutomationElement> tree = AutomationElement.Projected(this);
                return (tree, toHashMap(AutomationElement.Flattened(tree).Map(static element => (element.Id, element))), Routing.Stops(tree));
            });
        }
    }

    // --- [DERIVED]

    private SKRect Window => SKRect.Create(Layout.Frame.Size);
    internal HashMap<Seq<Key>, LayoutNode> Index => Places.Index;
    internal HashSet<Seq<Key>> Open => Places.Open;
    internal Seq<LayoutNode> Drawn => (Layout.Cons(Layers) + Fragments.Values.ToSeq()).Strict();
    internal Seq<LayoutNode> Timed => Bearing(NodeTrait.Timed);
    internal Seq<LayoutNode> Expiring => Bearing(NodeTrait.Expiring);
    internal Seq<LayoutNode> Pointing => Bearing(NodeTrait.Pointing).Rev();
    internal Seq<LayoutNode> Watching => Bearing(NodeTrait.Watching);
    internal Seq<LayoutNode> Transiting => Bearing(NodeTrait.Transiting);
    internal Seq<LayoutNode> Shortcuts => Bearing(NodeTrait.Shortcut);
    internal Seq<Seq<Key>> Highlighted => Bearing(NodeTrait.Highlighted).Map(static layout => layout.Path);
    internal Seq<Hosted> Hosted => _hosting.Value.Hosted;
    internal HashSet<Seq<Key>> Backdrops => _hosting.Value.Backdrops;
    internal Seq<AutomationElement> Tree => _automation.Value.Tree;
    internal HashMap<Seq<Key>, AutomationElement> Elements => _automation.Value.Elements;
    internal Seq<Seq<AutomationElement>> Stops => _automation.Value.Stops;

    private Seq<LayoutNode> Bearing(NodeTrait trait) => Layout.Cons(Layers).Bind(root => root.Bearing(trait)).Choose(Index.Find).Strict();

    public bool Equals([NotNullWhen(true)] Scene? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [TRANSITIONS]

    internal static Fin<Scene> Of(Cascade root, View view, Host host, Shaping shaping) {
        LayoutPass pass = new([], [], shaping, host.Culture);
        return Layouts.Unique(Layouts.Arrange(pass, root, view, host.Size), []).Map(main => Laid(host, pass, new Slot<OutlineKey, Outline>(static value => value.Dispose()), main, [], None).Scene);
    }

    internal Fin<SceneChange> Reconcile(View root) {
        LayoutPass pass = Pass(Index, Host.Culture);
        return Layouts.Unique(Layouts.Arrange(pass, Layout.Cascade, root, Host.Size), Index).Map(main => Laid(Host, pass, Outlines, main, Offsets, Some(this)));
    }

    internal SceneChange Resize(Host host) => Arranged(Layout.Cascade, host, host.Culture.Equals(Host.Culture) ? Index : [], _opened);

    internal SceneChange Restyle(Host host, StyleSheet sheet) => Arranged(Cascade.Root(host.Theme, sheet, host.Root), host, [], _opened);

    internal SceneChange Opened(HashMap<Seq<Key>, Option<SKPoint>> next)
        => next == _opened ? Unchanged : Arranged(Layout.Cascade, Host, Index.RemoveRange(toHashSet(next.Keys).SymmetricExcept(_opened.Keys).Bind(static path => toHashSet(path.Inits))), next);

    internal Unit Swept() => _swept.Value;

    internal SceneChange Unchanged => new(this, []);

    internal SceneChange Adjust(Seq<Key> path, Func<float, float> move)
        => (from scroller in ScrollerAt(path)
            let value = scroller.Overflow.Clamped(move(scroller.Value))
            where value.CompareTo(scroller.Value) is not 0
            select Offset(Offsets.AddOrUpdate(scroller.Stored, scroller.Held(value)), Seq(scroller.Stored)))
        .IfNone(Unchanged);

    internal SceneChange Reveal(Seq<Key> path)
        => (Frame(path) | (from key in path.Last
                           from lazy in Placed(path.Init)
                           from node in lazy.Layout.View.Windowed
                           from reserved in Lattice.Reserved(lazy.Layout, node, key)
                           select Place.Absolute(reserved, lazy.Frame.Location))).Map(target => path.Inits.Rev().Tail.Choose(ScrollerAt).Fold(
                   (Offsets, Target: target, Moved: Seq<Seq<Key>>()),
                   (held, scroller) => Placed(scroller.Owner).Map(owner => scroller.Revealing(Place.Absolute(owner.Layout.ContentBox, owner.Frame.Location), held.Target))
                       .Filter(static moved => moved.CompareTo(0f) is not 0).Match(
                           Some: moved => (held.Offsets.AddOrUpdate(scroller.Stored, scroller.Held(scroller.Value + moved)), Place.Absolute(held.Target, (SKPoint)scroller.Axis.With(Vector2.Zero, -moved)), held.Moved.Add(scroller.Stored)),
                           None: () => held)))
            .Filter(static revealed => !revealed.Moved.IsEmpty)
            .Match(Some: revealed => Offset(revealed.Offsets, revealed.Moved), None: () => Unchanged);

    internal SceneChange Revealed(Option<Scene> prior)
        => Watching.Choose(layout => prior.Bind(held => held.Index.Find(layout.Path)) switch {
            var was when was.Exists(held => ReferenceEquals(held, layout)) => None,
            var was => layout.Lead.Filter(lead => was.Bind(static held => held.Lead) != Some(lead)),
        })
            .Fold(Unchanged, static (held, lead) => {
                SceneChange shown = held.Scene.Reveal(lead);
                return shown with { Damage = held.Damage + shown.Damage };
            });

    internal SceneChange Fragment(Seq<Key> plot, Option<View> overlay) {
        Option<LayoutNode> was = Fragments.Find(plot);
        Option<LayoutNode> now = from node in overlay from layout in Index.Find(plot) select Fragmented(Pass(Index, Host.Culture), layout, node, was);
        return new SceneChange(this with { Fragments = now.Match(Some: laid => Fragments.AddOrUpdate(plot, laid), None: () => Fragments.Remove(plot)) },
            (was.ToSeq() + now.ToSeq()).Choose(laid => Reached(plot, laid)));
    }

    private LayoutPass Pass(HashMap<Seq<Key>, LayoutNode> prior, CultureInfo culture) => new(prior, _opened, Shaping, culture);

    private SceneChange Arranged(Cascade root, Host host, HashMap<Seq<Key>, LayoutNode> prior, HashMap<Seq<Key>, Option<SKPoint>> next) {
        LayoutPass pass = Pass(prior, host.Culture) with { Opened = next };
        return Laid(host, pass, Outlines, Layouts.Arrange(pass, root, Layout.View, host.Size), Offsets, Some(this));
    }

    private SceneChange Offset(HashMap<Seq<Key>, float> offsets, Seq<Seq<Key>> stored) {
        Seq<Seq<Key>> moved = Bearing(NodeTrait.Scrolling).Filter(layout => layout.View.Scrolling.Exists(scroll => stored.Exists(key => key == Scroller.KeyOf(layout, scroll)))).Map(static layout => layout.Path).Strict();
        SceneChange next = Layers.Choose(PlacedLayer.Of).Exists(layer => layer.Anchor.Exists(anchor => moved.Exists(path => anchor.StartsWith(path))))
            ? Laid(Host, Pass(Index, Host.Culture), Outlines, Layout, offsets, Some(this))
            : new SceneChange(this with { Offsets = offsets }, []);
        return next with { Damage = next.Damage + moved.Choose(next.Scene.Bounds) };
    }

    private static SceneChange Laid(Host host, LayoutPass pass, Slot<OutlineKey, Outline> outlines, LayoutNode main, HashMap<Seq<Key>, float> offsets, Option<Scene> prior) {
        SKRect window = SKRect.Create(main.Frame.Size);
        SKRect was = prior.Map(static held => held.Window).IfNone(window);
        WalkState walked = Matched(prior.Map(static held => held.Layout).ToSeq(), [main], layout => Place.Root(layout, was), layout => Place.Root(layout, window),
            new WalkState(prior.Map(static held => held.Offsets).IfNone(offsets), offsets, prior.Exists(held => !held.Layout.Cascade.Theme.Equals(main.Cascade.Theme)), Covered: false,
                prior.Map(static held => held.Index).IfNone([]), []));
        (Seq<LayoutNode> layers, Placements stack) = LayerStack.Stacked(pass, LayerStack.Declared(main), window, ([], new Placements(walked.Index, [], offsets, window)));
        WalkState stacked = Matched(prior.Map(static held => held.Layers).IfNone([]), layers, layer => Place.Root(layer, was), layer => Place.Root(layer, window), walked);
        HashMap<Seq<Key>, LayoutNode> index = stacked.Index.RemoveRange(prior.ToSeq().Bind(static held => held.Layout.Cons(held.Layers)).Bind(LayerStack.Declared).Map(static layer => layer.Path).Filter(path => !stack.Open.Contains(path)))
            .AddOrUpdateRange(main.Cons(layers).Bind(LayerStack.Declared).Filter(layer => !stack.Open.Contains(layer.Path)).Map(static layer => (layer.Path, layer)));
        Seq<(Seq<Key> Plot, Option<SKRect> Was, LayoutNode Laid)> fragments = prior.Map(held => toSeq(held.Fragments.AsIterable()).Choose(entry =>
            index.Find(entry.Key).Map(plot => (entry.Key, held.Reached(entry.Key, entry.Value), Fragmented(pass, plot, entry.Value.View, Some(entry.Value)))))).IfNone([]).Strict();
        Scene scene = new(host, pass, outlines, main, layers, new Placements(index, stack.Open, offsets, window), offsets, toHashMap(fragments.Map(static held => (held.Plot, held.Laid))));
        return new SceneChange(scene, stacked.Damage + fragments.Bind(held => scene.Reached(held.Plot, held.Laid) switch {
            var now when now == held.Was => Seq<SKRect>(),
            var now => held.Was.ToSeq() + now.ToSeq(),
        }));
    }

    private static LayoutNode Fragmented(LayoutPass pass, LayoutNode plot, View overlay, Option<LayoutNode> held)
        => Layouts.Framed(pass, Layouts.Built(pass, plot.Inner, plot.Path.Add(s_overlaid), overlay, held), SKRect.Create(plot.Frame.Size)).Within(None);

    // --- [DAMAGE]

    private sealed record WalkState(HashMap<Seq<Key>, float> Was, HashMap<Seq<Key>, float> Now, bool Restyled, bool Covered, HashMap<Seq<Key>, LayoutNode> Index, Seq<SKRect> Damage) {
        internal WalkState Damaged(Seq<SKRect> reach) => Covered ? this : this with { Damage = Damage + reach };
    }

    internal Seq<SKRect> Sampled(Seq<SKRect> damage) => damage + _hosting.Value.Sampling.Filter(glass => damage.Exists(rect => rect.IntersectsWith(glass.Reach))).Map(static glass => glass.Bounds);

    private static WalkState Walk(LayoutNode before, LayoutNode after, Place was, Place now, WalkState state) {
        bool moved = state.Restyled || was != now || before.Frame != after.Frame || before.View.Plotted != after.View.Plotted || before.View.Opacity != after.View.Opacity;
        return (Same: ReferenceEquals(before, after), moved) switch {
            (true, false) => state,
            (true, true) => state.Damaged(Reaching()),
            (false, true) => Inside(state.Damaged(Reaching()) with { Covered = true }) with { Covered = state.Covered },
            (false, false) => Inside(before.Corners != after.Corners || !before.Style.Equals(after.Style) || (before.Children.IsEmpty && after.Children.IsEmpty && !before.View.Equals(after.View))
                ? state.Damaged([Painted(before, was), Painted(after, now)]) : state),
        };

        Seq<SKRect> Reaching() => Seq(Extents(before, was), Extents(after, now)).Somes().Strict();

        WalkState Inside(WalkState held) => Matched(before.Children, after.Children, child => was.Within(before, child, held.Was), child => now.Within(after, child, held.Now), held with { Index = held.Index.AddOrUpdate(after.Path, after) });
    }

    private static WalkState Matched(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, Place> was, Func<LayoutNode, Place> now, WalkState state) {
        Lazy<ILookup<Seq<Key>, LayoutNode>> prior = new(() => before.ToLookup(static held => held.Path));
        Seq<(LayoutNode Laid, Option<LayoutNode> Was)> paired = after.Map((laid, index) =>
            (laid, before.At(index).Filter(held => ReferenceEquals(held, laid) || held.Path == laid.Path) || toSeq(prior.Value[laid.Path]).Head)).Strict();
        Seq<LayoutNode> kept = paired.Choose(static pair => pair.Was).Strict();
        return (kept.Count == before.Count ? [] : toSeq(before.Except(kept))).Fold(
            paired.Fold(state, (held, pair) => pair.Was.Match(Some: matched => Walk(matched, pair.Laid, was(matched), now(pair.Laid), held), None: () => Added(pair.Laid, now(pair.Laid), held))),
            (held, gone) => Removed(gone, was(gone), held));
    }

    private static WalkState Added(LayoutNode layout, Place place, WalkState state)
        => (state with { Index = state.Index.AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held))) }).Damaged(Extents(layout, place).ToSeq());

    private static WalkState Removed(LayoutNode layout, Place place, WalkState state)
        => (state with { Index = state.Index.RemoveRange(layout.Preorder.Map(static held => held.Path)) }).Damaged(Extents(layout, place).ToSeq());

    private static Option<SKRect> Extents(LayoutNode layout, Place place)
        => Some(SKRect.Intersect(Place.Absolute(layout.SubtreeBounds, place.Origin), place.Clip)).Filter(static reach => !reach.IsEmpty).Map(place.Transform.MapRect);

    private static SKRect Painted(LayoutNode layout, Place place) => place.Transform.MapRect(SKRect.Intersect(Place.Absolute(layout.Painted, place.Origin), place.Clip));

    private Option<SKRect> Reached(Seq<Key> plot, LayoutNode fragment) => Placed(plot).Bind(held => Extents(fragment, held.Place.Within(held.Layout, fragment, Offsets)));

    // --- [QUERIES]

    internal Option<SKRect> Frame(Seq<Key> path) => Placed(path).Map(static held => held.Place.Transform.MapRect(held.Frame));

    internal Option<SKRect> Bounds(Seq<Key> path) => Placed(path).Map(static held => Painted(held.Layout, held.Place));

    internal Option<SKRect> Visible(Seq<Key> path) => Placed(path).Map(static held => held.Place.Transform.MapRect(SKRect.Intersect(held.Frame, held.Place.Clip))).Filter(static shown => !shown.IsEmpty);

    internal SKSize Preferred(SKSize offered) => Layouts.Preferred(Pass([], Host.Culture), Layout, offered);

    internal Seq<PlacedLayer> Anchoring(Seq<Key> path) => toSeq(_anchors[path]);

    internal Option<PlacedNode> FocusRing(Seq<Key> path)
        => Placed(path).Map(static held => held with { Style = held.Layout.Styled(StyleRole.FocusRing) });

    internal Option<Scroller> ScrollerAt(Seq<Key> path)
        => Index.Find(path).Bind(layout => layout.IsHandle
            ? Index.Find(path.Init).Bind(owner => Scroller.Of(owner, Some(layout), Offsets))
            : Scroller.Of(layout, None, Offsets));

    internal SKPoint Shift(LayoutNode parent, LayoutNode child)
        => (child.View.Sticks.IsSome ? Places.Find(parent.Path) : None).Map(place => place.Within(parent, child, Offsets).Origin - Place.Absolute(parent.Frame, place.Origin).Location).IfNone(() => Place.Scrolled(parent, child, Offsets));

    internal bool Inert(Seq<Key> path) => !_reachable.IsEmpty && !_reachable.Exists(layer => path.StartsWith(layer.Path));

    internal bool Owned(Seq<Key> path) {
        int root = Layers.Filter(layer => path.StartsWith(layer.Path)).Map(static layer => layer.Path.Count).Max(0);
        return path.Inits.Filter(prefix => prefix.Count >= root).Exists(prefix => Index.Find(prefix).Exists(static layout => layout.View.Part.IsSome));
    }

    internal Option<PlacedNode> Placed(Seq<Key> path)
        => (from layout in Index.Find(path) from place in Places.Find(path) select new PlacedNode(layout, place)) switch {
            { IsSome: true } placed => placed,
            _ => from span in path.Last.Bind(static key => Optional(key as Key.Ordinal))
                 from held in Placed(path.Init)
                 from text in held.Layout.TextNode
                 from runs in text.Typeset.Parts.Find((int)span.Index)
                 let lines = runs.Map(static run => run.Bounds)
                 from laid in lines.Head.Map(first => lines.Tail.Fold(first, SKRect.Union))
                 select held with { Frame = SKRect.Create(held.Frame.Location + text.Origin + laid.Location, laid.Size) },
        };

    private (Seq<Hosted> Hosted, HashSet<Seq<Key>> Backdrops, Seq<(SKRect Reach, SKRect Bounds)> Sampling) Hosting() {
        Seq<LayoutNode> bearing = Bearing(NodeTrait.Hosting);
        Seq<Hosted> hosted = bearing.Choose(layout => Placed(layout.Path)).Fold(Seq<Hosted>(), (held, placed) => held + Hosting(held, placed)) + Popups.Values.ToSeq();
        HashSet<Seq<Key>> backdrops = toHashSet(hosted.OfType<Hosted.Backdrop>().Select(static held => held.Path));
        return (hosted.Strict(), backdrops, bearing.Choose(layout =>
            from glass in layout.Glass
            where !backdrops.Contains(layout.Path)
            from bounds in Bounds(layout.Path)
            let reach = Filter.Outset(glass.Backdrop) + glass.Refraction.IfNone(0f)
            select (SKRect.Inflate(bounds, reach, reach), bounds)).Strict());
    }

    private Seq<Hosted> Hosting(Seq<Hosted> earlier, PlacedNode held)
        => held.Layout.View.NativeSlot.Match(
            Some: entry => [new Hosted.Slot(entry) { Path = held.Layout.Path, Frame = held.Frame, Clip = held.Place.Clip }],
            None: () => (from glass in held.Layout.Glass.Filter(_ => held.Layout.Corners.Uniform.IsSome)
                         where Host.Blending.Native(earlier.OfType<Hosted.Slot>().Any(prior => prior.Frame.IntersectsWith(held.Frame)))
                         select (Hosted)new Hosted.Backdrop(held.Layout.Corners, glass.Clear,
                             toSeq(held.Layout.Style.Fills.SkipWhile(static fill => fill is not Material.Glass)).Tail.Choose(static fill => fill.BaseColor).Head.Bind(tint => held.Layout.Cascade.Theme.Color(tint, held.Layout.Style))) {
                             Spacing = Index.Find(held.Layout.Path.Init).Map(static parent => parent.Style.Metrics[Metric.Gap]).IfNone(0f),
                             Path = held.Layout.Path, Frame = held.Frame, Clip = held.Place.Clip,
                         }).ToSeq());

    // --- [HITS]

    private System.Collections.Generic.IEnumerable<(LayoutNode Layout, Place Place, SKPoint Local)> Touched(LayoutNode layout, Place place, SKPoint at)
        => (from local in place.Local(at)
            where layout.View.Traced.IsSome || Place.Absolute(layout.Touch, place.Origin).Contains(local)
            select layout.Children.Rev().AsEnumerable().SelectMany(child => Touched(child, place.Within(layout, child, Offsets), at)).Append((Layout: layout, Place: place, Local: local))).IfNone([]);

    private System.Collections.Generic.IEnumerable<(LayoutNode Layout, Place Place, SKPoint Local)> Touched(SKPoint at) => Layout.Cons(Layers).Rev().AsEnumerable().SelectMany(root => Touched(root, Place.Root(root, Window), at));

    internal Seq<Seq<Key>> Hit(SKPoint at)
        => toSeq(Touched(at).SelectMany(held => HitAt(held.Layout, held.Place, held.Local).Map(hit => (held.Layout, Hit: hit)).AsEnumerable()).Take(1)).Bind(first =>
            first.Hit.Cons(first.Layout.Path.Inits.Rev().Tail.Choose(path => from held in Placed(path) from local in held.Place.Local(at) from hit in HitAt(held.Layout, held.Place, local) select hit)));

    internal bool Covers(SKPoint at)
        => Touched(at).Any(held => (held.Layout.HasBackground || held.Layout.View.Covers) && held.Place.Clip.Contains(held.Local) && Holds(held.Layout, held.Place, held.Local, 0f));

    internal Option<Nearest> Nearest(Seq<Key> plot, SKPoint at)
        => from layout in Index.Find(plot)
           let data = toHashMap(layout.Preorder.Choose(mark =>
               from figure in mark.View.Traced
               from key in mark.Path.Last
               from place in Places.Find(mark.Path)
               from frame in place.Plot
               from local in place.Local(at)
               from datum in figure.Nearest(frame, local, None)
               select (key, datum)))
           where !data.IsEmpty
           select new Nearest(plot, data);

    private Option<Seq<Key>> HitAt(LayoutNode layout, Place place, SKPoint local) {
        View view = layout.View;
        bool answers = view.Key.IsSome || view.Part.IsSome || view.Lift.IsSome || view.Drop.IsSome || view.Hovers || _anchors.Contains(layout.Path);
        float reach = layout.Style.Metrics[Metric.Reach];
        return place.Clip.Contains(local) && !Inert(layout.Path)
            ? layout.TextNode.Bind(text => text.Typeset.PartAt(local - Place.Absolute(layout.Frame, place.Origin).Location - text.Origin)).Map(head => layout.Path.Add(new Key.Ordinal((uint)head)))
                || Some(layout.Path).Filter(_ => answers && view.Traced.Match(
                    Some: figure => place.Plot.Exists(plot => figure.Hits(plot, local, reach + layout.Style.HalfStroke)),
                    None: () => Holds(layout, place, local, view.Pinned.IsSome || layout.IsHandle ? reach : 0f)))
            : None;
    }

    private bool Holds(LayoutNode layout, Place place, SKPoint local, float reach) {
        SKRect frame = Place.Absolute(layout.Frame, place.Origin);
        return layout.View.Role.IsNone
            ? SKRect.Inflate(frame, reach, reach).Contains(local)
            : Outline.Of(Outlines, layout, SKRect.Create(frame.Size), reach).Exists(outline => outline.Contains(local - frame.Location));
    }

    // --- [PARTS]

    internal Option<PartOwner> PartAt(Seq<Key> path)
        => from owned in (from layout in Index.Find(path) from part in layout.View.Part select (Layout: layout, Part: part))
                      | (from span in path.Last.Bind(static key => Optional(key as Key.Ordinal))
                         from layout in Index.Find(path.Init)
                         from text in layout.TextNode
                         from spanned in text.Written.Spans.At((int)span.Index)
                         from part in spanned.Part
                         select (Layout: layout, Part: part))
           from bounds in Frame(path)
           select new PartOwner(path, owned.Layout, owned.Part, bounds);

    internal Option<PartOwner> EnabledPartAt(Seq<Key> path) => PartAt(path).Filter(static owner => owner.Enabled);

    internal Seq<PartOwner> Owners(Seq<Key> path) => path.Inits.Rev().Choose(EnabledPartAt);

    internal Option<PartOwner> Owner(Seq<Key> path) => Owners(path).Head;

    internal Seq<(PartOwner Owner, Seq<Key> Hit)> Chain(Seq<Seq<Key>> hits) => toSeq(hits.Choose(hit => Owner(hit).Map(owner => (Owner: owner, Hit: hit))).DistinctBy(static held => held.Owner.Path));

    internal Seq<Scroller> Scrollers(Seq<Seq<Key>> hits, Vector2 delta) => hits.Head.Map(static hit => hit.Inits.Rev()).IfNone([]).Choose(ScrollerAt).Filter(scroller => scroller.Scrolls(delta));
}
