using Rasm.UI.Editing;
using Rasm.UI.Layout;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Damage(Seq<SKRect> Areas) : Monoid<Damage> {
    public static Damage Empty { get; } = new(Seq<SKRect>());

    public Damage Combine(Damage rhs) => new(Areas + rhs.Areas);

    internal Damage Sampled(PaneTree tree) => new(Areas + tree.Sampling.Filter(glass => Areas.Exists(rect => rect.IntersectsWith(glass.Reach))).Map(static glass => glass.Bounds));

    internal static Option<SKRect> Extents(LayoutNode layout, NodePlace place)
        => Some(SKRect.Intersect(NodePlace.Absolute(layout.SubtreeBounds, place.Origin), place.Clip)).Filter(static reach => !reach.IsEmpty).Map(place.Transform.MapRect);

    internal static SKRect Painted(LayoutNode layout, NodePlace place) => place.Transform.MapRect(SKRect.Intersect(NodePlace.Absolute(layout.Painted, place.Origin), place.Clip));

    internal static Option<SKRect> Reached(PaneTree tree, Seq<Key> plot, LayoutNode fragment)
        => tree.At(plot).Bind(held => Extents(fragment, held.Place.Within(held.Layout, fragment, tree.Offsets)));
}
