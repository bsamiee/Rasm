using System.ComponentModel;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Places views in a way no other view does. Views under an equal rule keep their places, so a rule states what it reads as its own members")]
public abstract record LayoutRule {
    [Description("Size the rule takes, at this width where one is given")]
    public abstract SKSize Size(Option<float> width, Seq<MeasuredView> views);

    [Description("Frames in the order of the views, from the corner where reading starts. Views past the last frame are not shown")]
    public abstract Seq<SKRect> Frames(SKSize size, Seq<MeasuredView> views);
}

[Description("Room a view takes under a rule")]
public sealed record MeasuredView {
    private readonly LayoutPass _pass;
    private readonly LayoutNode _node;

    internal MeasuredView(LayoutPass pass, LayoutNode node) => (_pass, _node) = (pass, node);

    [Description("Size where nothing bounds the view")]
    public SKSize Natural {
        get {
            float width = _node.Basis(PhysicalAxis.Horizontal, float.PositiveInfinity);
            return new SKSize(width, HeightAt(width));
        }
    }

    public float LeastWidth => _node.MinimumWidth;

    public float HeightAt(float width) => Layouts.Placed(_pass, _node, PhysicalAxis.Horizontal, 0f, width).Basis(PhysicalAxis.Vertical, float.PositiveInfinity);
}
