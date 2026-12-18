using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PartOwner(Seq<Key> Path, LayoutNode Layout, Part Part, SKRect Bounds) {
    internal bool Enabled => !Layout.Style.Phase.Has(StyleState.Disabled);
}

internal sealed record HitMap {

    // --- [STATE]

    private readonly HashMap<Key, (PaneFrame Frame, PaneTree Tree)> _panes;
    private readonly HashSet<Key> _live;

    internal HitMap(Seq<(PaneFrame Frame, PaneTree Tree)> panes) {
        Panes = panes.Strict();
        _panes = toHashMap(Panes.Map(static pane => (pane.Tree.Pane, pane)));
        _live = toHashSet(toSeq(Panes.TakeUntil(static pane => pane.Tree.Tier == Tier.Modal)).Map(static pane => pane.Tree.Pane));
        Triggers = Openings.Triggered(this);
    }

    internal HashMap<Key, PaneTree> Sampled { get; init; }

    internal Seq<(PaneFrame Frame, PaneTree Tree)> Panes { get; }
    internal Seq<OpenedView> Triggers { get; }

    // --- [PANES]

    internal Option<PaneTree> Tree(Seq<Key> path) => path.Head.Bind(_panes.Find).Map(static pane => pane.Tree);

    private Option<PaneTree> Presented(Key pane) => Sampled.Find(pane) | _panes.Find(pane).Map(static held => held.Tree);

    internal Option<LayoutNode> Node(Seq<Key> path) => Tree(path).Bind(tree => tree.Index.Find(path));

    internal Option<Scroller> ScrollerAt(Seq<Key> path) => Tree(path).Bind(tree => tree.ScrollerAt(path));

    internal Option<PaneFrame> Frame(Key pane) => _panes.Find(pane).Map(static held => held.Frame);

    internal Option<Key> Region(Seq<Key> path) => path.Head.Bind(_panes.Find).Bind(static held => held.Frame.Region);

    internal bool Inert(Key pane) => !_live.Contains(pane);

    internal Option<SKRect> Staged(Seq<Key> path)
        => from pane in path.Head.Bind(_panes.Find)
           from frame in pane.Tree.Frame(path)
           select SKRect.Create(frame.Location + pane.Frame.Frame.Location, frame.Size);

    // --- [HITS]

