using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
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
    private readonly HashMap<Seq<Key>, Seq<Seq<Key>>> _readers;
    private readonly HashMap<Seq<Key>, Seq<PlacedLayer>> _anchors;
    private readonly Seq<(SKRect Reach, SKRect Bounds)> _sampling;
    private readonly Lazy<Unit> _swept;

    private Scene(Host host, LayoutPass pass, Slot<OutlineKey, Outline> outlines, LayoutNode root, Seq<LayoutNode> layers, HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, Place> places,
        HashMap<Seq<Key>, Option<SKPoint>> opened, HashSet<Seq<Key>> open, HashMap<Seq<Key>, LayoutNode> fragments) {
        (Host, Shaping, Outlines, Layout, Layers, Open, Index, Places, Fragments, _opened) = (host, pass.Shaping, outlines, root, layers, open, index, places, fragments, opened);
        _swept = new Lazy<Unit>(fun(outlines.Evict));
        Order = (root.Preorder + layers.Bind(static layer => layer.Preorder)).Strict();
        _readers = Order.Choose(static layout => layout.View.Scrolling.Map(scroll => (Key: Scroller.KeyOf(layout, scroll), layout.Path)))
            .Fold(HashMap<Seq<Key>, Seq<Seq<Key>>>(), static (held, scroll) => held.AddOrUpdate(scroll.Key, Some: paths => paths.Add(scroll.Path), None: () => [scroll.Path]));
        Offsets = toHashMap(toSeq(pass.Offsets.AsIterable()).Choose(entry => _readers.Find(entry.Key).IfNone([]).Choose(index.Find).Choose(layout => Scroller.Of(layout, None, pass.Offsets)).Head
            .Map(scroller => (entry.Key, scroller.Held(scroller.Value)))));
        Timed = Order.Filter(static layout => layout.Timed).Strict();
        Expiring = Order.Filter(static layout => layout.View.Expires.IsSome).Strict();
        Pointing = Order.Filter(static layout => layout.View.Points).Rev().Strict();
        Watching = Order.Filter(static layout => layout.View.Watches).Strict();
        Highlighted = Order.Filter(static layout => layout.View.States.Contains(StyleState.Highlighted)).Map(static layout => layout.Path).Strict();
        Triggered = root.Cons(layers).Bind(LayerStack.Declared).Map(layer => index.Find(layer.Path).IfNone(layer)).Choose(PlacedLayer.Of).Filter(static held => held.Layer.Trigger.IsSome).Strict();
        _anchors = Triggered.Fold(HashMap<Seq<Key>, Seq<PlacedLayer>>(), static (held, layer) => layer.Anchor.Map(anchor => held.AddOrUpdate(anchor, Some: layers => layers.Add(layer), None: () => [layer])).IfNone(held));
        Seq<LayoutNode> modal = toSeq(layers.Rev().SkipWhile(static layer => !layer.View.SwitchPartially(@default: static _ => false, layer: static layer => layer.Modal))).Strict();
        Inert = modal.IsEmpty ? [] : toHashSet(root.Cons(modal.Tail).Bind(static layout => layout.Preorder).Map(static held => held.Path));
        Hosted = Order.Filter(static layout => layout.View.NativeSlot.IsSome || layout.Glass.IsSome)
            .Choose(layout => Places.Find(layout.Path).Map(place => new PlacedNode(layout, place))).Fold(Seq<Hosted>(), (hosted, placed) => hosted + Hosting(hosted, placed))
            + layers.Choose(layer => LayerStack.Popup(layer, SKRect.Create(root.Frame.Size)));
        Backdrops = Elected(Hosted, static hosted => hosted.MapPartially(@default: false, backdrop: true));
        Popups = Elected(Hosted, static hosted => hosted.MapPartially(@default: false, popup: true));
        _sampling = Order.Choose(layout =>
            from glass in layout.Glass
            where !Backdrops.Contains(layout.Path)
            from bounds in Bounds(layout.Path)
            let reach = Filter.Outset(glass.Backdrop) + glass.Refraction.IfNone(0f)
            select (SKRect.Inflate(bounds, reach, reach), bounds)).Strict();
        (RgbConfiguration gamut, RgbConfiguration standard) = (host.Theme.Configuration.Rgb, RgbConfiguration.StandardRgb);
        Extended = (float)host.Headroom > 1f
            || (gamut.ChromaticityR, gamut.ChromaticityG, gamut.ChromaticityB) != (standard.ChromaticityR, standard.ChromaticityG, standard.ChromaticityB)
            || Order.Exists(static layout => layout.View.SwitchPartially(@default: static _ => false, image: static image => image.Source.Info is { ColorType: SKColorType.RgbaF16 or SKColorType.RgbaF32 } or { ColorSpace.IsSrgb: false }));
    }

    private Host Host { get; }
    internal Shaping Shaping { get; }
    internal Slot<OutlineKey, Outline> Outlines { get; }
    internal LayoutNode Layout { get; }
    internal Seq<LayoutNode> Layers { get; }
    internal HashSet<Seq<Key>> Open { get; }
    internal HashMap<Seq<Key>, LayoutNode> Index { get; }
    internal HashMap<Seq<Key>, Place> Places { get; }
    internal HashMap<Seq<Key>, LayoutNode> Fragments { get; private init; }
    private HashMap<Seq<Key>, float> Offsets { get; }
    internal Seq<LayoutNode> Order { get; }
    internal Seq<LayoutNode> Timed { get; }
    internal Seq<LayoutNode> Expiring { get; }
    internal Seq<LayoutNode> Pointing { get; }
    internal Seq<LayoutNode> Watching { get; }
    internal Seq<Seq<Key>> Highlighted { get; }
    internal Seq<PlacedLayer> Triggered { get; }
    internal HashSet<Seq<Key>> Inert { get; }
    internal Seq<Hosted> Hosted { get; }
    internal HashSet<Seq<Key>> Backdrops { get; }
    internal HashSet<Seq<Key>> Popups { get; }
    internal bool Extended { get; }

    public bool Equals([NotNullWhen(true)] Scene? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [TRANSITIONS]

    internal static Fin<Scene> Of(Cascade root, View view, Host host, Shaping shaping) {
        LayoutPass pass = new([], [], shaping, host.Culture);
        return Layouts.Unique(Layouts.Arrange(pass, root, view, host.Size), []).Map(main => Laid(host, pass, new Slot<OutlineKey, Outline>(static value => value.Dispose()), main, [], None).Scene);
    }

    internal Fin<SceneChange> Reconcile(View root) {
        LayoutPass pass = Pass(Index, Offsets, Host.Culture);
        return Layouts.Unique(Layouts.Arrange(pass, Layout.Cascade, root, Host.Size), Index).Map(main => Laid(Host, pass, Outlines, main, _opened, Some(this)));
    }

    internal SceneChange Resize(Host host) => Arranged(Layout.Cascade, host, Offsets, host.Culture.Equals(Host.Culture) ? Index : [], _opened);

    internal SceneChange Restyle(Host host, StyleSheet sheet) => Arranged(Cascade.Root(host.Theme, sheet, host.Root), host, Offsets, [], _opened);

    internal SceneChange Opened(HashMap<Seq<Key>, Option<SKPoint>> next) => next == _opened ? Unchanged : Arranged(Layout.Cascade, Host, Offsets, Index, next);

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
        => Order.Choose(layout => layout.Lead.Filter(lead => prior.Bind(held => held.Index.Find(layout.Path)).Bind(static held => held.Lead) != Some(lead)))
            .Fold(Unchanged, static (held, lead) => {
                SceneChange shown = held.Scene.Reveal(lead);
                return shown with { Damage = held.Damage + shown.Damage };
            });

    internal SceneChange Fragment(Seq<Key> plot, Option<View> overlay) {
        Option<LayoutNode> was = Fragments.Find(plot);
        Option<LayoutNode> now = from node in overlay from layout in Index.Find(plot) select Fragmented(Pass(Index, Offsets, Host.Culture), layout, node, was);
        return new SceneChange(this with { Fragments = now.Match(Some: laid => Fragments.AddOrUpdate(plot, laid), None: () => Fragments.Remove(plot)) },
            was.Bind(held => Reached(Index, Places, Offsets, plot, held)).ToSeq() + now.Bind(laid => Reached(Index, Places, Offsets, plot, laid)).ToSeq());
    }

    private LayoutPass Pass(HashMap<Seq<Key>, LayoutNode> prior, HashMap<Seq<Key>, float> offsets, CultureInfo culture) => new(prior, offsets, Shaping, culture);

    private SceneChange Arranged(Cascade root, Host host, HashMap<Seq<Key>, float> offsets, HashMap<Seq<Key>, LayoutNode> prior, HashMap<Seq<Key>, Option<SKPoint>> next) {
        LayoutPass pass = Pass(prior, offsets, host.Culture);
        return Laid(host, pass, Outlines, Layouts.Arrange(pass, root, Layout.View, host.Size), next, Some(this));
    }

    private SceneChange Offset(HashMap<Seq<Key>, float> offsets, Seq<Seq<Key>> stored)
        => Arranged(Layout.Cascade, Host, offsets, Index.RemoveRange(stored.Bind(key => _readers.Find(key).IfNone([])).Bind(static held => held.Inits)), _opened);

    private static SceneChange Laid(Host host, LayoutPass pass, Slot<OutlineKey, Outline> outlines, LayoutNode main, HashMap<Seq<Key>, Option<SKPoint>> opened, Option<Scene> prior) {
        SKRect window = SKRect.Create(main.Frame.Size);
        SKRect was = prior.Map(static held => SKRect.Create(held.Layout.Frame.Size)).IfNone(window);
        WalkState walked = Matched(prior.Map(static held => held.Layout).ToSeq(), [main], layout => Place.Root(layout, was), layout => Place.Root(layout, window),
            new WalkState(prior.Map(static held => held.Offsets).IfNone(pass.Offsets), pass.Offsets, prior.Exists(held => !held.Layout.Cascade.Theme.Equals(main.Cascade.Theme)),
                prior.Map(static held => held.Index).IfNone([]), prior.Map(static held => held.Places).IfNone([]), []));
        Seq<LayoutNode> layers = LayerStack.Stacked(pass, LayerStack.Declared(main), opened, window, ([], walked.Index, walked.Places)).Laid;
        WalkState stacked = Matched(prior.Map(static held => held.Layers).IfNone([]), layers, layer => Place.Root(layer, was), layer => Place.Root(layer, window), walked);
        Seq<(Seq<Key> Plot, Option<SKRect> Was, LayoutNode Laid)> fragments = prior.Map(held => toSeq(held.Fragments.AsIterable()).Choose(entry =>
            stacked.Index.Find(entry.Key).Map(plot => (entry.Key, Reached(held.Index, held.Places, held.Offsets, entry.Key, entry.Value), Fragmented(pass, plot, entry.Value.View, Some(entry.Value)))))).IfNone([]);
        HashSet<Seq<Key>> open = toHashSet(layers.Map(static layer => layer.Path));
        HashMap<Seq<Key>, LayoutNode> index = stacked.Index.RemoveRange(prior.ToSeq().Bind(static held => held.Layout.Cons(held.Layers)).Bind(LayerStack.Declared).Map(static layer => layer.Path).Filter(path => !open.Contains(path)))
            .AddOrUpdateRange(main.Cons(layers).Bind(LayerStack.Declared).Filter(layer => !open.Contains(layer.Path)).Map(static layer => (layer.Path, layer)));
        Scene scene = new(host, pass, outlines, main, layers, index, stacked.Places, opened, open, toHashMap(fragments.Map(static held => (held.Plot, held.Laid))));
        return new SceneChange(scene, stacked.Damage + fragments.Bind(held => Reached(stacked.Index, stacked.Places, scene.Offsets, held.Plot, held.Laid) switch {
            var now when now == held.Was => Seq<SKRect>(),
            var now => held.Was.ToSeq() + now.ToSeq(),
        }));
    }

    private static LayoutNode Fragmented(LayoutPass pass, LayoutNode plot, View overlay, Option<LayoutNode> held)
        => Layouts.Framed(pass, Layouts.Built(pass, plot.Inner, plot.Path.Add(s_overlaid), overlay, held), SKRect.Create(plot.Frame.Size)).Within(None);

    // --- [DAMAGE]

    private sealed record WalkState(HashMap<Seq<Key>, float> Was, HashMap<Seq<Key>, float> Now, bool Restyled, HashMap<Seq<Key>, LayoutNode> Index, HashMap<Seq<Key>, Place> Places, Seq<SKRect> Damage);

    internal Seq<SKRect> Sampled(Seq<SKRect> damage) => damage + _sampling.Filter(glass => damage.Exists(rect => rect.IntersectsWith(glass.Reach))).Map(static glass => glass.Bounds);

    private static WalkState Walk(LayoutNode before, LayoutNode after, Place was, Place now, WalkState state) {
        bool same = ReferenceEquals(before, after);
        bool moved = state.Restyled || was != now || before.View.Plotted != after.View.Plotted || before.View.Opacity != after.View.Opacity;
        return (same, moved) switch {
            (true, false) => state,
            (_, true) => Added(after, now, Removed(before, was, state)),
            (false, false) => Matched(before.Children, after.Children, child => was.Within(before, child, state.Was), child => now.Within(after, child, state.Now),
                state with {
                    Index = state.Index.AddOrUpdate(after.Path, after),
                    Damage = before.Frame != after.Frame || before.Corners != after.Corners || !before.Style.Equals(after.Style) || (before.Children.IsEmpty && after.Children.IsEmpty && !before.View.Equals(after.View))
                        ? state.Damage.Add(Painted(before, was)).Add(Painted(after, now)) : state.Damage,
                }),
        };
    }

    private static WalkState Matched(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, Place> was, Func<LayoutNode, Place> now, WalkState state) {
        Seq<(LayoutNode First, LayoutNode Second)> paired = before.Zip(after).Strict();
        return before.Count == after.Count && paired.ForAll(static pair => ReferenceEquals(pair.First, pair.Second) || pair.First.Path == pair.Second.Path)
            ? paired.Fold(state, (held, pair) => Walk(pair.First, pair.Second, was(pair.First), now(pair.Second), held))
            : Keyed(before, after, was, now, state);
    }

    private static WalkState Keyed(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, Place> was, Func<LayoutNode, Place> now, WalkState state) {
        HashMap<Seq<Key>, LayoutNode> prior = toHashMap(before.Map(static held => (held.Path, held)));
        HashSet<Seq<Key>> kept = toHashSet(after.Map(static held => held.Path));
        WalkState walked = after.Fold(state, (held, laid) => prior.Find(laid.Path).Match(
            Some: matched => Walk(matched, laid, was(matched), now(laid), held),
            None: () => Added(laid, now(laid), held)));
        return before.Filter(held => !kept.Contains(held.Path)).Fold(walked, (held, gone) => Removed(gone, was(gone), held));
    }

    private static WalkState Added(LayoutNode layout, Place place, WalkState state)
        => state with { Index = state.Index.AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held))), Places = Place.Placing(layout, place, state.Now, state.Places), Damage = state.Damage.Concat(Extents(layout, place)) };

    private static WalkState Removed(LayoutNode layout, Place place, WalkState state) {
        Seq<Seq<Key>> paths = layout.Preorder.Map(static held => held.Path);
        return state with { Index = state.Index.RemoveRange(paths), Places = state.Places.RemoveRange(paths), Damage = state.Damage.Concat(Extents(layout, place)) };
    }

    private static Seq<SKRect> Extents(LayoutNode layout, Place place)
        => Some(SKRect.Intersect(Place.Absolute(layout.SubtreeBounds, place.Origin), place.Clip)).Filter(static reach => !reach.IsEmpty).Map(place.Transform.MapRect).ToSeq();

    private static SKRect Painted(LayoutNode layout, Place place) => place.Transform.MapRect(SKRect.Intersect(Place.Absolute(layout.Painted, place.Origin), place.Clip));

    private static Option<SKRect> Reached(HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, Place> places, HashMap<Seq<Key>, float> offsets, Seq<Key> plot, LayoutNode fragment)
        => from layout in index.Find(plot)
           from place in places.Find(plot)
           from reach in Extents(fragment, place.Within(layout, fragment, offsets)).Head
           select reach;

    // --- [QUERIES]

    internal Option<SKRect> Frame(Seq<Key> path) => Placed(path).Map(static held => held.Place.Transform.MapRect(held.Frame));

    internal Option<SKRect> Bounds(Seq<Key> path) => Placed(path).Map(static held => Painted(held.Layout, held.Place));

    internal Option<SKRect> Visible(Seq<Key> path) => Placed(path).Map(static held => held.Place.Transform.MapRect(SKRect.Intersect(held.Frame, held.Place.Clip))).Filter(static shown => !shown.IsEmpty);

    internal SKSize Preferred(SKSize offered) => Layouts.Preferred(Pass([], Offsets, Host.Culture), Layout, offered);

    internal Seq<PlacedLayer> Anchoring(Seq<Key> path) => _anchors.Find(path).IfNone([]);

    internal Option<PlacedNode> FocusRing(Seq<Key> path)
        => Placed(path).Map(static held => held with { Style = held.Layout.Styled(StyleRole.FocusRing) });

    internal Option<Scroller> ScrollerAt(Seq<Key> path)
        => Index.Find(path).Bind(layout => layout.IsHandle
            ? Index.Find(path.Init).Bind(owner => Scroller.Of(owner, Some(layout), Offsets))
            : Scroller.Of(layout, None, Offsets));

    internal SKPoint Shift(LayoutNode parent, LayoutNode child)
        => parent.View.Scrolling.IsNone && child.View.Sticks.IsNone ? SKPoint.Empty : Places.Find(parent.Path).Map(place => place.Within(parent, child, Offsets).Origin - Place.Absolute(parent.Frame, place.Origin).Location).IfNone(() => Place.Scrolled(parent, child, Offsets));

    private Option<PlacedNode> Placed(Seq<Key> path)
        => (from layout in Index.Find(path) from place in Places.Find(path) select new PlacedNode(layout, place)) switch {
            { IsSome: true } placed => placed,
            _ => from key in path.Last
                 from span in Optional(key as Key.Ordinal)
                 from held in Placed(path.Init)
                 from text in held.Layout.TextNode
                 from runs in text.Typeset.Parts.Find((int)span.Index)
                 let lines = runs.Map(static run => run.Bounds)
                 from laid in lines.Head.Map(first => lines.Tail.Fold(first, SKRect.Union))
                 select held with { Frame = SKRect.Create(held.Frame.Location + text.Origin + laid.Location, laid.Size) },
        };

    private Seq<Hosted> Hosting(Seq<Hosted> earlier, PlacedNode held)
        => held.Layout.View.NativeSlot.Match(
            Some: entry => [new Hosted.Slot(entry) { Path = held.Layout.Path, Frame = held.Frame, Clip = held.Place.Clip }],
            None: () => (from glass in held.Layout.Glass.Filter(_ => held.Layout.Corners.Uniform.IsSome)
                         where Host.Blending.Native(earlier.Exists(prior => prior.MapPartially(@default: false, slot: true) && prior.Frame.IntersectsWith(held.Frame)))
                         select (Hosted)new Hosted.Backdrop(held.Layout.Corners, glass.Clear,
                             toSeq(held.Layout.Style.Fills.SkipWhile(static fill => fill is not Material.Glass)).Tail.Choose(static fill => fill.BaseColor).Head.Bind(tint => held.Layout.Cascade.Theme.Color(tint, held.Layout.Style))) {
                             Spacing = Index.Find(held.Layout.Path.Init).Map(static parent => parent.Style.Metrics[Metric.Gap]).IfNone(0f),
                             Path = held.Layout.Path, Frame = held.Frame, Clip = held.Place.Clip,
                         }).ToSeq());

    private static HashSet<Seq<Key>> Elected(Seq<Hosted> hosted, Func<Hosted, bool> elects) => toHashSet(hosted.Filter(elects).Map(static held => held.Path));

    // --- [HITS]

    private System.Collections.Generic.IEnumerable<(LayoutNode Layout, Place Place, SKPoint Local)> Touched(LayoutNode layout, SKPoint at)
        => (from place in Places.Find(layout.Path)
            from local in place.Local(at)
            where layout.View.Traced.IsSome || Place.Absolute(layout.Touch, place.Origin).Contains(local)
            select layout.Children.Rev().AsEnumerable().SelectMany(child => Touched(child, at)).Append((Layout: layout, Place: place, Local: local))).IfNone([]);

    private System.Collections.Generic.IEnumerable<(LayoutNode Layout, Place Place, SKPoint Local)> Touched(SKPoint at) => Layout.Cons(Layers).Rev().AsEnumerable().SelectMany(root => Touched(root, at));

    internal Seq<Seq<Key>> Hit(SKPoint at)
        => toSeq(Touched(at).SelectMany(held => HitAt(held.Layout, held.Place, held.Local).Map(hit => (held.Layout, Hit: hit)).AsEnumerable()).Take(1)).Bind(first =>
            first.Hit.Cons(first.Layout.Path.Inits.Rev().Tail.Choose(path => from layout in Index.Find(path) from place in Places.Find(path) from local in place.Local(at) from hit in HitAt(layout, place, local) select hit)));

    internal bool Covers(SKPoint at)
        => Touched(at).Any(held => (held.Layout.HasBackground || held.Layout.View.Paints) && held.Place.Clip.Contains(held.Local) && Holds(held.Layout, held.Place, held.Local, 0f));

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
        bool answers = view.Key.IsSome || view.Part.IsSome || view.Lift.IsSome || view.Drop.IsSome || view.Hovers || _anchors.ContainsKey(layout.Path);
        float reach = layout.Style.Metrics[Metric.Reach];
        return place.Clip.Contains(local) && !Inert.Contains(layout.Path)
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
                      | (from key in path.Last
                         from span in Optional(key as Key.Ordinal)
                         from layout in Index.Find(path.Init)
                         from text in layout.TextNode
                         from spanned in text.Typeset.Text.Spans.At((int)span.Index)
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
