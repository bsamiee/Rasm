using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record InteractionOwner(Seq<Key> Path, LayoutNode Layout, Interaction Interaction, SKRect Bounds) {
    internal bool Enabled => Layout.Enabled;

    internal bool Edits => Interaction is Interaction.Drag { Arranges: false } or Interaction.Press { Repeats.IsSome: true };
}

internal sealed record HitMap {
    private readonly HashMap<Key, (PaneFrame Frame, PaneTree Tree)> _panes;
    private readonly HashSet<Key> _live;

    internal HashMap<Key, PaneTree> Sampled { get; init; }
    internal HashMap<Key, PaneFrame> SampledFrames { get; init; }
    internal HashMap<Key, AccessibilityTree> Spoken { get; init; }

    internal Seq<(PaneFrame Frame, PaneTree Tree)> Panes { get; }
    internal Seq<OpenedView> Triggers { get; }

    internal HitMap(Seq<(PaneFrame Frame, PaneTree Tree)> panes) {
        Panes = panes.Strict();
        _panes = toHashMap(Panes.Map(static pane => (pane.Tree.Pane, pane)));
        _live = toHashSet(toSeq(Panes.TakeUntil(static pane => pane.Tree.Tier == Tier.Modal)).Map(static pane => pane.Tree.Pane));
        Triggers = Openings.Triggered(this);
    }

    // --- [PANES]

    internal Option<PaneTree> Tree(Seq<Key> path) => path.Head.Bind(_panes.Find).Map(static pane => pane.Tree);

    internal Option<PaneTree> Presented(Key pane) => Sampled.Find(pane) | _panes.Find(pane).Map(static held => held.Tree);

    internal bool Speaks(Seq<Key> path) => path.Head.Bind(Spoken.Find).Exists(tree => tree.Contains(path));

    internal Option<LayoutNode> Node(Seq<Key> path) => path.Head.Bind(Presented).Bind(tree => tree.Index.Find(path));

    internal Option<Scroller> ScrollerAt(Seq<Key> path) => Tree(path).Bind(tree => tree.ScrollerAt(path));

    internal Option<PaneFrame> Frame(Key pane) => _panes.Find(pane).Map(static held => held.Frame);

    internal Option<PaneFrame> PresentedFrame(Key pane) => SampledFrames.Find(pane) | Frame(pane);

    internal Option<Key> Region(Seq<Key> path) => path.Head.Bind(_panes.Find).Bind(static held => held.Frame.Region);

    internal bool Inert(Key pane) => !_live.Contains(pane);

    internal bool SameGeometry(HitMap other)
        => Panes == other.Panes && Sampled == other.Sampled && SampledFrames == other.SampledFrames;

    internal Option<SKRect> Staged(Seq<Key> path)
        => from key in path.Head
           from tree in Presented(key)
           from paneFrame in PresentedFrame(key)
           from frame in tree.Frame(path)
           select SKRect.Create(frame.Location + paneFrame.Frame.Location, frame.Size);

    // --- [HITS]

    internal Seq<Seq<Key>> Hit(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Map(tree => Touched(tree, at, (placed, local) => HitAt(tree, placed.Layout, placed.Place, local)
            .Map(hit => (placed.Layout.Path, Hit: hit))).Map(first => first.Hit.Cons(first.Path.Inits.Rev().Tail.Choose(path =>
                from placed in tree.At(path)
                from local in placed.Place.Local(at)
                from hit in HitAt(tree, placed.Layout, placed.Place, local)
                select hit))).IfNone([])).IfNone([]);

    internal bool Covers(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane)).Exists(tree => Touched(tree, at, (placed, local) =>
            Some(unit).Filter(_ => (placed.Layout.HasBackground || placed.Layout.View.Covers) && Holds(tree, placed.Layout, placed.Place, local, 0f))).IsSome);

