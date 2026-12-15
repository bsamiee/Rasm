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
        => from target in focused.Bind(focus => Stops.FindIndex(stop => stop.Exists(node => node.Path == focus)) switch {
            >= 0 and var index => Some(index + sign),
            _ => None,
        })
               | (Stops.IsEmpty, sign) switch {
                   (true, _) => None,
                   (false, > 0) => Some(0),
                   (false, _) => Some(Stops.Count - 1),
               }
           where cycles || (target >= 0 && target < Stops.Count)
           from stop in Stops.At(Euclid.Modulus(target, Stops.Count))
           from entry in stop.Find(static node => node.Phase.Has(StyleState.Chosen)) | (sign > 0 ? stop.Head : stop.Last)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => from stop in Stops.Find(stop => stop.Exists(node => node.Path == focused))
           from origin in stop.Find(node => node.Path == focused)
           from target in toSeq(stop.Filter(node => node.Path != focused).Choose(node => Distance(origin.Frame, node.Frame, toward).Map(distance => (Node: node, Distance: distance)))
                   .MinItemsBy(static held => held.Distance))
               .Head
           select target.Node.Path;

    // --- [STOPS]

    private static Seq<Seq<AccessibilityNode>> Stopped(AccessibilityNode node)
        => node.Role.Composite switch {
            true => new AccessibilityTree(node.Children).Flattened.Filter(Focusable) switch {
                { IsEmpty: true } when Focusable(node) => [[node]],
                { IsEmpty: true } => [],
                var members => [members],
            },
            false => (Focusable(node) ? Seq<Seq<AccessibilityNode>>([node]) : []) + node.Children.Bind(Stopped),
        };

    private static bool Focusable(AccessibilityNode node) => !node.Phase.Has(StyleState.Disabled) && !node.Actions.IsEmpty;

    private static Option<float> Distance(SKRect origin, SKRect candidate, Bearing toward) {
        SKRect Facing(SKRect rect)
            => new SKRect(toward.Sign * toward.Along.Of(rect.Location), toward.Along.Cross.Of(rect.Location), toward.Sign * toward.Along.End(rect), toward.Along.Cross.End(rect)).Standardized;
        (SKRect exit, SKRect entry) = (Facing(origin), Facing(candidate));
        float overlap = float.Min(exit.Right, entry.Right) - float.Max(exit.Left, entry.Left);
        float aligned = float.Min(exit.Bottom, entry.Bottom) - float.Max(exit.Top, entry.Top);
        float gap = float.Max(0f, float.Max(entry.Top - exit.Bottom, exit.Top - entry.Bottom));
        return (entry.Left >= exit.Right || (entry.Left >= exit.Left && entry.Right > exit.Right && aligned > 0f)) switch {
            true => Some(float.Hypot(float.Max(0f, entry.Left - exit.Right), gap)
                + (gap + (aligned > 0f ? 0f : exit.Height / 2f)) * toward.Along.Map(horizontal: HorizontalOrthogonalWeight, vertical: VerticalOrthogonalWeight)
                - (aligned > 0f ? AlignWeight * float.Min(aligned / exit.Height, 1f) : 0f)
                - (overlap > 0f && aligned > 0f ? MathF.Sqrt(overlap * aligned) : 0f)),
            false => None,
        };
    }
}
