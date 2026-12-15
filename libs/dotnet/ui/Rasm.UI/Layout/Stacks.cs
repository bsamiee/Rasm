using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Baseline {
    public static readonly Baseline First = new(0, Fraction.MinValue);
    public static readonly Baseline Last = new(^1, Fraction.MinValue);
    public static readonly Baseline Cap = new(0, Fraction.MaxValue);

    internal Index Line { get; }
    internal Fraction Rise { get; }
}

[SmartEnum]
public sealed partial class CollapseEnd {
    public static readonly CollapseEnd Start = new();
    public static readonly CollapseEnd End = new();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [STACKS]

    private static LayoutNode Stacked(AvailableSpace available, View.Stack stack) {
        Seq<(LayoutNode Child, int Line)> placed = ((stack.Wraps, available.Along == stack.Axis, stack.Axis == PhysicalAxis.Vertical) switch {
            (false, true, _) => Seq(Along(available, available.Layout.Members, stack.Align)),
            (false, false, _) or (true, false, true) => Seq(Across(available, available.Layout.Members, stack.Baseline, available.Along.Of(stack.Align))),
            (true, true, var upright) => Lines(available.Layout, stack).Map(line => Along(available, upright
                ? line.Members.Map(child => Aligned(available with { Along = stack.Axis.Cross }, child, line.Start, line.Extent, stack.Axis.Cross.Of(stack.Align))).Strict()
                : line.Members, stack.Align)),
            (true, false, false) => Lines(available.Layout, stack).Map(line => Across(available with { Start = line.Start, Space = line.Extent }, line.Members, stack.Baseline, available.Along.Of(stack.Align))),
        }).Map(static (line, index) => line.Map(child => (Child: child, Line: index))).Flatten().Strict();
        return Shown(available.Layout, Gutter.Shared(available, placed.Map(static item => item.Child), stack.Axis.Cross, index => placed[index].Line));
    }

    private static Seq<Seq<LayoutNode>> Broken(Seq<LayoutNode> children, PhysicalAxis along, float extent, float inset, float gap)
        => children.Fold((Lines: Seq<Seq<LayoutNode>>(), Line: Seq<LayoutNode>(), Width: 0d), (held, child) => Basis(child, along, extent - inset) switch {
            var basis when held.Line.IsEmpty => (held.Lines, Seq(child), (double)basis),
            var basis when held.Width + gap + basis + inset <= extent => (held.Lines, held.Line.Add(child), held.Width + gap + basis),
            var basis => (held.Lines.Add(held.Line), Seq(child), (double)basis),
        }) switch {
            (var lines, { IsEmpty: true }, _) => lines,
            (var lines, var line, _) => lines.Add(line),
        };

    private static Seq<(Seq<LayoutNode> Members, float Start, float Extent)> Lines(LayoutNode layout, View.Stack stack) {
        float gap = Gap(layout);
        Seq<(Seq<LayoutNode> Members, float Extent)> lines = Broken(layout.Members, stack.Axis, stack.Axis.Of(layout.Frame.Size), 2f * layout.Inset, gap)
            .Map(line => (Members: line, Extent: IntrinsicSize.MaxContent.Widest(line, stack.Axis.Cross))).Strict();
        SKRect box = layout.ContentBox;
        float share = float.Max(0f, stack.Axis.Cross.Of(box.Size) - Summed(lines.Map(static line => line.Extent), gap)) / int.Max(1, lines.Count);
        Ruler ruler = Ruler.Of(lines.Map(line => line.Extent + share), gap);
        return lines.Map((line, index) => (line.Members, Start: stack.Axis.Cross.Of(box.Location) + ruler.At(index).Start, ruler.At(index).Extent)).Strict();
    }

    private static Seq<LayoutNode> Along(AvailableSpace available, Seq<LayoutNode> children, UnitPoint align) {
        SolvedTheme theme = available.Layout.Cascade.Theme;
        float gap = Gap(available.Layout);
        float space = available.Space - gap * int.Max(0, children.Count - 1);
        Ruler ruler = Ruler.Of(Distribute(from child in children
                                          let sizing = child.Sized(available.Along)
                                          select (Sizing: sizing, Basis: Basis(child, available.Along, space),
                                              Floor: available.Along == PhysicalAxis.Horizontal ? IntrinsicSize.MinContent.Reach(child, available.Along) : sizing.Floor(0f, theme)), space, theme), gap);
        float shift = float.Max(0f, available.Space - ruler.Total) * available.Along.Of(align);
        return children.Map((child, index) => Placed(available.Pass, child, available.Along,
            available.Flowed(available.Start + shift + ruler.At(index).Start, ruler.At(index).Extent), ruler.At(index).Extent)).Strict();
    }

