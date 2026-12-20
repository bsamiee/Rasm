using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Layout;

public sealed class ProjectedCard {
    private readonly SKSize _plane;
    private readonly SKMatrix _transform;

    private ProjectedCard(SKSize plane, SKSize size, SKMatrix transform)
        => (_plane, Size, _transform) = (plane, size, transform);

    public SKSize Size { get; }

    public static Option<ProjectedCard> Fit(Factor aspect, SKMatrix tilt, SKSize available) {
        float ratio = (float)aspect;
        SKSize unit = new(float.Min(ratio, 1f), float.Min(1f / ratio, 1f));
        SKRect plane = SKRect.Create(-unit.Width / 2f, -unit.Height / 2f, unit.Width, unit.Height);
        float depth = tilt.Persp2 - (float.Abs(tilt.Persp0) * unit.Width + float.Abs(tilt.Persp1) * unit.Height) / 2f;
        return depth > 0f && tilt.IsInvertible
            && tilt.MapRect(plane) is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity } projected
            && float.Min(available.Width / projected.Width, available.Height / projected.Height) is > 0f and < float.PositiveInfinity and var scale
            ? Some(new ProjectedCard(new SKSize(unit.Width * scale, unit.Height * scale),
                new SKSize(projected.Width * scale, projected.Height * scale),
                tilt.PreConcat(SKMatrix.CreateScale(1f / scale, 1f / scale)).PostConcat(
                    SKMatrix.CreateScaleTranslation(scale, scale, -projected.MidX * scale, -projected.MidY * scale))))
            : None;
    }

    public View.Layers Drawn(View card, float lift = 0f, SKSize inset = default)
        => new(new View.Layers(), new View.Layers(card) {
            BoxSizing = Fixed(_plane),
            Style = Look.None with { Transform = _transform.PostConcat(SKMatrix.CreateTranslation(0f, -lift)) },
        }) {
            Align = UnitPoint.Center,
            BoxSizing = Fixed(new SKSize(Size.Width + 2f * inset.Width, Size.Height + 2f * inset.Height)),
        };

    private static BoxSizing Fixed(SKSize size) => new(FixedAxis(size.Width), FixedAxis(size.Height));

    private static Sizing.Fixed FixedAxis(float points) {
        Metric length = new Metric.Points(points);
        return new Sizing.Fixed(length) { Limits = new Limits(length, None) };
    }
}
