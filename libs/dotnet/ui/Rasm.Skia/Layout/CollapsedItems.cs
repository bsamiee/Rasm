using Rasm.Editing;
using Rasm.Traversals;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CollapseEnd {
    public static readonly CollapseEnd Start = new();
    public static readonly CollapseEnd End = new();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CollapsedItems {
    internal static Seq<(Key Segment, View View, int Ordinal)> Members(View.Overflowing view) {
        Seq<(Key Segment, View View, int Ordinal)> items = Layouts.Segments(view.Views).Strict();
        return items.Add((new Key.Position((uint)items.Count), view.Rest(items.Map(static item => item.Segment).Filter(key => !view.Kept.Contains(key)).Strict()), items.Count));
    }

    internal static float Extent(LayoutNode layout, View.Overflowing view, PhysicalAxis along, bool minimum, Func<LayoutNode, float> reach) {
        Seq<LayoutNode> items = layout.Members.Take(view.Views.Count);
        float gap = layout.Gap;
        return (along == view.Axis, minimum) switch {
            (false, _) => along.Map(horizontal: layout.Members, vertical: layout.Children).Map(reach).Max(0f),
            (true, false) => Natural(),
            (true, true) => float.Min(Natural(), Collapsed()),
        };

        float Natural() => Extents.Summed(items.Map(item => item.Basis(along, float.PositiveInfinity)), gap);
        float Collapsed() {
            Seq<LayoutNode> kept = items.Filter(item => item.Path.Last.Exists(view.Kept.Contains)).Strict();
            return Extents.Summed((kept.Count == items.Count ? kept : kept + layout.Members.At(view.Views.Count).ToSeq()).Map(reach), gap);
        }
    }

    internal static LayoutNode Arranged(AvailableSpace available, View.Overflowing view) {
        LayoutNode layout = available.Layout;
        return (available.Along == view.Axis, available.Along == PhysicalAxis.Horizontal) switch {
            (true, _) => layout.Members.At(view.Views.Count)
                .Map(rest => Fitted(available, view, layout.Members.Take(view.Views.Count).Strict(), rest)).IfNone(layout),
            (false, true) => Every(Banded(layout.Members)),
            (false, false) => layout with { Children = Banded(layout.Children) },
        };

        Seq<LayoutNode> Banded(Seq<LayoutNode> items) => FlexLines.Across(available, items, None, available.Along.Of(view.Align), available.Band);

        LayoutNode Every(Seq<LayoutNode> placed) => layout with { Members = placed, Children = placed.Take(view.Views.Count).Strict() };
    }

    private static LayoutNode Fitted(AvailableSpace available, View.Overflowing view, Seq<LayoutNode> items, LayoutNode rest) {
        (LayoutNode layout, PhysicalAxis along, float gap) = (available.Layout, available.Along, available.Layout.Gap);
        float room = available.FittingSpace;
        Seq<(LayoutNode Item, Key Key, float Extent)> measured = items.Choose(item => item.Path.Last
            .Map(key => (Item: item, Key: key, Extent: item.Basis(along, float.PositiveInfinity) + gap))).Strict();
        (Seq<(LayoutNode Item, Key Key, float Extent)> kept, Seq<(LayoutNode Item, Key Key, float Extent)> loose) = measured.Partition(item => view.Kept.Contains(item.Key));
        double spare = room - kept.Sum(static item => (double)item.Extent) - rest.Basis(along, float.PositiveInfinity);
        HashSet<Key> dropped = measured.Sum(static item => (double)item.Extent) - gap <= room ? []
            : toHashSet(view.From.Map(start: loose.Rev(), end: loose)
                .Offsets(0d, static (end, item) => end + item.Extent, static (item, start) => (item.Key, End: start + item.Extent))
                .SkipWhile(item => item.End <= spare).Select(static item => item.Key));
        Seq<Key> hidden = loose.Map(static item => item.Key).Filter(dropped.Contains).Strict();
        Option<(Key At, LayoutNode Layout)> shown = view.From.Map(start: hidden.Head, end: hidden.Last).Map(at => (at, Triggered(available, view, hidden, rest)));
        return layout with {
            Members = items.Add(rest) + shown.Map(static held => held.Layout).ToSeq(),
            Children = FlexLines.Along(available, measured.Choose(item => dropped.Contains(item.Key)
                ? shown.Filter(held => held.At == item.Key).Map(static held => held.Layout) : Some(item.Item)).Strict(), view.Align),
        };
    }

    private static LayoutNode Triggered(AvailableSpace available, View.Overflowing view, Seq<Key> hidden, LayoutNode measured) {
        View face = view.Rest(hidden);
        Seq<Key> path = available.Layout.Path.Add(face.Key.IfNone(() => new Key.Position((uint)view.Views.Count + 1u)));
        LayoutNode built = Layouts.Built(available.Pass, available.Layout.Inner, path, face, available.Pass.Prior.Find(path));
        return available.Along == PhysicalAxis.Horizontal ? built : Layouts.Placed(available.Pass, built, PhysicalAxis.Horizontal, measured.Frame.Left, measured.Frame.Width);
    }
}
