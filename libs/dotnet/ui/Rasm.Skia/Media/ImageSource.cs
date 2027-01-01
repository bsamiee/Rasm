using System.Diagnostics.CodeAnalysis;
using System.Reactive.Disposables;
using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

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

    public SKRect Fitted(SKRect bounds, SKSizeI sourcePixels) => Placed(bounds, Framed(sourcePixels));

    internal SKRect Placed(SKRect bounds, (SKRect Window, SKRect Visible) framing) {
        (SKRect window, SKRect visible) = framing;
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

    internal (SKRect Window, SKRect Visible) Framed(SKSizeI sourcePixels, Option<SKRect> registration = default) {
        SKRect full = SKRect.Create(sourcePixels);
        SKRect window = Source.IfNone(full);
        SKRect visible = SKRect.Intersect(window, full);
        SKRect crop = registration.ToNullable() switch {
            null => window,
            SKRect region when region == ImageFit.Unit => visible,
            SKRect region => ImageFit.Mapping(ImageFit.Unit, visible).MapRect(region),
        };
        return FinitePositive(visible.Size) && FinitePositive(window.Size) && FinitePositive(crop.Size)
            ? (crop, crop == window || crop == visible ? visible : SKRect.Intersect(crop, visible)) : default;
    }

    internal SKSize Points(SKSize pixels) {
        SKSize points = new(pixels.Width / (float)Density, pixels.Height / (float)Density);
        return FinitePositive(points) ? points : SKSize.Empty;
    }

    internal SKRect Placed(SKRect bounds, SKSize natural) => FinitePositive(bounds.Size) && FinitePositive(natural) ? Drawable(Fit.Fitted(bounds, natural)) : SKRect.Empty;

    internal static bool FinitePositive(SKSize size) => size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity };

    private static SKRect Drawable(SKRect rect) => FinitePositive(rect.Size) ? rect : SKRect.Empty;

    // --- [PIXELS]

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, Option<SKSizeI> sourcePixels = default)
        => ResolvePixels(Footprint.IfNone(targetPoints), scale, sourcePixels, ImageFit.Unit.Size, None);

    internal SKSizeI ResolvePixels(SKSize target, float scale, Option<SKSizeI> sourcePixels, SKSize magnification, Option<SKRect> registration) {
        Option<SKSizeI> source = sourcePixels.Filter(FootprintPolicy.Positive) || FootprintPolicy.IntrinsicLimit;
        SKRect relative = registration.IfNone(ImageFit.Unit);
        (SKRect window, SKRect visible) = source.ToNullable() is SKSizeI pixels ? Framed(pixels, registration) : (relative, SKRect.Intersect(relative, ImageFit.Unit));
        SKSizeI full = source.IfNone(new SKSizeI(1, 1));
        SKSize size = source.IsSome ? Placed(SKRect.Create(target), Points(window.Size)).Size : target;
        return FinitePositive(visible.Size)
            ? FootprintPolicy.Rasterized((double)size.Width * magnification.Width * full.Width / window.Width,
                (double)size.Height * magnification.Height * full.Height / window.Height, scale, source)
            : SKSizeI.Empty;
    }

    public SKSize LogicalFootprint(SKSize targetPoints, float scale, Option<SKSizeI> sourcePixels = default) {
        SKSizeI pixels = ResolvePixels(targetPoints, scale, sourcePixels);
        float density = FootprintPolicy.DeviceScale(scale);
        return new SKSize(pixels.Width / density, pixels.Height / density);
    }
}

public sealed record FootprintPolicy {
    private const double Tolerance = 1e-3;

    public static FootprintPolicy Default { get; } = new();
    public static FootprintPolicy Exact { get; } = new() { Step = 0u };

    public Option<uint> Step { get; init; }
    public Factor Growth { get; init; } = Factor.Create(0.25f);
    public Option<SKSizeI> IntrinsicLimit { get; init => field = value.Filter(Positive); }
    public Option<SKSizeI> Budget { get; init => field = value.Filter(Positive); }
    public Option<Factor> Detail { get; init; }

    public FootprintPolicy Inherit(FootprintPolicy inherited) {
        FootprintPolicy merged = (Step.IsSome ? this : inherited with { Detail = Detail | inherited.Detail }) with {
            IntrinsicLimit = IntrinsicLimit | inherited.IntrinsicLimit,
            Budget = Budget | inherited.Budget,
        };
        return merged == this ? this : merged;
    }

