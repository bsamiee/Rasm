using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ProjectedCard {
    private readonly SKSize _plane;
    private readonly SKMatrix _transform;

    public SKSize Size { get; }

    private ProjectedCard(SKSize plane, SKSize size, SKMatrix transform)
        => (_plane, Size, _transform) = (plane, size, transform);

    public static Option<ProjectedCard> Fit(Factor aspect, SKMatrix tilt, SKSize available) {
        float ratio = (float)aspect;
        SKSize unit = new(float.Min(ratio, 1f), float.Min(1f / ratio, 1f));
        SKRect plane = SKRect.Create(-unit.Width / 2f, -unit.Height / 2f, unit.Width, unit.Height);
        SKMatrix projection = tilt.Normalized;
        double depth = 1d - (double.Abs(projection.Persp0) * unit.Width + double.Abs(projection.Persp1) * unit.Height) / 2d;
        return depth > 0d && projection.IsInvertible
            && projection.MapRect(plane) is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity } projected
            && (float)double.Min((double)available.Width / projected.Width, (double)available.Height / projected.Height) is > 0f and < float.PositiveInfinity and var scale
            && 1f / scale is < float.PositiveInfinity and var reverse
            && Centered(projected.Left, projected.Right, scale) is > float.NegativeInfinity and < float.PositiveInfinity and var x
            && Centered(projected.Top, projected.Bottom, scale) is > float.NegativeInfinity and < float.PositiveInfinity and var y
            ? Some(new ProjectedCard(new SKSize(unit.Width * scale, unit.Height * scale), new SKSize(projected.Width * scale, projected.Height * scale),
                projection.PreConcat(SKMatrix.CreateScale(reverse, reverse)).PostConcat(SKMatrix.CreateScaleTranslation(scale, scale, x, y))))
            : None;

        static float Centered(float low, float high, float scale) => (float)(-((double)low + high) * scale / 2d);
    }

    public View.Layers Drawn(View card, float lift = 0f, SKSize inset = default)
        => new(View.Empty, new View.Layers(card) {
            BoxSizing = BoxSizing.Fixed(_plane),
            Style = ElementStyle.None with { Transform = _transform.PostConcat(SKMatrix.CreateTranslation(0f, -(float.IsFinite(lift) ? lift : 0f))) },
        }) {
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Fixed(new SKSize(
                Size.Width + 2f * (float.IsFinite(inset.Width) ? float.Max(0f, inset.Width) : 0f),
                Size.Height + 2f * (float.IsFinite(inset.Height) ? float.Max(0f, inset.Height) : 0f))),
        };
}
