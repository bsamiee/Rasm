using Rasm.Editing;
using Rasm.Editing.Fields;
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
    internal Seq<float> Stops { get; init; }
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
                .Map(stride => (Value + toward.Sign * stride, Stops.Filter(stop => toward.Sign * (stop - Value) > 0f)) switch {
                    (var target, { IsEmpty: true }) => target,
                    var (target, ahead) => ahead.MinBy(stop => MathF.Abs(stop - target)),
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
        return (scroll.Precise ? travel : travel * Step, Overflow.Max > 0f && travel is not 0f && (redirected || scroll.Along == Axis));
    }

    // --- [OFFSETS]

    internal static Option<Scroller> Of(LayoutNode owner, Option<LayoutNode> thumb, HashMap<Seq<Key>, float> offsets)
        => from node in owner.View.Case<View.Scroll>()
           let panes = Panes(owner).Strict()
           where !panes.IsEmpty
           let overflow = new Overflow(panes.Map(content => ScrollExtent(content, node.Axis)).Max(0f), node.Axis.Of(owner.ContentBox.Size))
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
               Stops = node.Snap.Map(snap => toSeq((from pane in panes
                                                    from child in pane.Children
                                                    select overflow.Clamped(node.Axis.Of(pane.Frame.Location + child.Frame.Location - owner.ContentBox.Location)
                                                        + node.Axis.Of(snap) * (node.Axis.Of(child.Frame.Size) - overflow.Viewport)))
                                                              .Distinct().Order()).Strict()).IfNone([]),
               KeepsEnd = node.KeepsEnd,
               Reversed = reversed,
               Fades = (float.Min(fade, value), float.Min(fade, overflow.Max - value)),
           };

    internal static Seq<LayoutNode> Panes(LayoutNode owner) => owner.Children.Filter(static child => !child.IsHandle);

    internal static Seq<Key> KeyOf(LayoutNode scroll, View.Scroll node) => node.Follows.IfNone(scroll.Path);

    internal static HashMap<Seq<Key>, float> Anchored(HashMap<Seq<Key>, LayoutNode> prior, LayoutNode root, HashMap<Seq<Key>, float> offsets)
        => offsets.IsEmpty || !root.HasTrait(NodeTrait.Listing) || !root.HasTrait(NodeTrait.Scrolling) ? offsets
            : toSeq(SuperEnumerable.TraverseDepthFirst((Node: root, Scroll: Option<(PhysicalAxis Axis, Seq<Key> Stored, float Viewport)>.None),
                static item => item.Node.Children.Filter(static child => child.HasTrait(NodeTrait.Listing)).Map(child => (child, item.Node.View.Case<View.Scroll>()
                    .Map(scroll => (scroll.Axis, Stored: KeyOf(item.Node, scroll), Viewport: scroll.Axis.Of(item.Node.ContentBox.Size))) || item.Scroll))))
                .Fold(offsets, (held, item) => (from view in item.Node.View.Case<View.List>()
                                                from scroll in item.Scroll.Filter(scroll => scroll.Axis == view.Axis)
                                                from before in prior.Find(item.Node.Path).Bind(static node => node.Virtual)
                                                from after in item.Node.Virtual
                                                where !ReferenceEquals(before, after)
                                                from current in held.Find(scroll.Stored).Filter(static value => float.IsFinite(value) && value > 0f)
                                                select held.SetItem(scroll.Stored, float.Max(0f, current + after.Shifted(before, current, scroll.Viewport, view.Anchor)))).IfNone(held));

    // --- [ARRANGEMENT]

    internal static LayoutNode Arranged(AvailableSpace available, View.Scroll scroll) {
        (Seq<LayoutNode> handles, Seq<LayoutNode> contents) = available.Layout.Members.Partition(static member => member.IsHandle);
        Seq<LayoutNode> panes = contents.Map(content => scroll.Axis == available.Along
            ? Layouts.Placed(available.Pass, content, available.Along, available.Start, float.Max(content.Basis(available.Along, float.PositiveInfinity), available.Space))
            : Layouts.Filled(available, content)).Strict();
        Overflow overflow = new(panes.Map(pane => ScrollExtent(pane, scroll.Axis)).Max(0f), scroll.Axis.Of(available.Layout.ContentBox.Size));
        Seq<LayoutNode> all = panes + handles.Map(thumb => Seated(available, scroll, thumb, overflow)).Strict();
        return available.Layout with {
            Members = all,
            Children = overflow.Max > 0f
            || (available.Along == PhysicalAxis.Horizontal && scroll.Axis == PhysicalAxis.Vertical) ? all : panes,
        };
    }

    private static float ScrollExtent(LayoutNode pane, PhysicalAxis axis) {
        float frame = axis.Of(pane.Frame.Size);
        return pane.View is View.List list && list.Axis == axis
            ? pane.Virtual.Map(held => float.Max(frame, held.Total + 2f * pane.Inset)).IfNone(frame) : frame;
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