    private static Seq<LayoutNode> Across(AvailableSpace available, Seq<LayoutNode> children, Option<Baseline> baseline, float align) {
        Seq<LayoutNode> layered = children.Map(member => Aligned(available, member, available.Start, available.Space, align)).Strict();
        return (from line in baseline
                where available.Along == PhysicalAxis.Vertical
                let lines = layered.Map(child => (Child: child, Line: Baseline(child, line))).Strict()
                let most = lines.Choose(static held => held.Line).Max(0f)
                select lines.Map(held => held.Line.Map(at => Moved(held.Child, available.Along, available.Start + most - at)).IfNone(held.Child)).Strict()).IfNone(layered);
    }

    private static Option<float> Baseline(LayoutNode layout, Baseline baseline) {
        Seq<float> lines = toSeq(SuperEnumerable.TraverseDepthFirst((Layout: layout, Offset: 0f), static held => held.Layout.Children.Map(child => (Layout: child, Offset: held.Offset + child.Frame.Top))))
            .Choose(held => from text in held.Layout.TextNode
                            from at in text.Typeset.At(baseline)
                            select held.Offset + text.Origin.Y + at);
        return baseline.Line.IsFromEnd ? lines.Last : lines.Head;
    }

    // --- [LAYERS]

    private static LayoutNode Layered(AvailableSpace available, View.Layers layers)
        => Shown(available.Layout, (available.Layout.Members.Take(1).Map(first => Filled(available, first)) + Across(available, available.Layout.Members.Tail, None, available.Along.Of(layers.Align))).Strict());

    // --- [PINS]

    internal static Seq<LayoutNode> Pins(AvailableSpace available, SKRect box, Seq<(LayoutNode Member, Pinned Pin)> pinned, Func<Vector2, SKPoint> at)
        => pinned.Map(held => available.Along == PhysicalAxis.Horizontal ? held.Member : Anchored(available, box, held.Member, held.Pin, at)).Strict();

    private static LayoutNode Anchored(AvailableSpace available, SKRect box, LayoutNode member, Pinned pin, Func<Vector2, SKPoint> at) {
        SKPoint point = at(pin.At);
        Option<SKPoint> end = pin.Span.Map(span => at(pin.At + span));
        return toSeq(PhysicalAxis.Items).Fold(member, (held, axis) => end
            .Map(to => Placed(available.Pass, held, axis, float.Min(axis.Of(point), axis.Of(to)), MathF.Abs(axis.Of(to) - axis.Of(point))))
            .IfNone(() => {
                float extent = Cross(held, axis, axis.Of(box.Size));
                return Placed(available.Pass, held, axis, held.Sized(axis).Stretches ? axis.Of(box.Location) : axis.Of(point) - axis.Of(pin.Align) * extent, extent);
            }));
    }

    // --- [CANDIDATES]

    private static LayoutNode Chosen(AvailableSpace available, View.Fitted fitted)
        => (available.Along == fitted.Along.IfNone(PhysicalAxis.Horizontal), available.Along == PhysicalAxis.Horizontal) switch {
            (true, var horizontal) => (available.Layout.Members.Find(candidate => (candidate.Sized(available.Along).Stretches && horizontal ? IntrinsicSize.MinContent : IntrinsicSize.MaxContent)
                    .Reach(candidate, available.Along) <= available.Space) | available.Layout.Members.Last)
                .Map(chosen => available.Layout with { Children = [Filled(available, chosen)] })
                .IfNone(available.Layout),
            (false, true) => Shown(available.Layout, available.Layout.Members.Map(member => Filled(available, member)).Strict()),
            (false, false) => available.Layout with { Children = available.Layout.Children.Map(child => Filled(available, child)).Strict() },
        };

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
        => (available.Along == view.Axis, available.Along == PhysicalAxis.Horizontal) switch {
            (true, _) => available.Layout.Members.At(view.Views.Count).Map(rest => Fitted(available, view, available.Layout.Members.Take(view.Views.Count).Strict(), rest)).IfNone(available.Layout),
            (false, true) when Across(available, available.Layout.Members, None, available.Along.Of(view.Align)) is var placed
                => available.Layout with { Members = placed, Children = placed.Take(view.Views.Count).Strict() },
            (false, _) => available.Layout with { Children = Across(available, available.Layout.Children, None, available.Along.Of(view.Align)) },
        };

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
            Children = Along(available, measured.Choose(item => shown.Filter(held => held.At == item.Key).Map(static held => held.Layout) || Some(item.Item).Filter(_ => !dropped.Contains(item.Key))).Strict(), view.Align),
        };
    }

    private static LayoutNode Triggered(AvailableSpace available, View.Overflowing view, Seq<Key> hidden, LayoutNode measured) {
        View face = view.Rest(hidden);
        Seq<Key> path = available.Layout.Path.Add(face.Key.IfNone(() => new Key.Ordinal((uint)view.Views.Count + 1u)));
        LayoutNode built = Built(available.Pass, available.Layout.Inner, path, face, available.Pass.Prior.Find(path));
        return available.Along == PhysicalAxis.Horizontal ? built : Placed(available.Pass, built, PhysicalAxis.Horizontal, measured.Frame.Left, measured.Frame.Width);
    }
}