    public FootprintPolicy ConstrainedBy(SKSizeI budget) => Positive(budget) ? this with { Budget = Capped(budget, Budget) } : this;

    internal SKSizeI Rasterized(double width, double height, float scale, Option<SKSizeI> source) {
        SKSizeI limit = Capped(Capped(source.IfNone(new SKSizeI(int.MaxValue, int.MaxValue)), IntrinsicLimit), Budget);
        double major = double.Max(width, height);
        double pixels = major * DeviceScale(scale) * (float)Detail.IfNone(Factor.Unit);
        double requested = Step.Filter(static step => step > 0u).Map(step => Tier(pixels, step)).IfNone(pixels);
        double rate = double.Min(requested / major, double.Min(limit.Width / width, limit.Height / height));
        return (width, height) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity)
            ? new SKSizeI(Length(width, limit.Width), Length(height, limit.Height)) : SKSizeI.Empty;

        int Length(double size, int maximum) => int.Clamp(int.CreateSaturating(double.Ceiling(size * rate - Tolerance)), 1, maximum);
    }

    internal static float DeviceScale(float scale) => scale is > 0f and < float.PositiveInfinity ? scale : 1f;
    internal static bool Positive(SKSizeI size) => size is { Width: > 0, Height: > 0 };

    private double Tier(double pixels, double step) {
        double growth = 1d + (float)Growth;
        double units = double.Ceiling(double.Max(1d, (pixels - Tolerance) / step));
        double exponent = double.Ceiling(double.Log(units, growth));
        double lower = double.Ceiling(double.Pow(growth, exponent - 1d));
        return step * (lower >= units ? lower : double.Max(units, double.Ceiling(double.Pow(growth, exponent))));
    }

    private static SKSizeI Capped(SKSizeI size, Option<SKSizeI> limit)
        => limit.Fold(size, static (current, cap) => new SKSizeI(int.Min(current.Width, cap.Width), int.Min(current.Height, cap.Height)));
}

public sealed record ImageFit(Func<SKRect, SKSize, SKRect> Fitted) {
    internal static SKRect Unit { get; } = SKRect.Create(1f, 1f);
    public static readonly ImageFit Stretch = new(static (content, _) => content);
    public static readonly ImageFit Contain = Guarded(static (content, natural) => content.AspectFit(natural));
    public static readonly ImageFit Cover = Guarded(static (content, natural) => content.AspectFill(natural));
    public static readonly ImageFit None = Guarded(Centered);
    public static readonly ImageFit ScaleDown = Guarded(static (content, natural)
        => natural.Width <= content.Width && natural.Height <= content.Height ? Centered(content, natural) : content.AspectFit(natural));

    public static ImageFit Along(PhysicalAxis axis, Option<Fraction> alignment = default)
        => Guarded((content, natural) => {
            PhysicalAxis cross = axis.Cross;
            float extent = (float)((double)axis.Of(content.Size) * cross.Of(natural) / axis.Of(natural));
            return cross.Spanned(content, float.FusedMultiplyAdd(cross.Of(content.Size) - extent, alignment.IfNone(Fraction.Half), cross.Of(content.Location)), extent);
        });

    internal static SKMatrix Mapping(SKRect from, SKRect to) {
        (float x, float left) = Axis(from.Left, from.Right, to.Left, to.Right);
        (float y, float top) = Axis(from.Top, from.Bottom, to.Top, to.Bottom);
        return SKMatrix.CreateScaleTranslation(x, y, left, top);

        static (float Scale, float Translation) Axis(double start, double end, double low, double high) {
            double extent = end - start;
            float scale = (float)((high - low) / extent);
            return extent > 0d ? (scale, (float)double.FusedMultiplyAdd(-scale, start, low)) : (1f, (float)(double.Lerp(low, high, 0.5d) - start));
        }
    }

    private static SKRect Centered(SKRect content, SKSize natural) => SKRect.Create(content.MidX - natural.Width / 2f, content.MidY - natural.Height / 2f, natural.Width, natural.Height);

    private static ImageFit Guarded(Func<SKRect, SKSize, SKRect> shape)
        => new((content, natural) => ImageRules.FinitePositive(content.Size) && ImageRules.FinitePositive(natural)
            ? shape(content, natural) : SKRect.Create(content.MidX, content.MidY, 0f, 0f));
}