    internal Option<Nearest> Nearest(Seq<Key> plot, SKPoint at)
        => from tree in plot.Head.Bind(Presented)
           from layout in tree.Index.Find(plot)
           from target in tree.Places.Find(plot)
           where Unclipped(tree, plot, at)
           from position in target.Local(at).Filter(target.Clip.Contains).Bind(local => target.Plotted(layout)
               .Filter(frame => frame.Box.Contains(local)).Bind(frame => frame.Valued(local)).Filter(Figure.Placeable))
           let data = toHashMap(toSeq(layout.Preorder.Choose(mark =>
               from figure in mark.View.Inspectable
               from key in mark.View.Key || Some<Key>(new Key.Path(mark.Path))
               from place in tree.Places.Find(mark.Path)
               from frame in place.Plot
               from local in place.Local(at).Filter(place.Clip.Contains)
               let clips = ClippingAncestors(tree, mark.Path).Strict()
               where Unclipped(tree, clips, at, inclusive: false)
               let reach = mark.Style.Resolved(LengthProperty.Reach).IfNone(float.PositiveInfinity)
               from datum in figure.Nearest(frame, local, reach: reach, clip: Some<Func<SKPoint, bool>>(point =>
                   place.Clip.IntersectsWithInclusive(SKRect.Create(point, SKSize.Empty))
                   && place.Transform.MapPoint(point) is var displayed && Figure.Placeable(displayed)
                   && Unclipped(tree, clips, displayed, inclusive: true)))
               let shown = place.Transform.MapPoint(frame.Point(datum.Value))
               where Figure.Placeable(shown)
               select (Key: key, Datum: datum, Apart: SKPoint.Distance(shown, at)))
               .OrderBy(static found => found.Apart).DistinctBy(static found => found.Key)).Map(static found => (found.Key, found.Datum)))
           select new Nearest(plot, data) { Position = position };

    private static Option<T> Touched<T>(PaneTree tree, SKPoint at, Func<PlacedNode, SKPoint, Option<T>> read) where T : notnull {
        return tree.Spatial.Count is 0 ? tree.Places.At(tree.Layout.Path).Bind(Within)
            : tree.Spatial.Query(at).Rev().Filter(placed => Unclipped(tree, placed.Layout.Path, at))
                .Choose(placed => placed.Place.Local(at).Bind(local => Read(placed, local))).Head;

        Option<T> Within(PlacedNode placed)
            => from local in placed.Place.Local(at)
               where placed.Layout.Visible && (placed.Layout.View.Traced.IsSome || NodePlace.Absolute(placed.Layout.Touch, placed.Place.Origin).Contains(local))
               let front = placed.Layout.ClipsContent && !Holds(tree, placed.Layout, placed.Place, local, 0f) ? [] : placed.Layout.PaintOrder.Rev()
               from found in front.Choose(child => Within(placed.Within(child, tree.Offsets))).Head || Read(placed, local)
               select found;

        Option<T> Read(PlacedNode placed, SKPoint local) => placed.Place.Clip.Contains(local) ? read(placed, local) : None;
    }

    internal static bool Unclipped(PaneTree tree, Seq<Key> path, SKPoint at)
        => Unclipped(tree, ClippingAncestors(tree, path), at, inclusive: false);

    private static bool Unclipped(PaneTree tree, Seq<PlacedNode> ancestors, SKPoint at, bool inclusive)
        => ancestors.ForAll(ancestor => ancestor.Place.Local(at).Exists(local => Holds(tree, ancestor.Layout, ancestor.Place, local, 0f, inclusive)));

    private static Seq<PlacedNode> ClippingAncestors(PaneTree tree, Seq<Key> path)
        => path.Inits.Init.Choose(tree.Places.At).Filter(static ancestor => ancestor.Layout.ClipsContent);

