using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia;

public sealed record ImageRules {
    public ImageFit Fit { get; init; } = ImageFit.Stretch;
    public Factor Density { get; init; } = Factor.Unit;
    public ImageRendering Rendering { get; init; } = ImageRendering.Auto;
    public Option<ColorRamp> Scale { get; init; }
    public Option<SKRect> Source { get; init; }
    public Option<SKSize> Footprint { get; init; }
    public FootprintPolicy FootprintPolicy { get; init; } = new FootprintPolicy.Exact();
}

public closed record FootprintPolicy {
    public Option<SKSizeI> IntrinsicLimit { get; init; }
    public Option<SKSizeI> Budget { get; init; }
    public float Overshoot { get; init; } = 1f;

    public sealed record Exact : FootprintPolicy;

    public sealed record Bucketed(int Step = 64) : FootprintPolicy {
        internal const float DefaultGrowth = 1.25f;

        public float GrowthFactor { get; init; } = DefaultGrowth;
    }

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, Option<ImageFit> fit = default, Option<SKSizeI> sourcePixels = default)
        => float.IsFinite(targetPoints.Width) && float.IsFinite(targetPoints.Height) && targetPoints is { Width: > 0f, Height: > 0f }
            ? Pixels(targetPoints, Scale(scale), fit.IfNone(ImageFit.Stretch), sourcePixels.Filter(Positive) || IntrinsicLimit.Filter(Positive))
            : SKSizeI.Empty;

    public SKSize LogicalFootprint(SKSize targetPoints, float scale, Option<ImageFit> fit = default, Option<SKSizeI> sourcePixels = default) {
        SKSizeI pixels = ResolvePixels(targetPoints, scale, fit, sourcePixels);
        return new SKSize(pixels.Width / Scale(scale), pixels.Height / Scale(scale));
    }

    private SKSizeI Pixels(SKSize target, double scale, ImageFit fit, Option<SKSizeI> reference) {
        SKSize fitted = reference.Map(size => fit.Fitted(SKRect.Create(target), new SKSize(size.Width, size.Height)).Size).IfNone(target);
        return fitted is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
            ? Sized(fitted.Width, fitted.Height)
            : SKSizeI.Empty;

        SKSizeI Sized(double width, double height) {
            double density = scale * (float.IsFinite(Overshoot) ? float.Max(1f, Overshoot) : 1f);
            double factor = density * (this is Bucketed bucket ? Bucket(double.Max(width, height) * density, bucket) : 1d);
            double bounded = Seq(IntrinsicLimit, Budget).Somes().Filter(Positive).Fold(factor, (limit, size) =>
                double.Min(limit, double.Min(size.Width / width, size.Height / height)));
            return new SKSizeI(Bounded(width * bounded), Bounded(height * bounded));
        }
    }

    private static double Bucket(double major, Bucketed bucket) {
        double step = int.Max(1, bucket.Step);
        double growth = float.IsFinite(bucket.GrowthFactor) && bucket.GrowthFactor > 1f ? bucket.GrowthFactor : Bucketed.DefaultGrowth;
        double units = double.Max(1d, major / step);
        double tier = double.Pow(growth, double.Ceiling(double.Log(units, growth)));
        return double.Ceiling(double.Max(units, tier)) * step / major;
    }

    private static bool Positive(SKSizeI size) => size is { Width: > 0, Height: > 0 };

    private static float Scale(float scale) => float.IsFinite(scale) && scale > 0f ? scale : 1f;

    private static int Bounded(double extent) => int.Max(1, int.CreateSaturating(double.Ceiling(extent)));
}
