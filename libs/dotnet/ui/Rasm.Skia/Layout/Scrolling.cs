using Rasm.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Overflow(float Content, float Viewport) {
    internal float Max => float.Min(float.MaxNumber(Content - Viewport, 0f), float.MaxValue);

    internal float Clamped(float offset) => float.Min(float.MaxNumber(offset, 0f), Max);
}

internal sealed record Scroller(Seq<Key> Owner, Seq<Key> Stored, PhysicalAxis Axis, float Value, Overflow Overflow, float ThumbRatio, float Step) {
    private Seq<float> Stops { get; init; }
    internal bool KeepsEnd { get; init; }
    internal bool Reversed { get; init; }
    internal (float Start, float End) Fades { get; init; }

    internal float Thumb => ThumbRatio > 0f ? Value / ThumbRatio : 0f;

    // --- [NAVIGATION]

    internal float Held(float value) => (Reversed ? Overflow.Max - value : value) switch {
        var read when KeepsEnd && read >= Overflow.Max => float.PositiveInfinity,
        var read => read,
    };

    internal Option<float> Navigated(Bearing toward)
        => toward.Along == Axis
            ? Some(toward.Granularity.Distance(Step, Overflow.Viewport)
                .Map(stride => {
                    float target = Value + toward.Sign * stride;
                    return Stops.Filter(stop => toward.Sign * (stop - Value) > 0f).DefaultIfEmpty(target).MinBy(stop => (float.Abs(stop - target), stop));
                })
                .IfNone(() => (toward.Sign < 0) != Reversed ? 0f : Overflow.Max))
            : None;

    internal float Revealing(SKRect viewport, SKRect target)
        => Overflow.Clamped(Value + (Axis.Of(target.Location) - Axis.Of(viewport.Location), Axis.End(target) - Axis.End(viewport)) switch {
            ( <= 0f, >= 0f) => 0f,
            ( < 0f and var low, _) => low,
            (var low, > 0f and var high) => float.Min(high, low),
            _ => 0f,
        }) - Value;

    internal (float Distance, bool Eligible) Movement(Gesture.Scroll scroll) {
        bool redirected = Axis == PhysicalAxis.Horizontal && scroll.Delta.X is 0f;
        float travel = redirected ? scroll.Delta.Y : Axis.Of(scroll.Delta);
        float distance = scroll.Precise ? travel : travel * scroll.Input.LinesPerNotch.Map(lines => lines * Step).IfNone(Overflow.Viewport);
        return (distance, Overflow.Max > 0f && distance is not 0f && (redirected || scroll.Along == Axis));
    }

    // --- [OFFSETS]

    internal static Option<Scroller> Of(LayoutNode owner, Option<LayoutNode> thumb, HashMap<Seq<Key>, float> offsets)
        => from node in owner.View.Case<View.Scroll>()
           from pane in owner.Children.Head
           let overflow = Extent(owner, pane, node.Axis)
           let stored = KeyOf(owner, node)
           let read = overflow.Clamped(offsets.Find(stored).IfNone(node.KeepsEnd ? float.PositiveInfinity : 0f))
           let reversed = owner.Mirrors && node.Axis == PhysicalAxis.Horizontal
           let value = reversed ? overflow.Max - read : read
           let fade = owner.Style[LengthProperty.EdgeFade]
           select new Scroller(owner.Path, stored, node.Axis, value, overflow,
               ThumbRatio: thumb.Map(held => (overflow.Viewport - node.Axis.Of(held.Frame.Size)) switch {
                   > 0f and var travel => overflow.Max / travel,
                   _ => 0f,
               }).IfNone(1f),
               Step: owner.Style[LengthProperty.Spacing]) {
               Stops = from snap in node.Snap.ToSeq()
                       from child in pane.Children
                       select overflow.Clamped(node.Axis.Of(pane.Frame.Location + child.Frame.Location - owner.ContentBox.Location)
                           + node.Axis.Of(snap) * (node.Axis.Of(child.Frame.Size) - overflow.Viewport)),
               KeepsEnd = node.KeepsEnd,
               Reversed = reversed,
               Fades = (float.Min(fade, value), float.Min(fade, overflow.Max - value)),
           };

