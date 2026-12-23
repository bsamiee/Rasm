using System.Collections.Concurrent;
using System.Numerics;
using Rasm.Skia.Editing;
using Rasm.Skia.Plotting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record NodePlace(SKPoint Origin, SKRect Clip, Option<PlotFrame> Plot) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    internal SKMatrix Transform { get; init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal static NodePlace Root(LayoutNode layout, SKRect window) => new NodePlace(SKPoint.Empty, window, None).Turned(layout);

    internal static SKRect Absolute(SKRect frame, SKPoint origin) => new(frame.Left + origin.X, frame.Top + origin.Y, frame.Right + origin.X, frame.Bottom + origin.Y);

    internal Option<SKPoint> Local(SKPoint at) => _inverse.Map(held => held.MapPoint(at));

    internal Option<PlotFrame> Plotted(LayoutNode layout) => layout.Plotted(Absolute(layout.Frame, Origin).Location) | Plot;

    internal NodePlace Within(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets) {
        SKRect frame = Absolute(parent.Frame, Origin);
        SKPoint origin = frame.Location + Scroller.Of(parent, child.IsHandle ? Some(child) : None, offsets)
            .Map(scroller => (SKPoint)scroller.Axis.With(Vector2.Zero, child.IsHandle ? scroller.Thumb : -scroller.Value)).IfNone(SKPoint.Empty);
        SKRect clip = !parent.Clips(child.View) ? Clip
            : SKRect.Intersect(Clip, frame) is { Width: > 0f, Height: > 0f } clipped ? clipped : SKRect.Empty;
        return (this with { Origin = origin + parent.Stuck(child, origin, Clip), Clip = clip, Plot = Plotted(parent) }).Turned(child);
    }

    private NodePlace Turned(LayoutNode layout)
        => layout.View.Style.Transform.Map(turn => this with { Transform = Transform.PreConcat(layout.Turned(turn, Absolute(layout.Frame, Origin).Location)) }).IfNone(this);
}

internal sealed class Placements(HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, float> offsets, SKRect window) {
    private readonly ConcurrentDictionary<Seq<Key>, PlacedNode> _found = new();

    internal Option<PlacedNode> At(Seq<Key> path)
        => index.Find(path).Map(layout => _found.GetOrAdd(path, static (key, held) => held.Owner.At(key.Init)
            .Map(parent => parent.Within(held.Node, held.Offsets)).IfNone(() => new PlacedNode(held.Node, NodePlace.Root(held.Node, held.Window))),
            (Owner: this, Node: layout, Offsets: offsets, Window: window)));

    internal Option<NodePlace> Find(Seq<Key> path) => At(path).Map(static placed => placed.Place);

    internal Option<SKRect> Frame(Seq<Key> path) => At(path).Map(static placed => placed.Place.Transform.MapRect(placed.Frame));

    internal Seq<PlacedNode> PaintOrder(LayoutNode root)
        => At(root.Path).Filter(static placed => placed.Layout.Visible).ToSeq()
            .Bind(placed => toSeq(SuperEnumerable.TraverseDepthFirst(placed, parent => parent.Layout.PaintOrder
                .Filter(static child => child.Visible).Map(child => _found.GetOrAdd(child.Path, static (_, state) => state.Parent.Within(state.Child, state.Offsets),
                    (Parent: parent, Child: child, Offsets: offsets))))));
}

internal sealed record PlacedNode(LayoutNode Layout, NodePlace Place) {
    internal RoleStyle Style { get; init; } = Layout.Style;

    internal SKRect Frame { get; init; } = NodePlace.Absolute(Layout.Frame, Place.Origin);

    internal PlacedNode Within(LayoutNode child, HashMap<Seq<Key>, float> offsets)
        => new(child, Place.Within(Layout, child, offsets));
}
