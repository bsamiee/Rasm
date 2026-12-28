using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record LayoutRule {
    public abstract SKSize Size(Option<float> width, Seq<MeasuredView> views);

    public abstract Seq<SKRect> Frames(SKSize size, Seq<MeasuredView> views);
}

public sealed record MeasuredView {
    private readonly LayoutPass _pass;
    private readonly LayoutNode _node;

    internal MeasuredView(LayoutPass pass, LayoutNode node) => (_pass, _node) = (pass, node);

    public SKSize Natural {
        get {
            float width = _node.Basis(PhysicalAxis.Horizontal, float.PositiveInfinity);
            return new SKSize(width, HeightAt(width));
        }
    }

    public float LeastWidth => _node.MinimumWidth;

    public float HeightAt(float width) => Layouts.Placed(_pass, _node, PhysicalAxis.Horizontal, 0f, width).Basis(PhysicalAxis.Vertical, float.PositiveInfinity);
}
