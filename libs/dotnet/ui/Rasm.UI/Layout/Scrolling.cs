using Rasm.UI.Editing;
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
    internal (float Start, float End) Fades { get; init; }

    internal float Thumb
        => ThumbRatio switch {
            > 0f => Value / ThumbRatio,
            _ => 0f,
        };

    internal float Held(float value)
        => (KeepsEnd, value - Overflow.Max) switch {
            (true, >= 0f) => float.PositiveInfinity,
            _ => value,
        };

    internal Option<float> Navigated(Bearing toward)
        => toward.Along == Axis
            ? Some(toward.Granularity.Distance(Step, Overflow.Viewport)
                .Map(stride => (Value + toward.Sign * stride, Stops.Filter(stop => toward.Sign * (stop - Value) > 0f)) switch {
                    (var target, { IsEmpty: true }) => target,
                    var (target, ahead) => ahead.MinBy(stop => MathF.Abs(stop - target)),
                })
                .IfNone(() => toward.Sign switch {
                    < 0 => 0f,
                    _ => Overflow.Max,
                }))
            : None;

    internal float Revealing(SKRect viewport, SKRect target)
        => Overflow.Clamped(Value + (Axis.Of(target.Location) - Axis.Of(viewport.Location), Axis.End(target) - Axis.End(viewport)) switch {
            ( <= 0f, >= 0f) => 0f,
            ( < 0f and var low, _) => low,
            (var low, > 0f and var high) => float.Min(high, low),
            _ => 0f,
        }) - Value;

    internal (float Distance, bool Eligible) Movement(Gesture.Scroll scroll) {
        float along = Axis.Of(scroll.Delta);
        float across = Axis.Cross.Of(scroll.Delta);
        bool wheel = Axis == PhysicalAxis.Horizontal && along is 0f;
        float travel = wheel ? across : along;
        return (scroll.Precise ? travel : travel * Step, Overflow.Max > 0f && (wheel || float.Abs(along) >= float.Abs(across)));
    }

    // --- [OFFSETS]

    internal static Option<Scroller> Of(LayoutNode owner, Option<LayoutNode> thumb, HashMap<Seq<Key>, float> offsets)
        => from node in owner.View.Case<View.Scroll>()
           let panes = Panes(owner).Strict()
           where !panes.IsEmpty
           let overflow = new Overflow(panes.Map(content => node.Axis.Of(content.Frame.Size)).Max(0f), node.Axis.Of(owner.ContentBox.Size))
           let stored = KeyOf(owner, node)
           let value = overflow.Clamped(offsets.Find(stored).IfNone(node.KeepsEnd ? float.PositiveInfinity : 0f))
           let fade = owner.Style[StyleLength.EdgeFade]
           select new Scroller(owner.Path, stored, node.Axis, value, overflow,
               ThumbRatio: thumb.Map(held => (overflow.Viewport - node.Axis.Of(held.Frame.Size)) switch {
                   > 0f and var travel => overflow.Max / travel,
                   _ => 0f,
               }).IfNone(1f),
               Step: owner.Style[StyleLength.Spacing]) {
               Stops = node.Snap.Map(snap => toSeq((from pane in panes
                                                    from child in pane.Children
                                                    select overflow.Clamped(node.Axis.Of(pane.Frame.Location + child.Frame.Location - owner.ContentBox.Location)
                                                        + node.Axis.Of(snap) * (node.Axis.Of(child.Frame.Size) - overflow.Viewport)))
                                                              .Distinct().Order()).Strict()).IfNone([]),
               KeepsEnd = node.KeepsEnd,
               Fades = (float.Min(fade, value), float.Min(fade, overflow.Max - value)),
           };

    internal static Seq<LayoutNode> Panes(LayoutNode owner) => owner.Children.Filter(static child => !child.IsHandle);

    internal static Seq<Key> KeyOf(LayoutNode scroll, View.Scroll node) => node.Follows.IfNone(scroll.Path);

    // --- [ARRANGEMENT]

    internal static LayoutNode Arranged(AvailableSpace available, View.Scroll scroll) {
        (Seq<LayoutNode> handles, Seq<LayoutNode> contents) = available.Layout.Members.Partition(static member => member.IsHandle);
        Seq<LayoutNode> panes = contents.Map(content => scroll.Axis == available.Along
            ? Layouts.Placed(available.Pass, content, available.Along, available.Start, float.Max(Layouts.Basis(content, available.Along, float.PositiveInfinity), available.Space))
            : Layouts.Filled(available, content)).Strict();
        Overflow overflow = new(panes.Map(pane => scroll.Axis.Of(pane.Frame.Size)).Max(0f), scroll.Axis.Of(available.Layout.ContentBox.Size));
        Seq<LayoutNode> all = panes + handles.Map(thumb => Seated(available, scroll, thumb, overflow)).Strict();
        return available.Layout with {
            Members = all,
            Children = overflow.Max > 0f
            || (available.Along == PhysicalAxis.Horizontal && scroll.Axis == PhysicalAxis.Vertical) ? all : panes,
        };
    }

    private static LayoutNode Seated(AvailableSpace available, View.Scroll scroll, LayoutNode thumb, Overflow overflow) {
        float least = Layouts.Basis(thumb, available.Along, float.PositiveInfinity);
        float length = overflow.Max switch {
            > 0f => float.Min(overflow.Viewport, float.Max(least, overflow.Viewport * overflow.Viewport / overflow.Content)),
            _ => 0f,
        };
        (float start, float extent) = scroll.Axis == available.Along ? (available.Start, length) : (available.Flowed(available.Start + available.Space - least, least), least);
        return Layouts.Placed(available.Pass, thumb, available.Along, start, extent);
    }
}
