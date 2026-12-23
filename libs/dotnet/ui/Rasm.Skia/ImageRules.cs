using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImageRules {
    public static ImageRules Default { get; } = new();

    public ImageFit Fit { get; init; } = ImageFit.Stretch;
    public Factor Density { get; init; } = Factor.Unit;
    public ImageRendering Rendering { get; init; } = ImageRendering.Auto;
    public Option<ColorRamp> Scale { get; init; }
    public Option<SKRect> Source { get; init; }
    public Option<SKSize> Footprint { get; init => field = value.Filter(FinitePositive); }
    public FootprintPolicy FootprintPolicy { get; init; } = FootprintPolicy.Default;

    public ImageRules Inherit(ImageRules inherited)
        => this with {
            Footprint = Footprint | inherited.Footprint,
            FootprintPolicy = FootprintPolicy.Inherit(inherited.FootprintPolicy),
            Scale = Scale | inherited.Scale,
        };

    // --- [GEOMETRY]

    public SKSize NaturalSize(SKSizeI sourcePixels) => Points(Framed(sourcePixels).Window.Size);

    public SKRect Fitted(SKRect bounds, SKSizeI sourcePixels) {
        (SKRect window, SKRect visible) = Framed(sourcePixels);
        SKRect placed = Placed(bounds, Points(window.Size));
        return window == visible ? placed : Drawable(ImageFit.Mapping(window, placed).MapRect(visible));
    }

    public SKRect SourceCrop(SKSizeI sourcePixels, Option<SKSizeI> decodedPixels = default) {
        SKRect visible = Framed(sourcePixels).Visible;
        SKSizeI decoded = decodedPixels.IfNone(sourcePixels);
        return Drawable(new SKRect(X(visible.Left), Y(visible.Top), X(visible.Right), Y(visible.Bottom)));

        float X(double edge) => (float)(edge * decoded.Width / sourcePixels.Width);
        float Y(double edge) => (float)(edge * decoded.Height / sourcePixels.Height);
    }

    internal (SKRect Window, SKRect Visible) Framed(SKSizeI sourcePixels) {
        SKRect full = SKRect.Create(sourcePixels);
        SKRect window = Source.IfNone(full);
        SKRect visible = SKRect.Intersect(window, full);
        return FinitePositive(window.Size) && FinitePositive(visible.Size) ? (window, visible) : default;
    }

    internal SKSize Points(SKSize pixels) {
        SKSize points = new(pixels.Width / (float)Density, pixels.Height / (float)Density);
        return FinitePositive(points) ? points : SKSize.Empty;
    }

    internal SKRect Placed(SKRect bounds, SKSize natural)
        => FinitePositive(bounds.Size) && FinitePositive(natural) ? Drawable(Fit.Fitted(bounds, natural)) : SKRect.Empty;

    private static SKRect Drawable(SKRect rect) => FinitePositive(rect.Size) ? rect : SKRect.Empty;

    internal static bool FinitePositive(SKSize size)
        => size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity };

    // --- [PIXELS]

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, Option<SKSizeI> sourcePixels = default) {
        SKSize target = Footprint.IfNone(targetPoints);
        Option<SKSizeI> source = sourcePixels.Filter(FootprintPolicy.Positive) || FootprintPolicy.IntrinsicLimit;
        (double width, double height) = source.Map(pixels => {
            SKSize window = Framed(pixels).Window.Size;
            SKSize placed = Placed(SKRect.Create(target), Points(window)).Size;
            return ((double)placed.Width * pixels.Width / window.Width, (double)placed.Height * pixels.Height / window.Height);
        }).IfNone((target.Width, target.Height));
        return FootprintPolicy.Rasterized(width, height, scale, source);
    }

    public SKSize LogicalFootprint(SKSize targetPoints, float scale, Option<SKSizeI> sourcePixels = default) {
        SKSizeI pixels = ResolvePixels(targetPoints, scale, sourcePixels);
        float density = FootprintPolicy.DeviceScale(scale);
        return new SKSize(pixels.Width / density, pixels.Height / density);
    }
}

public closed record FootprintPolicy {
    public sealed record Inherited : FootprintPolicy;

    public sealed record Exact : FootprintPolicy;

    public sealed record Bucketed(int Step = 64) : FootprintPolicy {
        public Factor Growth { get; init; } = new(0.25f);

        internal double Tier(double pixels) {
            double step = int.Max(1, Step);
            double growth = 1d + (float)Growth;
            double units = double.Ceiling(double.Max(1d, (pixels - Tolerance) / step));
            double exponent = double.Ceiling(double.Log(units, growth));
            double lower = double.Ceiling(double.Pow(growth, exponent - 1d));
            return step * (lower >= units ? lower : double.Max(units, double.Ceiling(double.Pow(growth, exponent))));
        }
    }

    private const double Tolerance = 1e-3;

    public static FootprintPolicy Default { get; } = new Inherited();

    public Option<SKSizeI> IntrinsicLimit { get; init => field = value.Filter(Positive); }
    public Option<SKSizeI> Budget { get; init => field = value.Filter(Positive); }
    public Option<Factor> Detail { get; init; }

    public FootprintPolicy Inherit(FootprintPolicy inherited) {
        FootprintPolicy merged = (this is Inherited ? inherited with { Detail = Detail | inherited.Detail } : this) with {
            IntrinsicLimit = IntrinsicLimit | inherited.IntrinsicLimit,
            Budget = Budget | inherited.Budget,
        };
        return merged == this ? this : merged;
    }

    public FootprintPolicy ConstrainedBy(SKSizeI budget) => Positive(budget) ? this with { Budget = Capped(budget, Budget) } : this;

    internal SKSizeI Rasterized(double width, double height, float scale, Option<SKSizeI> source) {
        SKSizeI limit = Seq(source, IntrinsicLimit, Budget).Fold(new SKSizeI(int.MaxValue, int.MaxValue), Capped);
        double major = double.Max(width, height);
        double pixels = major * DeviceScale(scale) * (float)Detail.IfNone(Factor.Unit);
        double requested = this switch {
            Inherited or Exact => pixels,
            Bucketed bucket => bucket.Tier(pixels),
        };
        double rate = double.Min(requested / major, double.Min(limit.Width / width, limit.Height / height));
        return (width, height) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity)
            ? new SKSizeI(Length(width, limit.Width), Length(height, limit.Height)) : SKSizeI.Empty;

        int Length(double size, int maximum) => int.Clamp(int.CreateSaturating(double.Ceiling(size * rate - Tolerance)), 1, maximum);
    }

    internal static float DeviceScale(float scale) => scale is > 0f and < float.PositiveInfinity ? scale : 1f;

    internal static bool Positive(SKSizeI size) => size is { Width: > 0, Height: > 0 };

    private static SKSizeI Capped(SKSizeI size, Option<SKSizeI> limit)
        => limit.Fold(size, static (current, cap) => new SKSizeI(int.Min(current.Width, cap.Width), int.Min(current.Height, cap.Height)));
}
