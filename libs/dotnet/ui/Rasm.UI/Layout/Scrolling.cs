using System.Numerics;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Overflow(float Content, float Viewport) {
    internal float Max => float.Max(0f, Content - Viewport);

    internal float Clamped(float offset) => float.Clamp(offset, 0f, Max);
}

internal sealed record Scroller(Seq<Key> Owner, Seq<Key> Stored, PhysicalAxis Axis, float Value, Overflow Overflow, float ThumbRatio, float Step) {
    internal Seq<float> Stops { get; init; }
    internal bool KeepsEnd { get; init; }

    internal float Held(float value) => KeepsEnd && value >= Overflow.Max ? float.PositiveInfinity : value;

    internal Option<float> Navigated(Bearing toward)
        => toward.Along == Axis
            ? Some(toward.Granularity.Distance(Step, Overflow.Viewport).Match(
                Some: stride => (Value + (toward.Sign * stride), Stops.Filter(stop => toward.Sign * (stop - Value) > 0f)) switch {
                    (var target, { IsEmpty: true }) => target,
                    var (target, ahead) => ahead.MinBy(stop => MathF.Abs(stop - target)),
                },
                None: () => toward.Sign < 0 ? 0f : Overflow.Max))
            : None;

    internal float Revealing(SKRect viewport, SKRect target) {
        (float Target, float View) low = (Axis.Of(target.Location), Axis.Of(viewport.Location));
        (float Target, float View) high = (Axis.End(target), Axis.End(viewport));
        float delta = low.Target < low.View ? low.Target - low.View : high.Target > high.View ? float.Min(high.Target - high.View, low.Target - low.View) : 0f;
        return Overflow.Clamped(Value + delta) - Value;
    }

    internal bool Scrolls(Vector2 delta) => Overflow.Max > 0f && MathF.Abs(Axis.Of(delta)) >= MathF.Abs(Axis.Cross.Of(delta));

    // --- [OFFSETS]

    internal static Option<Scroller> Of(LayoutNode owner, Option<LayoutNode> thumb, HashMap<Seq<Key>, float> offsets)
        => from node in owner.View.Scrolling
           from overflow in Panes(owner).Head.Map(content => new Overflow(node.Axis.Of(content.Frame.Size), node.Axis.Of(owner.ContentBox.Size)))
           select new Scroller(owner.Path, KeyOf(owner, node), node.Axis, Offset(offsets, owner, node, overflow), overflow,
               ThumbRatio: thumb.Map(held => Rescaled(1f, overflow.Viewport - node.Axis.Of(held.Frame.Size), overflow.Max)).IfNone(1f), Step: owner.Style.Metrics[Metric.Spacing]) {
               Stops = node.Snap.Map(snap => toSeq((from pane in Panes(owner)
                                                    from child in pane.Children
                                                    select overflow.Clamped(node.Axis.Of(pane.Frame.Location + child.Frame.Location - owner.ContentBox.Location) + (snap.Of(node.Axis) * (node.Axis.Of(child.Frame.Size) - overflow.Viewport)))).Distinct().Order())).IfNone([]),
               KeepsEnd = node.KeepsEnd,
           };

    internal static Seq<LayoutNode> Panes(LayoutNode owner) => owner.Children.Filter(static child => !child.IsHandle);

    internal static Seq<Key> KeyOf(LayoutNode scroll, View.Scroll node) => node.Follows.IfNone(scroll.Path);

    private static float Offset(HashMap<Seq<Key>, float> offsets, LayoutNode scroll, View.Scroll node, Overflow overflow)
        => overflow.Clamped(offsets.Find(KeyOf(scroll, node)).IfNone(node.KeepsEnd ? float.PositiveInfinity : 0f));

    private static float Rescaled(float value, float span, float onto) => span > 0f ? value * onto / span : 0f;

    // --- [ARRANGEMENT]

    internal static LayoutNode Arranged(AvailableSpace available, View.Scroll scroll) {
        (Seq<LayoutNode> handles, Seq<LayoutNode> contents) = available.Layout.Members.Partition(static member => member.IsHandle);
        Seq<LayoutNode> panes = contents.Map(content => scroll.Axis == available.Along
            ? Layouts.Placed(available.Pass, content, available.Along, available.Start, float.Max(Layouts.Basis(content, available.Along, float.PositiveInfinity), available.Space))
            : Layouts.Filled(available, content)).Strict();
        Overflow overflow = new(panes.Map(pane => scroll.Axis.Of(pane.Frame.Size)).Max(0f), scroll.Axis.Of(available.Layout.ContentBox.Size));
        Seq<LayoutNode> all = panes + handles.Map(thumb => Thumb(available, scroll, thumb, overflow)).Strict();
        return available.Layout with { Members = all, Children = overflow.Max > 0f || (available.Along == PhysicalAxis.Horizontal && scroll.Axis == PhysicalAxis.Vertical) ? all : panes };
    }

    private static LayoutNode Thumb(AvailableSpace available, View.Scroll scroll, LayoutNode thumb, Overflow overflow) {
        float least = Layouts.Basis(thumb, available.Along, float.PositiveInfinity);
        float length = overflow.Max > 0f ? float.Min(overflow.Viewport, float.Max(least, overflow.Viewport * overflow.Viewport / overflow.Content)) : 0f;
        (float start, float extent) = scroll.Axis == available.Along ? (available.Start + Rescaled(Offset(available.Pass.Offsets, available.Layout, scroll, overflow), overflow.Max, overflow.Viewport - length), length)
            : (available.Start + available.Space - least, least);
        return Layouts.Placed(available.Pass, thumb, available.Along, start, extent);
    }
}
