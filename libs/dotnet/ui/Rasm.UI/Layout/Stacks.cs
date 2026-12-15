using System.Numerics;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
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
}
