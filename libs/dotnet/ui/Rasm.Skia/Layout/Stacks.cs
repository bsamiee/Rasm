using System.Numerics;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Plotting;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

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

    private static LayoutNode Stacked(AvailableSpace available, View.Flex stack) {
        Seq<(LayoutNode Child, int Line)> placed = ((stack.Wraps, available.Along == stack.Axis, stack.Axis == PhysicalAxis.Vertical) switch {
            (false, true, _) => Seq(Along(available, available.Layout.Members, stack.Align)),
            (false, false, _) or (true, false, true) => Seq(Across(available, available.Layout.Members, stack.Baseline, available.Along.Of(stack.Align), available.Band)),
            (true, true, var upright) => Lines(available.Layout, stack).Map(line => Along(available, upright
                ? Across(available with { Along = stack.Axis.Cross }, line.Members, None, stack.Axis.Cross.Of(stack.Align), (line.Start, line.Extent))
                : line.Members, stack.Align)),
            (true, false, false) => Lines(available.Layout, stack)
                .Map(line => Across(available, line.Members, stack.Baseline, available.Along.Of(stack.Align), (line.Start, line.Extent))),
        }).Map(static (line, index) => line.Map(child => (Child: child, Line: index))).Flatten().Strict();
        return Shown(available.Layout, Gutter.Shared(available, placed.Map(static item => item.Child), stack.Axis.Cross, index => placed[index].Line));
    }

    private static Seq<Seq<LayoutNode>> Broken(Seq<LayoutNode> children, PhysicalAxis along, float extent, float inset, float gap) {
        float room = float.Max(0f, extent - inset);
        return children.Fold((Lines: Seq<Seq<LayoutNode>>(), Line: Seq<LayoutNode>(), Shares: Seq<LayoutNode>(), Width: 0d), (held, child) => {
            bool shares = child.Sized(along) is Sizing.Share;
            Seq<LayoutNode> relative = shares ? held.Shares.Add(child) : held.Shares;
            double basis = shares ? 0d : Basis(child, along, room);
            double width = held.Width + basis;
            float space = WithoutGaps(room, gap, held.Line.Count + 1);
            return held.Line.IsEmpty || width + relative.Sum(item => (double)Basis(item, along, space)) <= MathF.BitIncrement(space)
                ? (held.Lines, held.Line.Add(child), relative, width)
                : (held.Lines.Add(held.Line), Seq(child), shares ? Seq(child) : [], basis);
        }) switch {
            (var lines, { IsEmpty: true }, _, _) => lines,
            (var lines, var line, _, _) => lines.Add(line),
        };
    }

    private static Seq<(Seq<LayoutNode> Members, float Start, float Extent)> Lines(LayoutNode layout, View.Flex stack) {
        float gap = Gap(layout);
        Seq<(Seq<LayoutNode> Members, float Extent)> lines = Broken(layout.Members, stack.Axis, stack.Axis.Of(layout.Frame.Size), 2f * layout.Inset, gap)
            .Map(line => (Members: line, Extent: LineExtent(line, stack.Axis.Cross, stack.Baseline, child => Basis(child, stack.Axis.Cross, float.PositiveInfinity)))).Strict();
        SKRect box = layout.ContentBox;
        float share = float.Max(0f, stack.Axis.Cross.Of(box.Size) - Summed(lines.Map(static line => line.Extent), gap)) / int.Max(1, lines.Count);
        return toSeq(lines.Offsets((double)stack.Axis.Cross.Of(box.Location),
            (start, line) => start + line.Extent + share + gap,
            (line, start) => (line.Members, Start: (float)start, Extent: line.Extent + share))).Strict();
    }

    private static Seq<LayoutNode> Along(AvailableSpace available, Seq<LayoutNode> children, UnitPoint align) {
        float gap = Gap(available.Layout);
        float space = WithoutGaps(available.Space, gap, children.Count);
        Ruler ruler = Ruler.Of(Distribute(children.Map(child => child.Sized(available.Along).Track(
            available.Along.Of(child.Intrinsic), space, child.Cascade.Theme,
            available.Along == PhysicalAxis.Horizontal ? MinimumWidth(child) : 0f)), space), gap);
        float shift = float.Max(0f, available.Space - ruler.Total) * available.Along.Of(align);
        return children.Map((child, index) => {
            (float start, float extent) = ruler.At(index);
            return Placed(available.Pass, child, available.Along, available.Flowed(available.Start + shift + start, extent), extent);
        }).Strict();
    }

    private static Seq<LayoutNode> Across(AvailableSpace available, Seq<LayoutNode> children, Option<Baseline> baseline, float align, (float Start, float Extent) band) {
        Seq<LayoutNode> layered = children.Map(member => Aligned(available, member, band.Start, band.Extent, align)).Strict();
        return (from line in baseline
                where available.Along == PhysicalAxis.Vertical
                let lines = layered.Map(child => (Child: child, At: Baseline(child, line, arranged: true))).Strict()
                let bounds = BaselineBounds(lines.Map(static held => (held.Child.Frame.Height, held.At)))
                let top = band.Start + float.Max(0f, band.Extent - bounds.Above - bounds.Below) * align
                select lines.Map(held => held.At.Map(at => Moved(held.Child, available.Along, top + bounds.Above - at)).IfNone(held.Child)).Strict()).IfNone(layered);
    }

    private static float LineExtent(Seq<LayoutNode> members, PhysicalAxis across, Option<Baseline> baseline, Func<LayoutNode, float> extent) {
        return baseline.Filter(_ => across == PhysicalAxis.Vertical).Match(Aligned, () => members.Map(extent).Max(0f));

        float Aligned(Baseline line) {
            (float above, float below, float other) = BaselineBounds(members.Map(child => (extent(child), Baseline(child, line, arranged: false))));
            return float.Max(other, above + below);
        }
    }

    private static (float Above, float Below, float Other) BaselineBounds(Seq<(float Height, Option<float> At)> lines)
        => lines.Fold((Above: 0f, Below: 0f, Other: 0f), static (bounds, line) => line.At.Match(
            Some: at => (float.Max(bounds.Above, at), float.Max(bounds.Below, line.Height - at), bounds.Other),
            None: () => (bounds.Above, bounds.Below, float.Max(bounds.Other, line.Height))));

    private static Option<float> Baseline(LayoutNode layout, Baseline baseline, bool arranged) {
        Seq<float> lines = toSeq(SuperEnumerable.TraverseDepthFirst((Layout: layout, Offset: 0f),
                held => Children(held.Layout, held.Offset)))
            .Choose(held => from text in held.Layout.TextNode
                            from at in text.Typeset.At(baseline)
                            select held.Offset + (arranged ? text.Origin.Y : NaturalOrigin(text)) + at);
        return baseline.Line.IsFromEnd ? lines.Last : lines.Head;

        Seq<(LayoutNode Layout, float Offset)> Children(LayoutNode node, float offset)
            => arranged ? node.Children.Map(child => (child, offset + child.Frame.Top))
                : node.View is View.Flex { Wraps: false } flex && flex.Axis == PhysicalAxis.Vertical
                    ? toSeq(node.Children.Offsets(offset + node.Inset, (start, child) => start + Height(child) + Gap(node), static (child, start) => (child, start)))
                    : node.Children.Map(child => (child, offset + node.Inset));

        static float Height(LayoutNode node) => Basis(node, PhysicalAxis.Vertical, float.PositiveInfinity);

        static float NaturalOrigin(LayoutNode.Text text) => text.Inset
            + float.Max(0f, Height(text) - 2f * text.Inset - text.Typeset.Size.Height) * (float)text.Written.VerticalAlignment;
    }

    // --- [PINS]

    internal static Seq<LayoutNode> Pins(AvailableSpace available, SKRect box, Seq<(LayoutNode Member, Pinned Pin)> pinned, Func<Vector2, SKPoint> at)
        => pinned.Map(held => available.Along == PhysicalAxis.Horizontal ? held.Member : Anchored(available, box, held.Member, held.Pin, at)).Strict();

    private static LayoutNode Anchored(AvailableSpace available, SKRect box, LayoutNode member, Pinned pin, Func<Vector2, SKPoint> at) {
        SKPoint point = at(pin.At);
        Option<SKRect> covered = member switch {
            LayoutNode.Box { View: View.Mark } => Some(box),
            LayoutNode.Box or LayoutNode.Text => pin.Span.Map(span => at(pin.At + span)).Map(end => new SKRect(point.X, point.Y, end.X, end.Y).Standardized),
        };
        return toSeq(PhysicalAxis.Items).Fold(member, (held, axis) => covered
            .Map(area => Placed(available.Pass, held, axis, axis.Of(area.Location), axis.Of(area.Size)))
            .IfNone(() => {
                float extent = Cross(held, axis, axis.Of(box.Size));
                return Placed(available.Pass, held, axis, held.Sized(axis).Stretches ? axis.Of(box.Location) : axis.Of(point) - axis.Of(pin.Align) * extent, extent);
            }));
    }

    // --- [CANDIDATES]

    private static LayoutNode Chosen(AvailableSpace available, View.Fitted fitted)
        => (available.Along == fitted.Along.IfNone(PhysicalAxis.Horizontal), available.Along == PhysicalAxis.Horizontal) switch {
            (true, var horizontal) => (available.Layout.Members.Find(candidate =>
                (horizontal && candidate.Sized(available.Along).Stretches ? MinimumWidth(candidate) : Basis(candidate, available.Along, float.PositiveInfinity))
                    <= available.FittingSpace) || available.Layout.Members.Last)
                .Map(chosen => available.Layout with { Children = [Filled(available, chosen)] })
                .IfNone(available.Layout),
            (false, true) => Shown(available.Layout, available.Layout.Members.Map(member => Filled(available, member)).Strict()),
            (false, false) => available.Layout with { Children = available.Layout.Children.Map(child => Filled(available, child)).Strict() },
        };

    // --- [OVERFLOW]

    private static Seq<(Key Segment, View View, int Ordinal)> Collapsible(View.Overflowing view) {
        Seq<(Key Segment, View View, int Ordinal)> items = Segments(view.Views).Strict();
        return items.Add((new Key.Position((uint)items.Count), view.Rest(items.Map(static item => item.Segment).Filter(key => !view.Kept.Contains(key)).Strict()), items.Count));
    }

    private static float Extent(LayoutNode layout, View.Overflowing view, PhysicalAxis along, bool minimum, Func<LayoutNode, float> reach) {
        Seq<LayoutNode> items = layout.Members.Take(view.Views.Count);
        float gap = Gap(layout);
        return (along == view.Axis, minimum) switch {
            (false, _) => along.Map(horizontal: layout.Members, vertical: layout.Children).Map(reach).Max(0f),
            (true, false) => Natural(),
            (true, true) => float.Min(Natural(), Collapsed()),
        };

        float Natural() => Summed(items.Map(item => Basis(item, along, float.PositiveInfinity)), gap);
        float Collapsed() {
            Seq<LayoutNode> kept = items.Filter(item => item.Path.Last.Exists(view.Kept.Contains)).Strict();
            return Summed((kept.Count == items.Count ? kept : kept + layout.Members.At(view.Views.Count).ToSeq()).Map(reach), gap);
        }
    }

    private static LayoutNode Fitted(AvailableSpace available, View.Overflowing view, Seq<LayoutNode> items, LayoutNode rest) {
        (LayoutNode layout, PhysicalAxis along, float gap) = (available.Layout, available.Along, Gap(available.Layout));
        float room = available.FittingSpace;
        Seq<(LayoutNode Item, Key Key, float Extent)> measured = items.Choose(item => item.Path.Last
            .Map(key => (Item: item, Key: key, Extent: Basis(item, along, float.PositiveInfinity) + gap))).Strict();
        (Seq<(LayoutNode Item, Key Key, float Extent)> kept, Seq<(LayoutNode Item, Key Key, float Extent)> loose) = measured.Partition(item => view.Kept.Contains(item.Key));
        double spare = room - kept.Sum(static item => (double)item.Extent) - Basis(rest, along, float.PositiveInfinity);
        HashSet<Key> dropped = measured.Sum(static item => (double)item.Extent) - gap <= room ? []
            : toHashSet(view.From.Map(start: loose.Rev(), end: loose)
                .Offsets(0d, static (end, item) => end + item.Extent, static (item, start) => (item.Key, End: start + item.Extent))
                .SkipWhile(item => item.End <= spare).Select(static item => item.Key));
        Seq<Key> hidden = loose.Map(static item => item.Key).Filter(dropped.Contains).Strict();
        Option<(Key At, LayoutNode Layout)> shown = view.From.Map(start: hidden.Head, end: hidden.Last).Map(at => (at, Triggered(available, view, hidden, rest)));
        return layout with {
            Members = items.Add(rest) + shown.Map(static held => held.Layout).ToSeq(),
            Children = Along(available, measured.Choose(item => dropped.Contains(item.Key)
                ? shown.Filter(held => held.At == item.Key).Map(static held => held.Layout) : Some(item.Item)).Strict(), view.Align),
        };
    }

    private static LayoutNode Triggered(AvailableSpace available, View.Overflowing view, Seq<Key> hidden, LayoutNode measured) {
        View face = view.Rest(hidden);
        Seq<Key> path = available.Layout.Path.Add(face.Key.IfNone(() => new Key.Position((uint)view.Views.Count + 1u)));
        LayoutNode built = Built(available.Pass, available.Layout.Inner, path, face, available.Pass.Prior.Find(path));
        return available.Along == PhysicalAxis.Horizontal ? built : Placed(available.Pass, built, PhysicalAxis.Horizontal, measured.Frame.Left, measured.Frame.Width);
    }
}