    internal Seq<Seq<Key>> Hit(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Map(tree => toSeq(Touched(tree, at)
            .SelectMany(touched => HitAt(tree, touched.Layout, touched.Place, touched.Local).Map(hit => (touched.Layout, Hit: hit)).AsEnumerable()).Take(1))
            .Bind(first => first.Hit.Cons(first.Layout.Path.Inits.Rev().Tail.Choose(path =>
                from placed in tree.At(path)
                from local in placed.Place.Local(at)
                from hit in HitAt(tree, placed.Layout, placed.Place, local)
                select hit)))).IfNone([]);

    internal bool Covers(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Exists(tree => Touched(tree, at).Any(touched =>
            (touched.Layout.HasBackground || touched.Layout.View.Covers) && touched.Place.Clip.Contains(touched.Local)
                && Holds(tree, touched.Layout, touched.Place, touched.Local, 0f)));

    internal Option<Nearest> Nearest(Seq<Key> plot, SKPoint at)
        => from tree in Tree(plot)
           from layout in tree.Index.Find(plot)
           let data = toHashMap(layout.Preorder.Choose(mark =>
               from figure in mark.View.Traced
               from key in mark.Path.Last
               from place in tree.Places.Find(mark.Path)
               from frame in place.Plot
               from local in place.Local(at)
               from datum in figure.Nearest(frame, local, None)
               select (key, datum)))
           where !data.IsEmpty
           select new Nearest(plot, data);

    private static System.Collections.Generic.IEnumerable<(LayoutNode Layout, NodePlace Place, SKPoint Local)> Touched(PaneTree tree,
        LayoutNode layout, NodePlace place, SKPoint at)
        => (from local in place.Local(at)
            where layout.View.Traced.IsSome || NodePlace.Absolute(layout.Touch, place.Origin).Contains(local)
            let children = layout.View.Style.Role.IsSome && layout.Style.Cascaded.Clips.IfNone(false) && !Holds(tree, layout, place, local, 0f)
                ? Seq<LayoutNode>() : layout.PaintOrder.Rev()
            select children.AsEnumerable().SelectMany(child => Touched(tree, child, place.Within(layout, child, tree.Offsets), at))
                .Append((Layout: layout, Place: place, Local: local))).IfNone([]);

    private static System.Collections.Generic.IEnumerable<(LayoutNode Layout, NodePlace Place, SKPoint Local)> Touched(PaneTree tree, SKPoint at)
        => Touched(tree, tree.Layout, NodePlace.Root(tree.Layout, tree.Window), at);

    private static Option<Seq<Key>> HitAt(PaneTree tree, LayoutNode layout, NodePlace place, SKPoint local) {
        View view = layout.View;
        bool answers = view.Key.IsSome || view.Behavior != Behavior.None || view.Hovers || view is View.Opening;
        bool pinned = tree.Index.Find(layout.Path.Init).Exists(static parent => parent.View is View.Plotted);
        float reach = layout.Style[StyleLength.Reach];
        return place.Clip.Contains(local) switch {
            true => layout.TextNode.Bind(text => text.Typeset.PartAt(local - NodePlace.Absolute(layout.Frame, place.Origin).Location - text.Origin))
                .Map(head => layout.Path.Add(new Key.Position((uint)head)))
                || Some(layout.Path).Filter(_ => answers && view.Traced.Match(
                    Some: figure => place.Plot.Exists(plot => figure.Hits(plot, local, reach + layout.Style.HalfStroke)),
                    None: () => Holds(tree, layout, place, local, pinned || layout.IsHandle ? reach : 0f))),
            false => None,
        };
    }

    private static bool Holds(PaneTree tree, LayoutNode layout, NodePlace place, SKPoint local, float reach) {
        SKRect frame = NodePlace.Absolute(layout.Frame, place.Origin);
        return layout.View.Style.Role.Match(
            Some: _ => Outline.Of(tree.Outlines, layout, SKRect.Create(frame.Size), reach).Exists(outline => outline.Contains(local - frame.Location)),
            None: () => SKRect.Inflate(frame, reach, reach).Contains(local));
    }

    // --- [PARTS]

    internal Option<PartOwner> PartAt(Seq<Key> path)
        => from tree in Tree(path)
           from owned in (from layout in tree.Index.Find(path) from part in layout.View.Behavior.Part select (Layout: layout, Part: part))
                         | (from key in path.Last
                            from layout in tree.Index.Find(path.Init)
                            from place in key.Place
                            from text in layout.TextNode
                            from spanned in text.Written.Spans.At(place)
                            from part in spanned.Part
                            select (Layout: layout, Part: part))
           from bounds in (Sampled.Find(tree.Pane).Bind(shown => shown.Frame(path)) | tree.Frame(path))
           select new PartOwner(path, owned.Layout, owned.Part, bounds);

    internal Option<PartOwner> EnabledPartAt(Seq<Key> path) => PartAt(path).Filter(static owner => owner.Enabled);

    internal Seq<PartOwner> Owners(Seq<Key> path) => path.Inits.Rev().Choose(EnabledPartAt);

    internal Option<PartOwner> Owner(Seq<Key> path) => Owners(path).Head;

    internal Seq<(PartOwner Owner, Seq<Key> Hit)> Chain(Seq<Seq<Key>> hits) => toSeq(hits.Choose(hit => Owner(hit).Map(owner => (Owner: owner, Hit: hit))).DistinctBy(static held => held.Owner.Path));

    internal Seq<Scroller> Scrollers(Key pane, SKPoint at)
        => _panes.Find(pane).Filter(_ => !Inert(pane))
            .Bind(held => toSeq(Touched(held.Tree, at).Where(static touched => touched.Place.Clip.Contains(touched.Local)).Take(1)).Head)
            .Map(static touched => touched.Layout.Path.Inits.Rev()).IfNone([]).Choose(ScrollerAt);

    // --- [DROPS]

    internal Seq<(Seq<Key> Target, Drop Drop, Option<Key> Child, Placement Placement)> Drops(Key pane, SKPoint at, Option<Seq<Key>> source)
        => from over in Hit(pane, at).Head.ToSeq()
           from target in over.Inits.Rev()
           where source != Some(target)
           from tree in Tree(target).ToSeq()
           from layout in tree.Index.Find(target).ToSeq()
           from drop in layout.View.Behavior.Drop.ToSeq()
           let child = over.At(target.Count).Bind(_ => tree.Index.Find(over.Take(target.Count + 1)))
           from frame in (child.Bind(held => tree.Frame(held.Path)) | tree.Frame(target)).ToSeq()
           from placement in layout.View.MainAxis.Match(
               Some: axis => Fraction.Validated((axis.Of(at) - axis.Of(frame.Location)) / axis.Of(frame.Size)).ToOption().Map(along => Placement.At(along, drop.Nests)),
               None: static () => Some(Placement.Inside)).ToSeq()
           select (Target: target, Drop: drop, Child: child.Bind(static held => held.View.Key), Placement: placement);
}