    internal static Option<Seq<Key>> HitAt(PaneTree tree, LayoutNode layout, NodePlace place, SKPoint local) {
        View view = layout.View;
        bool answers = view.Key.IsSome || view.Behavior != Behavior.None || view.Hovers || view is View.Opening;
        bool pinned = tree.Index.Find(layout.Path.Init).Exists(static parent => parent.View is View.Plotted);
        float reach = layout.Style[LengthProperty.Reach];
        return place.Clip.Contains(local) switch {
            true => layout.TextNode.Bind(text => text.Typeset.GroupAt(local - NodePlace.Absolute(layout.Frame, place.Origin).Location - text.Origin))
                .Map(head => layout.Path.Add(new Key.Position((uint)head)))
                || Some(layout.Path).Filter(_ => answers && view.Traced.Match(
                    Some: figure => place.Plot.Exists(plot => figure.Hits(plot, local, reach, halfStroke: layout.Style.HalfStroke, icon: layout.Style[LengthProperty.Icon])),
                    None: () => Holds(tree, layout, place, local, pinned || layout.IsHandle ? reach : 0f))),
            false => None,
        };
    }

    private static bool Holds(PaneTree tree, LayoutNode layout, NodePlace place, SKPoint local, float reach, bool inclusive = false) {
        SKRect frame = NodePlace.Absolute(layout.Frame, place.Origin);
        return layout.View.Style.Role.Match(
            Some: _ => Outline.Covers(tree.Outlines, layout, SKRect.Create(frame.Size), reach, local - frame.Location),
            None: () => inclusive ? SKRect.Inflate(frame, reach, reach).IntersectsWithInclusive(SKRect.Create(local, SKSize.Empty))
                : SKRect.Inflate(frame, reach, reach).Contains(local));
    }

    // --- [TARGETS]

    internal Option<InteractionOwner> InteractionAt(Seq<Key> path) => path.Head.Bind(Presented).Bind(tree => tree.InteractionAt(path));

    internal Option<InteractionOwner> EnabledInteractionAt(Seq<Key> path) => InteractionAt(path).Filter(static owner => owner.Enabled);

    internal Seq<InteractionOwner> Owners(Seq<Key> path) => path.Inits.Rev().Choose(EnabledInteractionAt);

    internal Option<InteractionOwner> Owner(Seq<Key> path) => Owners(path).Head;

    internal Seq<(InteractionOwner Owner, Seq<Key> Hit)> Chain(Seq<Seq<Key>> hits)
        => toSeq(hits.Choose(hit => Owner(hit).Map(owner => (Owner: owner, Hit: hit))).DistinctBy(static held => held.Owner.Path));

    internal Seq<Scroller> Scrollers(Key pane, SKPoint at)
        => Presented(pane).Filter(_ => !Inert(pane))
            .Bind(tree => Touched(tree, at, static (placed, _) => Some(placed.Layout.Path)))
            .Map(static path => path.Inits.Rev()).IfNone([]).Choose(ScrollerAt);

    internal Seq<(Seq<Key> Target, Drop Drop, Option<Key> Child, Placement Placement)> Drops(Key pane, SKPoint at, Option<Seq<Key>> source)
        => from over in Hit(pane, at).Head.ToSeq()
           from target in over.Inits.Rev()
           where source != Some(target)
           from tree in target.Head.Bind(Presented).ToSeq()
           from layout in tree.Index.Find(target).ToSeq()
           from drop in layout.Drop.ToSeq()
           let child = over.At(target.Count).Bind(_ => tree.Index.Find(over.Take(target.Count + 1)))
           from frame in (child.Bind(held => tree.Frame(held.Path)) | tree.Frame(target)).ToSeq()
           from placement in layout.View.MainAxis.Match(
               Some: axis => Some(Placement.At(axis.Of(frame.Size) > 0f
                   ? Fraction.Clamped((axis.Of(at) - axis.Of(frame.Location)) / axis.Of(frame.Size))
                   : Fraction.Half, drop.Nests)),
               None: static () => Some(Placement.Inside)).ToSeq()
           select (Target: target, Drop: drop, Child: child.Bind(static held => held.View.Key), Placement: placement);
}
