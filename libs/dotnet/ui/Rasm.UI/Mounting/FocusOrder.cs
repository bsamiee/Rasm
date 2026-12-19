using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Focus(Seq<Key> Node) {
    internal bool Traversed { get; init; }
}

internal sealed class FocusOrder(Seq<PaneFrame> frames, HashMap<Key, AccessibilityTree> spoken) {

    // --- [CONSTANTS]

    private const float AlignWeight = 5f;

    // --- [ORDER]

    private bool Docked { get; } = frames.Exists(static frame => frame.Plane == PanePlane.Docked);

    private readonly Lazy<Seq<Seq<AccessibilityNode>>> _stops = new(() =>
        (from frame in frames
         from tree in spoken.Find(frame.Pane).ToSeq()
         from root in tree.Roots
         from stop in Stopped(root)
         select stop.Map(node => node with { Frame = NodePlace.Absolute(node.Frame, frame.Frame.Location) }).Strict()).Strict());

    private Seq<Seq<AccessibilityNode>> Stops => _stops.Value;

    internal Option<Seq<Key>> Entered(OpenedView view) => Stops.Find(stop => stop.Exists(node => view.Holds(node.Path))).Bind(static stop => Entry(stop, 1)).Map(static node => node.Path);

    internal Option<Seq<Key>> Traversed(Stage stage, Option<Seq<Key>> focused, int sign)
        => from stop in focused.Bind(Holding).Map(index => index + sign).Match(
               Some: target => (stage.Window || !Docked) switch {
                   true => Stops.At(MathNet.Numerics.Euclid.Modulus(target, Stops.Count)),
                   false when target >= 0 && target < Stops.Count => Stops.At(target),
                   false => None,
               },
               None: () => sign > 0 ? Stops.Head : Stops.Last)
           from entry in Entry(stop, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => from index in Holding(focused)
           let stop = Stops[index]
           from origin in stop.Find(node => node.Path == focused)
           from target in stop.Count > 1
               ? Roving(stop, origin, toward)
               : Toward(origin.Frame, Stops.Map((other, at) => (at == index) switch {
                   true => Seq<AccessibilityNode>(),
                   false => Entry(other, toward.Sign).ToSeq(),
               }).Flatten().Map(static node => (node.Path, node.Frame)), toward)
           select target;

    internal static Option<Seq<Key>> Roving(Seq<AccessibilityNode> stop, AccessibilityNode origin, Bearing toward)
        => toward.Granularity.Switch(
            (Stop: stop, Origin: origin, Toward: toward),
            end: static held => (held.Toward.Sign < 0 ? held.Stop.Head : held.Stop.Last)
                .Filter(node => node.Path != held.Origin.Path)
                .Map(static node => node.Path),
            page: static held => held.Stop.FindIndex(node => node.Path == held.Origin.Path) switch {
                >= 0 and var at => held.Stop.At(int.Clamp(at + held.Toward.Sign * int.Max(1, held.Stop.Count / 2), 0, held.Stop.Count - 1))
                    .Filter(node => node.Path != held.Origin.Path)
                    .Map(static node => node.Path),
                _ => None,
            },
            step: static held => Toward(held.Origin.Frame, held.Stop.Filter(node => node.Path != held.Origin.Path)
                    .Map(static node => (node.Path, node.Frame)), held.Toward)
                || (held.Stop.FindIndex(node => node.Path == held.Origin.Path) switch {
                    >= 0 and var at => held.Stop.At(MathNet.Numerics.Euclid.Modulus(at + held.Toward.Sign, held.Stop.Count))
                        .Filter(node => node.Path != held.Origin.Path)
                        .Map(static node => node.Path),
                    _ => None,
                }));

    internal static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward)
        => toSeq(candidates.Choose(candidate => Distance(origin, candidate.Frame, toward)
            .Map(distance => (candidate.Item, Distance: distance))).MinItemsBy(static held => held.Distance))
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
            => new SKRect(toward.Sign * toward.Along.Of(rect.Location), toward.Along.Cross.Of(rect.Location),
                toward.Sign * toward.Along.End(rect), toward.Along.Cross.End(rect)).Standardized;
        (SKRect exit, SKRect entry) = (Facing(origin), Facing(candidate));
        float overlap = float.Min(exit.Right, entry.Right) - float.Max(exit.Left, entry.Left);
        float aligned = float.Min(exit.Bottom, entry.Bottom) - float.Max(exit.Top, entry.Top);
        float gap = float.Max(0f, -aligned);
        float ahead = float.Hypot(float.Max(0f, entry.Left - exit.Right), gap);
        return (entry.Left >= exit.Right || (entry.Left >= exit.Left && entry.Right > exit.Right && aligned > 0f), aligned) switch {
            (false, _) => None,
            (true, > 0f) => Some(ahead - AlignWeight * float.Min(aligned / exit.Height, 1f) - float.Sqrt(float.Max(0f, overlap) * aligned)),
            (true, _) => Some(ahead + (gap + exit.Height / 2f) * toward.Along.Map(horizontal: 30f, vertical: 2f)),
        };
    }
}
