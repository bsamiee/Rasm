using System.Collections.Generic;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TrackSize(float Basis, float Most = float.PositiveInfinity, float Weight = 0f, float Floor = 0f, Option<int> Tier = default) {
    internal static Seq<float> Distributed(Seq<TrackSize> items, float space) {
        Seq<TrackSize> strict = items.Strict();
        return (float.IsFinite(space) ? space - strict.Sum(static item => (double)item.Basis) : 0d) switch {
            > 0d and var free => Grown(strict, free),
            < 0d and > double.NegativeInfinity and var deficit => Shrunk(strict, -deficit),
            _ => strict.Map(static item => item.Basis).Strict(),
        };
    }

    private static Seq<float> Shrunk(Seq<TrackSize> items, double deficit) {
        HashMap<int, double> retained = toSeq(items.Filter(static item => item.Floor < item.Basis)
            .Choose(static item => item.Tier.Map(tier => (Tier: tier, Room: (double)item.Basis - item.Floor)))
            .AggregateBy(static item => item.Tier, 0d, static (room, item) => room + item.Room).OrderBy(static tier => tier.Key))
            .Fold((Remaining: deficit, Fractions: HashMap<int, double>()), static (held, tier) => (
                double.Max(0d, held.Remaining - tier.Value),
                held.Fractions.Add(tier.Key, double.Max(0d, 1d - held.Remaining / tier.Value)))).Fractions;
        return items.Map(item => item.Tier.Bind(retained.Find)
            .Map(keep => (float)double.FusedMultiplyAdd((double)item.Basis - item.Floor, keep, item.Floor)).IfNone(item.Basis)).Strict();
    }

    private static Seq<float> Grown(Seq<TrackSize> items, double free) {
        IEnumerable<(double Capacity, double Weight, double Limit)> active = items
            .Filter(static item => item.Most > item.Basis && item.Weight > 0f)
            .Map(static item => (Capacity: (double)item.Most - item.Basis, Weight: (double)item.Weight))
            .Map(static item => (item.Capacity, item.Weight, Limit: item.Capacity / item.Weight)).OrderBy(static item => item.Limit);
        double scale = toSeq(active.ScanRight(static (item, later) => (item.Capacity, item.Weight + later.Weight, item.Limit)))
            .Scan((Free: free, Scale: 0d, Done: false), static (held, item) => (held.Free / item.Weight) switch {
                var share when share <= item.Limit => (held.Free, share, true),
                _ => (held.Free - item.Capacity, item.Limit, false),
            }).TakeUntil(static held => held.Done).Last().Scale;
        return items.Map(item => (float)double.Min(item.Most, double.FusedMultiplyAdd(scale, item.Weight, item.Basis))).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FlexLines {
    internal static LayoutNode Arranged(AvailableSpace available, View.Flex stack) {
        Seq<(LayoutNode Child, int Line)> placed = ((stack.Wraps, available.Along == stack.Axis, stack.Axis == PhysicalAxis.Vertical) switch {
            (false, true, _) => Seq(Along(available, available.Layout.Members, stack.Align)),
            (false, false, _) or (true, false, true) => Seq(Across(available, available.Layout.Members, stack.Baseline, available.Along.Of(stack.Align), available.Band)),
            (true, true, var upright) => Lines(available.Layout, stack).Map(line => Along(available, upright
                ? Across(available with { Along = stack.Axis.Cross }, line.Members, None, stack.Axis.Cross.Of(stack.Align), (line.Start, line.Extent))
                : line.Members, stack.Align)),
            (true, false, false) => Lines(available.Layout, stack)
                .Map(line => Across(available, line.Members, stack.Baseline, available.Along.Of(stack.Align), (line.Start, line.Extent))),
        }).Map(static (line, index) => line.Map(child => (Child: child, Line: index))).Flatten().Strict();
        return available.Layout.Shown(PlotMargins.Shared(available, placed.Map(static item => item.Child), stack.Axis.Cross, index => placed[index].Line));
    }

    internal static float Extent(LayoutNode layout, View.Flex stack, PhysicalAxis along, float offer, bool minimum, Func<LayoutNode, float> reach)
        => (stack.Axis == along, stack.Wraps) switch {
            (true, true) when minimum => layout.Children.Map(reach).Max(0f),
            (true, _) => Extents.Summed(layout.Children.Map(reach), layout.Gap),
            (false, true) => Extents.Summed(Broken(layout.Children, stack.Axis, offer, 2f * layout.Inset, layout.Gap)
                .Map(line => LineExtent(line, along, stack.Baseline, reach)), layout.Gap),
            (false, false) => LineExtent(layout.Children, along, stack.Baseline, reach),
        };

    // --- [LINES]

    internal static Seq<LayoutNode> Along(AvailableSpace available, Seq<LayoutNode> children, UnitPoint align) {
        float gap = available.Layout.Gap;
        float space = Extents.WithoutGaps(available.Space, gap, children.Count);
        Ruler ruler = Ruler.Of(TrackSize.Distributed(children.Map(child => child.Sized(available.Along).Track(
            available.Along.Of(child.Intrinsic), space, child.Cascade.Theme,
            available.Along == PhysicalAxis.Horizontal ? child.MinimumWidth : 0f)), space), gap);
        float shift = float.Max(0f, available.Space - ruler.Total) * available.Along.Of(align);
        return children.Map((child, index) => {
            (float start, float extent) = ruler.At(index);
            return Layouts.Placed(available.Pass, child, available.Along, available.Flowed(available.Start + shift + start, extent), extent);
        }).Strict();
    }

    internal static Seq<LayoutNode> Across(AvailableSpace available, Seq<LayoutNode> children, Option<Baseline> baseline, float align, (float Start, float Extent) band) {
        Seq<LayoutNode> layered = children.Map(member => Layouts.Aligned(available, member, band.Start, band.Extent, align)).Strict();
        return (from line in baseline
                where available.Along == PhysicalAxis.Vertical
                let lines = layered.Map(child => (Child: child, At: BaselineOf(child, line, arranged: true))).Strict()
                let bounds = BaselineBounds(lines.Map(static held => (held.Child.Frame.Height, held.At)))
                let top = band.Start + float.Max(0f, band.Extent - bounds.Above - bounds.Below) * align
                select lines.Map(held => held.At.Map(at => held.Child.Moved(available.Along, top + bounds.Above - at)).IfNone(held.Child)).Strict()).IfNone(layered);
    }

    private static Seq<Seq<LayoutNode>> Broken(Seq<LayoutNode> children, PhysicalAxis along, float extent, float inset, float gap) {
        float room = float.Max(0f, extent - inset);
        return children.Fold((Lines: Seq<Seq<LayoutNode>>(), Line: Seq<LayoutNode>(), Shares: Seq<LayoutNode>(), Width: 0d), (held, child) => {
            bool shares = child.Sized(along) is Sizing.Share;
            Seq<LayoutNode> relative = shares ? held.Shares.Add(child) : held.Shares;
            double basis = shares ? 0d : child.Basis(along, room);
            double width = held.Width + basis;
            float space = Extents.WithoutGaps(room, gap, held.Line.Count + 1);
            return held.Line.IsEmpty || width + relative.Sum(item => (double)item.Basis(along, space)) <= MathF.BitIncrement(space)
                ? (held.Lines, held.Line.Add(child), relative, width)
                : (held.Lines.Add(held.Line), Seq(child), shares ? Seq(child) : [], basis);
        }) switch {
            (var lines, { IsEmpty: true }, _, _) => lines,
            (var lines, var line, _, _) => lines.Add(line),
        };
    }

    private static Seq<(Seq<LayoutNode> Members, float Start, float Extent)> Lines(LayoutNode layout, View.Flex stack) {
        float gap = layout.Gap;
        Seq<(Seq<LayoutNode> Members, float Extent)> lines = Broken(layout.Members, stack.Axis, stack.Axis.Of(layout.Frame.Size), 2f * layout.Inset, gap)
            .Map(line => (Members: line, Extent: LineExtent(line, stack.Axis.Cross, stack.Baseline, child => child.Basis(stack.Axis.Cross, float.PositiveInfinity)))).Strict();
        SKRect box = layout.ContentBox;
        float share = float.Max(0f, stack.Axis.Cross.Of(box.Size) - Extents.Summed(lines.Map(static line => line.Extent), gap)) / int.Max(1, lines.Count);
        return toSeq(lines.Offsets((double)stack.Axis.Cross.Of(box.Location),
            (start, line) => start + line.Extent + share + gap,
            (line, start) => (line.Members, Start: (float)start, Extent: line.Extent + share))).Strict();
    }

    // --- [BASELINES]

    private static float LineExtent(Seq<LayoutNode> members, PhysicalAxis across, Option<Baseline> baseline, Func<LayoutNode, float> extent) {
        return baseline.Filter(_ => across == PhysicalAxis.Vertical).Match(Aligned, () => members.Map(extent).Max(0f));

        float Aligned(Baseline line) {
            (float above, float below, float other) = BaselineBounds(members.Map(child => (extent(child), BaselineOf(child, line, arranged: false))));
            return float.Max(other, above + below);
        }
    }

    private static (float Above, float Below, float Other) BaselineBounds(Seq<(float Height, Option<float> At)> lines)
        => lines.Fold((Above: 0f, Below: 0f, Other: 0f), static (bounds, line) => line.At.Match(
            Some: at => (float.Max(bounds.Above, at), float.Max(bounds.Below, line.Height - at), bounds.Other),
            None: () => (bounds.Above, bounds.Below, float.Max(bounds.Other, line.Height))));

    private static Option<float> BaselineOf(LayoutNode layout, Baseline baseline, bool arranged) {
        Seq<float> lines = toSeq(SuperEnumerable.TraverseDepthFirst((Layout: layout, Offset: 0f),
                held => Children(held.Layout, held.Offset)))
            .Choose(held => from text in held.Layout.TextNode
                            from line in text.Typeset.Lines.At(baseline.Line.GetOffset(text.Typeset.Lines.Count))
                            select held.Offset + (arranged ? text.Origin.Y : NaturalOrigin(text)) + line.Baseline - text.Typeset.CapHeight * (float)baseline.Rise);
        return baseline.Line.IsFromEnd ? lines.Last : lines.Head;

        Seq<(LayoutNode Layout, float Offset)> Children(LayoutNode node, float offset)
            => arranged ? node.Children.Map(child => (child, offset + child.Frame.Top))
                : node.View is View.Flex { Wraps: false } flex && flex.Axis == PhysicalAxis.Vertical
                    ? toSeq(node.Children.Offsets(offset + node.Inset, (start, child) => start + Height(child) + node.Gap, static (child, start) => (child, start)))
                    : node.Children.Map(child => (child, offset + node.Inset));

        static float Height(LayoutNode node) => node.Basis(PhysicalAxis.Vertical, float.PositiveInfinity);

        static float NaturalOrigin(LayoutNode.Text text) => text.Inset
            + float.Max(0f, Height(text) - 2f * text.Inset - text.Typeset.Size.Height) * (float)text.Written.VerticalAlignment;
    }
}

internal static class Extents {
    internal static float Summed(Seq<float> extents, float gap) => (float)(extents.Sum(static extent => (double)extent) + (double)gap * int.Max(0, extents.Count - 1));
    internal static float WithoutGaps(float room, float gap, int count) => (float)((double)room - (double)gap * int.Max(0, count - 1));
}
