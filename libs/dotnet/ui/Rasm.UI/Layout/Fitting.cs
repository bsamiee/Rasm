using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Typography;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CollapseEnd {
    public static readonly CollapseEnd Start = new();
    public static readonly CollapseEnd End = new();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [CANDIDATES]

    private static LayoutNode Chosen(AvailableSpace available, View.Fitted fitted)
        => available.Along == fitted.Along.IfNone(PhysicalAxis.Horizontal)
            ? (available.Layout.Members.Find(candidate => (candidate.Sized(available.Along).Stretches && available.Along == PhysicalAxis.Horizontal ? IntrinsicSize.MinContent : IntrinsicSize.MaxContent)
                .Reach(candidate, available.Along) <= available.Space) | available.Layout.Members.Last)
                .Map(chosen => available.Layout with { Children = [Filled(available, chosen)] })
                .IfNone(available.Layout)
            : available.Along.Switch(
                available,
                horizontal: static held => Shown(held.Layout, held.Layout.Members.Map(member => Filled(held, member)).Strict()),
                vertical: static held => held.Layout with { Children = held.Layout.Children.Map(child => Filled(held, child)).Strict() });

    // --- [OVERFLOW]

    private static Seq<(Key Segment, View View, int Ordinal)> Collapsible(View.Overflowing view) {
        Seq<(Key Segment, View View, int Ordinal)> items = Segments(view.Views).Strict();
        return items.Add((new Key.Ordinal((uint)items.Count), view.Rest(items.Map(static item => item.Segment).Filter(key => !view.Kept.Contains(key)).Strict()), items.Count));
    }

    private static float Extent(IntrinsicSize fit, LayoutNode layout, View.Overflowing view, PhysicalAxis along) {
        Seq<LayoutNode> items = layout.Members.Take(view.Views.Count).Strict();
        Seq<LayoutNode> kept = items.Filter(item => item.Path.Last.Exists(view.Kept.Contains)).Strict();
        Seq<LayoutNode> least = kept.Count == items.Count ? kept : kept + layout.Members.At(view.Views.Count).ToSeq();
        return along != view.Axis ? fit.Widest(along.Map(horizontal: layout.Members, vertical: layout.Children), along)
            : fit == IntrinsicSize.MaxContent ? Summed(items.Map(item => fit.Reach(item, along)), Gap(layout))
            : float.Min(Summed(items.Map(item => IntrinsicSize.MaxContent.Reach(item, along)), Gap(layout)), Summed(least.Map(item => fit.Reach(item, along)), Gap(layout)));
    }

    private static LayoutNode Collapsed(AvailableSpace available, View.Overflowing view)
        => available.Along == view.Axis
            ? available.Layout.Members.At(view.Views.Count).Map(rest => Fitted(available, view, available.Layout.Members.Take(view.Views.Count).Strict(), rest)).IfNone(available.Layout)
            : available.Along.Switch(
                (Room: available, view.Views.Count),
                horizontal: static held => {
                    Seq<LayoutNode> placed = Across(held.Room, held.Room.Layout.Members, None, 0f);
                    return held.Room.Layout with { Members = placed, Children = placed.Take(held.Count).Strict() };
                },
                vertical: static held => held.Room.Layout with { Children = Across(held.Room, held.Room.Layout.Children, None, 0f) });

    private static LayoutNode Fitted(AvailableSpace available, View.Overflowing view, Seq<LayoutNode> items, LayoutNode rest) {
        (LayoutNode layout, PhysicalAxis along, float gap) = (available.Layout, available.Along, Gap(available.Layout));
        float room = MathF.BitIncrement(along.End(layout.Frame)) - along.Of(layout.Frame.Location) - 2f * layout.Inset;
        Seq<(LayoutNode Item, Key Key, float Extent)> measured = items.Choose(item => item.Path.Last.Map(key => (Item: item, Key: key, Extent: Basis(item, along, float.PositiveInfinity) + gap))).Strict();
        (Seq<(LayoutNode Item, Key Key, float Extent)> kept, Seq<(LayoutNode Item, Key Key, float Extent)> loose) = measured.Partition(item => view.Kept.Contains(item.Key));
        float spare = room - kept.Sum(static item => item.Extent) - Basis(rest, along, float.PositiveInfinity);
        HashSet<Key> dropped = Extent(IntrinsicSize.MaxContent, layout, view, along) <= room ? []
            : toHashSet(view.From.Map(start: loose.Rev(), end: loose).Offsets(0f, static (end, item) => end + item.Extent, static (item, start) => (item.Key, End: start + item.Extent))
                .SkipWhile(item => item.End <= spare).Select(static item => item.Key));
        Seq<Key> hidden = loose.Map(static item => item.Key).Filter(dropped.Contains).Strict();
        Option<(Key At, LayoutNode Layout)> shown = view.From.Map(start: hidden.Head, end: hidden.Last).Map(at => (at, Triggered(available, view, hidden, rest)));
        return layout with {
            Members = items.Add(rest) + shown.Map(static held => held.Layout).ToSeq(),
            Children = Along(available, measured.Choose(item => shown.Filter(held => held.At == item.Key).Map(static held => held.Layout) || Some(item.Item).Filter(_ => !dropped.Contains(item.Key))).Strict(), UnitPoint.Start),
        };
    }

    private static LayoutNode Triggered(AvailableSpace available, View.Overflowing view, Seq<Key> hidden, LayoutNode measured) {
        View face = view.Rest(hidden);
        Seq<Key> path = available.Layout.Path.Add(face.Key.IfNone(() => new Key.Ordinal((uint)view.Views.Count + 1u)));
        LayoutNode built = Built(available.Pass, available.Layout.Inner, path, face, available.Pass.Prior.Find(path));
        return available.Along == PhysicalAxis.Horizontal ? built : Placed(available.Pass, built, PhysicalAxis.Horizontal, measured.Frame.Left, measured.Frame.Width);
    }
}