public sealed record ImageRendering(SKSamplingOptions Magnification, SKSamplingOptions Minification) {
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(new(SKFilterMode.Linear), new(SKFilterMode.Linear, SKMipmapMode.Linear));
    public static readonly ImageRendering HighQuality = new(new(SKCubicResampler.Mitchell), Auto.Minification);
    public static readonly ImageRendering CrispEdges = new(SKSamplingOptions.Default, SKSamplingOptions.Default);
    public static readonly ImageRendering Pixelated = new(SKSamplingOptions.Default, Auto.Minification);
    public static readonly ImageRendering Sharp = new(Auto.Magnification, new(SKCubicResampler.CatmullRom));
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    public Fraction MipmapBelow { get; init; } = Fraction.Create(0.75f);

    internal SKSamplingOptions RasterMinification => Minification.IsAniso ? Auto.Minification : Minification;

    internal bool PrefersMipmaps(float density) => density < (float)MipmapBelow && (Minification.Mipmap is not SKMipmapMode.None || Minification.IsAniso);
}

public closed record ImageSource : IDisposable {
    public sealed record Still : ImageSource {
        public SKImage Image { get; }

        public Still(SKImage image) : base(image.Info, image) => Image = image;
    }

    public sealed record Backed : ImageSource {
        public Func<PaintDevice, Fin<SKImage>> Open { get; }

        public Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release)
            : base(info, Disposable.Create(release)) => Open = open;
    }

    public sealed record Encoded : ImageSource {
        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }

        private Encoded(SKData data, SKImageInfo info, SKEncodedOrigin origin, int frames)
            : base(info.WithSize(Oriented(origin, info.Size).Shown), data)
            => (Data, Origin, FrameCount) = (data, origin, frames);

        public bool Animated => FrameCount > 1;

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).Filter(static read => read.Info is { Width: > 0, Height: > 0 })
                .Map(read => new Encoded(data, read.Info, read.EncodedOrigin, read.FrameCount)).ToFin(Fault.Of(SkiaReason.Unreadable, data.Size));
        }

        internal static (SKSizeI Shown, SKMatrix Matrix) Oriented(SKEncodedOrigin origin, SKSizeI stored) {
            bool transpose = origin is SKEncodedOrigin.LeftTop or SKEncodedOrigin.RightTop or SKEncodedOrigin.RightBottom or SKEncodedOrigin.LeftBottom;
            SKSizeI shown = transpose ? new(stored.Height, stored.Width) : stored;
            bool mirrorX = origin is SKEncodedOrigin.TopRight or SKEncodedOrigin.BottomRight or SKEncodedOrigin.RightTop or SKEncodedOrigin.RightBottom;
            bool mirrorY = origin is SKEncodedOrigin.BottomLeft or SKEncodedOrigin.BottomRight or SKEncodedOrigin.LeftBottom or SKEncodedOrigin.RightBottom;
            SKMatrix oriented = SKMatrix.CreateScaleTranslation(mirrorX ? -1f : 1f, mirrorY ? -1f : 1f, mirrorX ? shown.Width : 0f, mirrorY ? shown.Height : 0f);
            return (shown, transpose ? oriented.PreConcat(new SKMatrix(0f, 1f, 0f, 1f, 0f, 0f, 0f, 0f, 1f)) : oriented);
        }
    }

    private readonly RefCountDisposable _ownership;

    public SKImageInfo Info { get; }
    internal IDisposable Lease { get; init; }

    private ImageSource(SKImageInfo info, IDisposable resource) {
        Info = info;
        _ownership = new RefCountDisposable(resource);
        Lease = _ownership;
    }

    internal Fin<IDisposable> Leased() => _ownership.GetDisposable() is var lease && !ReferenceEquals(lease, Disposable.Empty) ? Fin.Succ(lease) : Fault.Of(SkiaReason.Unreadable, Info);

    public virtual bool Equals([NotNullWhen(true)] ImageSource? other) => ReferenceEquals(_ownership, other?._ownership);
    public override int GetHashCode() => RuntimeHelpers.GetHashCode(_ownership);

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            Lease.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageSources {
    extension<T>(T source) where T : ImageSource {
        public Option<T> Retain() => source.Leased().ToOption().Map(lease => source with { Lease = lease });
    }
}
