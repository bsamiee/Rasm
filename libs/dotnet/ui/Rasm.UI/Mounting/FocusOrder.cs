using MathNet.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Focus(Seq<Key> Node, bool Traversed);

internal sealed record FocusOrder(Seq<Seq<AccessibilityNode>> Stops) {

    // --- [CONSTANTS]

    private const float AlignWeight = 5f;
    private const float HorizontalOrthogonalWeight = 30f;
    private const float VerticalOrthogonalWeight = 2f;

    // --- [ORDER]

    internal static FocusOrder Of(Seq<(PaneFrame Frame, AccessibilityTree Tree)> panes)
        => new(panes.Bind(static pane => pane.Tree.Roots.Bind(Stopped).Map(stop => stop.Map(node => node with { Frame = SKRect.Create(node.Frame.Location + pane.Frame.Frame.Location, node.Frame.Size) }))).Strict());

    internal Option<Seq<Key>> Traversed(Option<Seq<Key>> focused, int sign, bool cycles)
        => from target in focused.Bind(Holding).Map(index => index + sign)
                         | (Stops.IsEmpty, sign) switch {
                             (true, _) => None,
                             (false, > 0) => Some(0),
                             (false, _) => Some(Stops.Count - 1),
                         }
           where cycles || (target >= 0 && target < Stops.Count)
           from stop in Stops.At(Euclid.Modulus(target, Stops.Count))
           from entry in Entry(stop, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => from index in Holding(focused)
           from origin in Stops[index].Find(node => node.Path == focused)
           let candidates = Stops.Map((stop, at) => (at == index) switch {
               true => stop.Filter(node => node.Path != focused),
               false => Entry(stop, toward.Sign).ToSeq(),
           }).Flatten()
           from target in Toward(origin.Frame, candidates.Map(static node => (node.Path, node.Frame)), toward)
           select target;

    internal static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward)
        => toSeq(candidates.Choose(candidate => Distance(origin, candidate.Frame, toward).Map(distance => (candidate.Item, Distance: distance))).MinItemsBy(static held => held.Distance))
            .Head.Map(static held => held.Item);

    // --- [STOPS]

    private Option<int> Holding(Seq<Key> path)
        => Stops.FindIndex(stop => stop.Exists(node => node.Path == path)) switch {
            >= 0 and var index => Some(index),
            _ => None,
        };

    private static Option<AccessibilityNode> Entry(Seq<AccessibilityNode> stop, int sign)
        => stop.Find(static node => node.Phase.Has(StyleState.Chosen)) || sign switch {
            > 0 => stop.Head,
            _ => stop.Last,
        };

    private static Seq<Seq<AccessibilityNode>> Stopped(AccessibilityNode node)
        => node.Role.Composite switch {
            true => (AccessibilityTree.Empty with { Roots = node.Children }).Flattened.Filter(Focusable) switch {
                { IsEmpty: true } when Focusable(node) => [[node]],
                { IsEmpty: true } => [],
                var members => [members],
            },
            false => Focusable(node) switch {
                true => [[node], .. node.Children.Bind(Stopped)],
                false => node.Children.Bind(Stopped),
            },
        };

    private static bool Focusable(AccessibilityNode node) => !node.Phase.Has(StyleState.Disabled) && !node.Actions.IsEmpty;

    private static Option<float> Distance(SKRect origin, SKRect candidate, Bearing toward) {
        SKRect Facing(SKRect rect)
            => new SKRect(toward.Sign * toward.Along.Of(rect.Location), toward.Along.Cross.Of(rect.Location), toward.Sign * toward.Along.End(rect), toward.Along.Cross.End(rect)).Standardized;
        (SKRect exit, SKRect entry) = (Facing(origin), Facing(candidate));
        float overlap = float.Min(exit.Right, entry.Right) - float.Max(exit.Left, entry.Left);
        float aligned = float.Min(exit.Bottom, entry.Bottom) - float.Max(exit.Top, entry.Top);
        float gap = float.Max(0f, float.Max(entry.Top - exit.Bottom, exit.Top - entry.Bottom));
        float weight = toward.Along.Map(horizontal: HorizontalOrthogonalWeight, vertical: VerticalOrthogonalWeight);
        float ahead = float.Hypot(float.Max(0f, entry.Left - exit.Right), gap);
        return (Ahead: entry.Left >= exit.Right || (entry.Left >= exit.Left && entry.Right > exit.Right && aligned > 0f), Aligned: aligned, Overlap: overlap) switch {
            (false, _, _) => None,
            (true, > 0f, > 0f) => Some(ahead + gap * weight - AlignWeight * float.Min(aligned / exit.Height, 1f) - MathF.Sqrt(overlap * aligned)),
            (true, > 0f, _) => Some(ahead + gap * weight - AlignWeight * float.Min(aligned / exit.Height, 1f)),
            (true, _, _) => Some(ahead + (gap + exit.Height / 2f) * weight),
        };
    }
}