    internal static Seq<Key> KeyOf(LayoutNode scroll, View.Scroll node) => node.Follows.IfNone(scroll.Path);

    internal static HashMap<Seq<Key>, float> Anchored(HashMap<Seq<Key>, LayoutNode> existing, HashMap<Seq<Key>, SKRect> visible, LayoutNode root, HashMap<Seq<Key>, float> offsets)
        => offsets.IsEmpty || visible.IsEmpty || !root.HasTrait(NodeTrait.Scrolling) ? offsets
            : offsets.AddOrUpdateRange(toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Scrolls: HashMap<PhysicalAxis, Seq<Key>>()), static item => {
                HashMap<PhysicalAxis, Seq<Key>> scrolls = item.Node.View is View.Scroll scroll
                    ? item.Scrolls.AddOrUpdate(scroll.Axis, KeyOf(item.Node, scroll)) : item.Scrolls;
                return item.Node.Children.Filter(static child => child.HasTrait(NodeTrait.Listing)).Map(child => (child, scrolls));
            })).Choose(item =>
                from after in item.Node.Virtual
                from view in item.Node.View.Case<View.List>()
                from stored in item.Scrolls.Find(view.Axis)
                from current in offsets.Find(stored).Filter(static value => float.IsFinite(value) && value > 0f)
                from prior in existing.Find(item.Node.Path)
                from before in prior.Virtual
                where !ReferenceEquals(before, after) && before.Lines.Count > 0 && after.Lines.Count > 0
                from seen in visible.Find(item.Node.Path)
                let shown = prior.Flowed(seen, prior.Mirrors)
                let shift = after.Shifted(before, view.Axis.Of(shown.Location - prior.ContentBox.Location), view.Axis.Of(shown.Size), view.Anchor)
                where shift is not 0f
                select (Stored: stored, Offset: float.Max(0f, current + shift))).DistinctBy(static held => held.Stored));

    // --- [ARRANGEMENT]

    internal static LayoutNode Arranged(AvailableSpace available, View.Scroll scroll) {
        LayoutNode content = available.Layout.Members[0];
        LayoutNode pane = scroll.Axis == available.Along
            ? Layouts.Placed(available.Pass, content, available.Along, available.Start, float.Max(content.Basis(available.Along, float.PositiveInfinity), available.Space))
            : Layouts.Filled(available, content);
        Overflow overflow = Extent(available.Layout, pane, scroll.Axis);
        Seq<LayoutNode> members = [pane, Seated(available, scroll, available.Layout.Members[1], overflow)];
        return overflow.Max > 0f || (available.Along == PhysicalAxis.Horizontal && scroll.Axis == PhysicalAxis.Vertical)
            ? available.Layout.Shown(members) : available.Layout with { Members = members, Children = [pane] };
    }

    private static Overflow Extent(LayoutNode owner, LayoutNode pane, PhysicalAxis axis) {
        float frame = axis.Of(pane.Frame.Size);
        float content = pane.View is View.List list && list.Axis == axis
            ? pane.Virtual.Map(held => float.Max(frame, held.Lines.Total + 2f * pane.Inset)).IfNone(frame) : frame;
        return new(content, axis.Of(owner.ContentBox.Size));
    }

    private static LayoutNode Seated(AvailableSpace available, View.Scroll scroll, LayoutNode thumb, Overflow overflow) {
        float least = thumb.Basis(available.Along, float.PositiveInfinity);
        float length = overflow.Max switch {
            > 0f => float.Min(overflow.Viewport, float.Max(least, (float)((double)overflow.Viewport * overflow.Viewport / overflow.Content))),
            _ => 0f,
        };
        (float start, float extent) = scroll.Axis == available.Along ? (available.Start, length) : (available.Flowed(available.Start + available.Space - least, least), least);
        return Layouts.Placed(available.Pass, thumb, available.Along, start, extent);
    }
}
