using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Mounting;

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
         from node in toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Role.Composite ? [] : node.Children))
         let members = node.Role.Composite
             ? toSeq(SuperEnumerable.TraverseDepthFirst(node, static parent => parent.Children).Skip(1)).Filter(Focusable)
             : Seq<AccessibilityNode>()
         let stop = members.IsEmpty && Focusable(node) ? Seq(node) : members
         where !stop.IsEmpty
         select stop.Map(member => member with { Frame = NodePlace.Absolute(member.Frame, frame.Frame.Location) }).Strict()).Strict());

    private Seq<Seq<AccessibilityNode>> Stops => _stops.Value;

    internal Option<Seq<Key>> Entered(OpenedView view) => Stops.Choose(stop => Entry(stop.Filter(node => view.Holds(node.Path)), 1)).Head.Map(static node => node.Path);

    internal Option<Seq<Key>> Traversed(Stage stage, Option<Seq<Key>> focused, int sign)
        => from stop in focused.Bind(Holding).Map(at => at.Stop + sign).Match(
               Some: target => (stage.Window || !Docked) switch {
                   true => Stops.At(MathNet.Numerics.Euclid.Modulus(target, Stops.Count)),
                   false when target >= 0 && target < Stops.Count => Stops.At(target),
                   false => None,
               },
               None: () => sign > 0 ? Stops.Head : Stops.Last)
           from entry in Entry(stop, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward)
        => Holding(focused).Bind(at => {
            Seq<AccessibilityNode> stop = Stops[at.Stop];
            int count = stop.Count;
            int sign = toward.Sign;
            Option<Seq<Key>> Spatial(Seq<AccessibilityNode> nodes)
                => Toward(stop[at.Member].Frame, nodes.Filter(node => node.Path != focused).Map(static node => (node.Path, node.Frame)), toward);
            return count switch {
                1 => Spatial(Stops.Choose(other => Entry(other, sign))),
                _ when toward.Granularity == Granularity.Step => Spatial(stop) || Some(stop[MathNet.Numerics.Euclid.Modulus(at.Member + sign, count)].Path),
                _ => stop.At(int.Clamp(at.Member + sign * (toward.Granularity == Granularity.Page ? count / 2 : count), 0, count - 1))
                    .Filter(node => node.Path != focused).Map(static node => node.Path),
            };
        });

    internal static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward)
        => toSeq(candidates.Choose(candidate => Distance(origin, candidate.Frame, toward)
            .Map(distance => (candidate.Item, Distance: distance))).MinItemsBy(static held => held.Distance))
            .Head.Map(static held => held.Item);

    // --- [STOPS]

    private Option<(int Stop, int Member)> Holding(Seq<Key> path)
        => Stops.Choose((index, stop) => stop.FindIndex(node => node.Path == path) switch {
            >= 0 and var member => Some((Stop: index, Member: member)),
            _ => None,
        }).Head;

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
