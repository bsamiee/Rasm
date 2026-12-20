using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Focus(Seq<Key> Node) {
    internal bool Traversed { get; init; }
}

internal sealed class FocusOrder(Seq<PaneFrame> frames, HashMap<Key, AccessibilityTree> spoken) {

    // --- [CONSTANTS]

    private const float AlignWeight = 5f;

    // --- [ORDER]

    private bool Docked { get; } = frames.Exists(static frame => frame.Plane == PanePlane.Docked);

    private Lazy<Seq<(SKPoint Origin, Seq<AccessibilityNode> Nodes)>> Stops => field ??= new(() =>
        (from frame in frames
         from tree in spoken.Find(frame.Pane).ToSeq()
         from root in tree.Roots
         from node in toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Role.Composite ? [] : node.Children))
         let members = node.Role.Composite
             ? toSeq(SuperEnumerable.TraverseDepthFirst(node, static parent => parent.Children).Skip(1)).Filter(Focusable)
             : Seq<AccessibilityNode>()
         let stop = members.IsEmpty && Focusable(node) ? Seq(node) : members
         where !stop.IsEmpty
         select (frame.Frame.Location, stop.Strict())).Strict());

    private Lazy<HashMap<Seq<Key>, (int Stop, int Member)>> Positions => field ??= new(() =>
        toHashMap(Stops.Value.Map(static (stop, index) => stop.Nodes.Map((node, member) => (node.Path, (index, member)))).Bind(static nodes => nodes)
            .DistinctBy(static item => item.Path)));

    internal Option<Seq<Key>> Entered(OpenedView view)
        => Stops.Value.Choose(stop => Entry(stop.Nodes.Filter(node => view.Holds(node.Path)), 1)).Head.Map(static node => node.Path);

    internal Option<Seq<Key>> Traversed(Stage stage, Option<Seq<Key>> focused, int sign)
        => from stop in focused.Bind(Positions.Value.Find).Map(at => at.Stop + sign).Match(
               Some: target => (stage.Window || !Docked) switch {
                   true => Stops.Value.At(MathNet.Numerics.Euclid.Modulus(target, Stops.Value.Count)),
                   false => Stops.Value.At(target),
               },
               None: () => sign > 0 ? Stops.Value.Head : Stops.Value.Last)
           from entry in Entry(stop.Nodes, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => Positions.Value.Find(focused).Bind(at => {
            (SKPoint origin, Seq<AccessibilityNode> stop) = Stops.Value[at.Stop];
            int count = stop.Count;
            int sign = toward.Sign;
            return count switch {
                1 => Toward(NodePlace.Absolute(stop[0].Frame, origin), Stops.Value.Choose(other => Entry(other.Nodes, sign)
                    .Filter(node => node.Path != focused).Map(node => (node.Path, NodePlace.Absolute(node.Frame, other.Origin)))), toward),
                _ when toward.Granularity == Granularity.Step => Toward(stop[at.Member].Frame, stop.Filter(node => node.Path != focused)
                    .Map(static node => (node.Path, node.Frame)), toward) || Some(stop[MathNet.Numerics.Euclid.Modulus(at.Member + sign, count)].Path),
                _ => stop.At(int.Clamp(at.Member + sign * (toward.Granularity == Granularity.Page ? count / 2 : count), 0, count - 1))
                    .Filter(node => node.Path != focused).Map(static node => node.Path),
            };
        });

    internal static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward)
        => toSeq(candidates.Choose(candidate => Distance(origin, candidate.Frame, toward)
            .Map(distance => (candidate.Item, Distance: distance))).MinItemsBy(static held => held.Distance))
            .Head.Map(static held => held.Item);

    // --- [STOPS]

    private static Option<AccessibilityNode> Entry(Seq<AccessibilityNode> stop, int sign)
        => stop.Find(static node => node.Selected) || sign switch {
            > 0 => stop.Head,
            _ => stop.Last,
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
