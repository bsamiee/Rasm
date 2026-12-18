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
    internal HashMap<Key, PaneFrame> SampledFrames { get; init; }
    internal HashMap<Key, HashSet<Seq<Key>>> Spoken { get; init; }

    internal Seq<(PaneFrame Frame, PaneTree Tree)> Panes { get; }
    internal Seq<OpenedView> Triggers { get; }

    // --- [PANES]

    internal Option<PaneTree> Tree(Seq<Key> path) => path.Head.Bind(_panes.Find).Map(static pane => pane.Tree);

    internal Option<PaneTree> Presented(Key pane) => Sampled.Find(pane) | _panes.Find(pane).Map(static held => held.Tree);

    internal bool Speaks(Seq<Key> path) => path.Head.Bind(Spoken.Find).Exists(paths => paths.Contains(path));

    internal Option<LayoutNode> Node(Seq<Key> path) => Tree(path).Bind(tree => tree.Index.Find(path));

    internal Option<Scroller> ScrollerAt(Seq<Key> path) => Tree(path).Bind(tree => tree.ScrollerAt(path));

    internal Option<PaneFrame> Frame(Key pane) => _panes.Find(pane).Map(static held => held.Frame);

    internal Option<PaneFrame> PresentedFrame(Key pane) => SampledFrames.Find(pane) | Frame(pane);

    internal Option<Key> Region(Seq<Key> path) => path.Head.Bind(_panes.Find).Bind(static held => held.Frame.Region);

    internal bool Inert(Key pane) => !_live.Contains(pane);

    internal Option<SKRect> Staged(Seq<Key> path)
        => from key in path.Head
           from tree in Presented(key)
           from paneFrame in PresentedFrame(key)
           from frame in tree.Frame(path)
           select SKRect.Create(frame.Location + paneFrame.Frame.Location, frame.Size);

    // --- [HITS]

    internal Seq<Seq<Key>> Hit(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Map(tree => Touched(tree, at, (layout, place, local) => HitAt(tree, layout, place, local)
            .Map(hit => (layout.Path, Hit: hit))).Map(first => first.Hit.Cons(first.Path.Inits.Rev().Tail.Choose(path =>
                from placed in tree.At(path)
                from local in placed.Place.Local(at)
                from hit in HitAt(tree, placed.Layout, placed.Place, local)
                select hit))).IfNone([])).IfNone([]);

    internal bool Covers(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Exists(tree => Touched(tree, at, (layout, place, local) =>
            Some(unit).Filter(_ => (layout.HasBackground || layout.View.Covers) && Holds(tree, layout, place, local, 0f))).IsSome);

    internal Option<Nearest> Nearest(Seq<Key> plot, SKPoint at)
        => from tree in plot.Head.Bind(Presented)
           from layout in tree.Index.Find(plot)
           from target in tree.Places.Find(plot)
           from position in target.Local(at).Filter(target.Clip.Contains).Bind(local => target.Plotted(layout)
               .Filter(frame => frame.Box.Contains(local)).Bind(frame => frame.Valued(local)).Filter(Figure.Placeable))
           let data = toHashMap(layout.Preorder.Choose(mark =>
               from figure in mark.View.Inspectable
               from key in mark.View.Key || mark.Path.Last
               from place in tree.Places.Find(mark.Path)
               from frame in place.Plot
               from local in place.Local(at)
               from datum in figure.Nearest(frame, local, None)
               where frame.Plane.Dimensions.ForAll(axis => axis.Axis.Domain.Contains(axis.Along.Of(datum.Value)))
               select (key, datum)))
           select new Nearest(plot, data) { Position = position };

    private static Option<T> Touched<T>(PaneTree tree, SKPoint at, Func<LayoutNode, NodePlace, SKPoint, Option<T>> read) where T : notnull {
        SpatialIndex<PlacedNode> spatial = tree.Spatial;
        if (spatial.Count > 0) {
            Seq<SpatialEntry<PlacedNode>> candidates = spatial.QueryEntries(at);
            for (int i = candidates.Count - 1; i >= 0; i--) {
                PlacedNode placed = candidates[i].Item;
                if (placed.Place.Local(at).Case is not SKPoint local) continue;
                if (!placed.Place.Clip.Contains(local)) continue;
                if (!ClippedAncestorsHold(tree, placed.Layout.Path, at)) continue;
                if (read(placed.Layout, placed.Place, local).Case is T matched) return Some(matched);
            }
            return None;
        }

        return Within(tree.Layout, NodePlace.Root(tree.Layout, tree.Window));

        Option<T> Within(LayoutNode layout, NodePlace place)
            => from local in place.Local(at)
               where layout.Visible && (layout.View.Traced.IsSome || NodePlace.Absolute(layout.Touch, place.Origin).Contains(local))
               let children = layout.ClipsContent && !Holds(tree, layout, place, local, 0f) ? [] : layout.PaintOrder.Rev()
               from found in children.Choose(child => Within(child, place.Within(layout, child, tree.Offsets))).Head
                   || (place.Clip.Contains(local) ? read(layout, place, local) : None)
               select found;
    }

    private static bool ClippedAncestorsHold(PaneTree tree, Seq<Key> path, SKPoint at) {
        foreach (Seq<Key> prefix in path.Inits.Init) {
            if (tree.Index.Find(prefix).Case is not LayoutNode ancestor) continue;
            if (!ancestor.Visible) return false;
            if (!ancestor.ClipsContent) continue;
            if (tree.Places.Find(prefix).Case is not NodePlace place) return false;
            if (place.Local(at).Case is not SKPoint local || !Holds(tree, ancestor, place, local, 0f)) return false;
        }
        return true;
    }

    internal static Option<Seq<Key>> HitAt(PaneTree tree, LayoutNode layout, NodePlace place, SKPoint local) {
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
        => from tree in path.Head.Bind(Presented)
           from owned in (from layout in tree.Index.Find(path) from part in layout.View.Behavior.Part select (Layout: layout, Part: part))
                         | (from key in path.Last
                            from layout in tree.Index.Find(path.Init)
                            from place in key.Place
                            from text in layout.TextNode
                            from spanned in text.Written.Spans.At(place)
                            from part in spanned.Part
                            select (Layout: layout, Part: part))
           from bounds in tree.Frame(path)
           select new PartOwner(path, owned.Layout, owned.Part, bounds);

    internal Option<PartOwner> EnabledPartAt(Seq<Key> path) => PartAt(path).Filter(static owner => owner.Enabled);

    internal Seq<PartOwner> Owners(Seq<Key> path) => path.Inits.Rev().Choose(EnabledPartAt);

    internal Option<PartOwner> Owner(Seq<Key> path) => Owners(path).Head;

    internal Seq<(PartOwner Owner, Seq<Key> Hit)> Chain(Seq<Seq<Key>> hits) => toSeq(hits.Choose(hit => Owner(hit).Map(owner => (Owner: owner, Hit: hit))).DistinctBy(static held => held.Owner.Path));

    internal Seq<Scroller> Scrollers(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane))
            .Bind(tree => Touched(tree, at, static (layout, _, _) => Some(layout.Path)))
            .Map(static path => path.Inits.Rev()).IfNone([]).Choose(ScrollerAt);

    // --- [DROPS]

    internal Seq<(Seq<Key> Target, Drop Drop, Option<Key> Child, Placement Placement)> Drops(Key pane, SKPoint at, Option<Seq<Key>> source)
        => from over in Hit(pane, at).Head.ToSeq()
           from target in over.Inits.Rev()
           where source != Some(target)
           from tree in target.Head.Bind(Presented).ToSeq()
           from layout in tree.Index.Find(target).ToSeq()
           from drop in layout.View.Behavior.Drop.ToSeq()
           let child = over.At(target.Count).Bind(_ => tree.Index.Find(over.Take(target.Count + 1)))
           from frame in (child.Bind(held => tree.Frame(held.Path)) | tree.Frame(target)).ToSeq()
           from placement in layout.View.MainAxis.Match(
               Some: axis => Fraction.Validated((axis.Of(at) - axis.Of(frame.Location)) / axis.Of(frame.Size)).ToOption().Map(along => Placement.At(along, drop.Nests)),
               None: static () => Some(Placement.Inside)).ToSeq()
           select (Target: target, Drop: drop, Child: child.Bind(static held => held.View.Key), Placement: placement);
}
