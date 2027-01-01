using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Focus(Seq<Key> Node) {
    internal bool Traversed { get; init; }
}

internal sealed class FocusOrder(Seq<PaneFrame> frames, HashMap<Key, AccessibilityTree> spoken) {
    private bool Docked { get; } = frames.Exists(static frame => frame.Plane == PanePlane.Docked);

    private Lazy<Seq<(SKPoint Origin, bool Docked, Seq<AccessibilityNode> Nodes)>> Stops => field ??= new(() =>
        (from frame in frames
         from tree in spoken.Find(frame.Pane).ToSeq()
         from root in tree.Roots
         from node in toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Role.Composite ? [] : node.Children))
         let members = node.Role.Composite
             ? toSeq(SuperEnumerable.TraverseDepthFirst(node, static parent => parent.Children).Skip(1)).Filter(static member => member.Focusable)
             : Seq<AccessibilityNode>()
         let stop = members.IsEmpty && node.Focusable ? Seq(node) : members
         where !stop.IsEmpty
         select (frame.Frame.Location, frame.Plane == PanePlane.Docked, stop.Strict())).Strict());

    private Lazy<HashMap<Seq<Key>, (int Stop, int Member)>> Positions => field ??= new(() =>
        toHashMap(Stops.Value.Map(static (stop, index) => stop.Nodes.Map((node, member) => (node.Path, (index, member)))).Flatten()
            .DistinctBy(static item => item.Path)));

    private bool Spans => Stops.Value.Exists(static stop => stop.Docked) && Stops.Value.Exists(static stop => !stop.Docked);

    internal Option<Seq<Key>> Entered(OpenedView view)
        => Stops.Value.Choose(stop => Entry(stop.Nodes.Filter(node => view.Holds(node.Path)), 1)).Head.Map(static node => node.Path);

    internal Option<Seq<Key>> Traversed(Stage stage, Option<Seq<Key>> focused, int sign)
        => from stop in focused.Bind(Positions.Value.Find).Map(at => at.Stop + sign).Match(
               Some: target => target switch {
                   _ when stage.Window || !Docked || (stage.PanelFloats && Spans) => Stops.Value.At(MathNet.Numerics.Euclid.Modulus(target, Stops.Value.Count)),
                   < 0 => None,
                   _ => Stops.Value.At(target),
               },
               None: () => sign > 0 ? Stops.Value.Head : Stops.Value.Last)
           from entry in Entry(stop.Nodes, sign)
           select entry.Path;

    internal Option<Seq<Key>> Toward(Seq<Key> focused, Bearing toward, ModifierConvention convention)
        => Positions.Value.Find(focused).Bind(at => {
            (SKPoint origin, _, Seq<AccessibilityNode> stop) = Stops.Value[at.Stop];
            int count = stop.Count;
            int sign = toward.Sign;
            return count switch {
                1 => Toward(NodePlace.Absolute(stop[0].Frame, origin), Stops.Value.Choose(other => Entry(other.Nodes, sign)
                    .Filter(node => node.Path != focused).Map(node => (node.Path, NodePlace.Absolute(node.Frame, other.Origin)))), toward, convention),
                _ when toward.Granularity == Granularity.Step => Toward(stop[at.Member].Frame, stop.Filter(node => node.Path != focused)
                    .Map(static node => (node.Path, node.Frame)), toward, convention) || Some(stop[MathNet.Numerics.Euclid.Modulus(at.Member + sign, count)].Path),
                _ => stop.At(int.Clamp(at.Member + sign * (toward.Granularity == Granularity.Page ? count / 2 : count), 0, count - 1))
                    .Filter(node => node.Path != focused).Map(static node => node.Path),
            };
        });

    internal static Option<Key> Toward(Key lead, Seq<(Key Key, SKRect Frame)> tiles, Bearing toward, LayoutNode owner)
        => tiles.Find(tile => tile.Key == lead).Bind(origin => Toward(origin.Frame, tiles.Filter(tile => tile.Key != lead), toward, owner.Cascade.Theme.Host.Modifiers));

    private static Option<T> Toward<T>(SKRect origin, Seq<(T Item, SKRect Frame)> candidates, Bearing toward, ModifierConvention convention)
        => candidates.Choose(candidate => Distance(origin, candidate.Frame, toward, convention).Map(distance => (Item: Some(candidate.Item), Distance: distance)))
            .DefaultIfEmpty().MinBy(static held => held.Distance).Item;

    private static Option<AccessibilityNode> Entry(Seq<AccessibilityNode> stop, int sign)
        => stop.Find(static node => node.Selected) || (sign > 0 ? stop.Head : stop.Last);

    private static Option<float> Distance(SKRect origin, SKRect candidate, Bearing toward, ModifierConvention convention) {
        SKRect Facing(SKRect rect)
            => new SKRect(toward.Sign * toward.Along.Of(rect.Location), toward.Along.Cross.Of(rect.Location),
                toward.Sign * toward.Along.End(rect), toward.Along.Cross.End(rect)).Standardized;
        (SKRect exit, SKRect entry) = (Facing(origin), Facing(candidate));
        (float alignment, float horizontal, float vertical) = convention.NavigationWeights;
        float overlap = float.Min(exit.Right, entry.Right) - float.Max(exit.Left, entry.Left);
        float aligned = float.Min(exit.Bottom, entry.Bottom) - float.Max(exit.Top, entry.Top);
        float gap = float.Max(0f, -aligned);
        float ahead = float.Hypot(float.Max(0f, entry.Left - exit.Right), gap);
        return (entry.Left >= exit.Right || (entry.Left >= exit.Left && entry.Right > exit.Right && aligned > 0f), aligned) switch {
            (false, _) => None,
            (true, > 0f) => Some(ahead - alignment * float.Min(aligned / exit.Height, 1f) - float.Sqrt(float.Max(0f, overlap) * aligned)),
            (true, _) => Some(ahead + (gap + exit.Height / 2f) * toward.Along.Map(horizontal: horizontal, vertical: vertical)),
        };
    }
}
