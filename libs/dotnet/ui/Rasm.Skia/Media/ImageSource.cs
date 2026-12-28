using System.Diagnostics.CodeAnalysis;
using System.Reactive.Disposables;
using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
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
        SKSizeI limit = Seq(source, IntrinsicLimit, Budget).Fold(new SKSizeI(int.MaxValue, int.MaxValue), Capped);
        double major = double.Max(width, height);
        double pixels = major * DeviceScale(scale) * (float)Detail.IfNone(Factor.Unit);
        double requested = Step.Filter(static step => step > 0u).Map(step => Tier(pixels, step)).IfNone(pixels);
        double rate = double.Min(requested / major, double.Min(limit.Width / width, limit.Height / height));
        return (width, height) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity)
            ? new SKSizeI(Length(width, limit.Width), Length(height, limit.Height)) : SKSizeI.Empty;

        int Length(double size, int maximum) => int.Clamp(int.CreateSaturating(double.Ceiling(size * rate - Tolerance)), 1, maximum);
    }

    private double Tier(double pixels, double step) {
        double growth = 1d + (float)Growth;
        double units = double.Ceiling(double.Max(1d, (pixels - Tolerance) / step));
        double exponent = double.Ceiling(double.Log(units, growth));
        double lower = double.Ceiling(double.Pow(growth, exponent - 1d));
        return step * (lower >= units ? lower : double.Max(units, double.Ceiling(double.Pow(growth, exponent))));
    }

    internal static float DeviceScale(float scale) => scale is > 0f and < float.PositiveInfinity ? scale : 1f;

    internal static bool Positive(SKSizeI size) => size is { Width: > 0, Height: > 0 };

    private static SKSizeI Capped(SKSizeI size, Option<SKSizeI> limit)
        => limit.Fold(size, static (current, cap) => new SKSizeI(int.Min(current.Width, cap.Width), int.Min(current.Height, cap.Height)));
}

public sealed record ImageFit(Func<SKRect, SKSize, SKRect> Fitted) {
    public static readonly ImageFit Stretch = new(static (content, _) => content);
    public static readonly ImageFit Contain = Guarded(static (content, natural) => content.AspectFit(natural));
    public static readonly ImageFit Cover = Guarded(static (content, natural) => content.AspectFill(natural));
    public static readonly ImageFit None = Guarded(Centered);
    public static readonly ImageFit ScaleDown = Guarded(static (content, natural)
        => natural.Width <= content.Width && natural.Height <= content.Height ? Centered(content, natural) : content.AspectFit(natural));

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

    private static SKRect Centered(SKRect content, SKSize natural)
        => SKRect.Create(content.MidX - natural.Width / 2f, content.MidY - natural.Height / 2f, natural.Width, natural.Height);

    private static ImageFit Guarded(Func<SKRect, SKSize, SKRect> shape)
        => new((content, natural) => ImageRules.FinitePositive(content.Size) && ImageRules.FinitePositive(natural)
            ? shape(content, natural) : SKRect.Create(content.MidX, content.MidY, 0f, 0f));
}

public sealed record ImageRendering(SKSamplingOptions Magnification, SKSamplingOptions Minification) {
    private static readonly SKSamplingOptions s_smooth = new(SKFilterMode.Linear, SKMipmapMode.Linear);
    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_nearest = new(SKFilterMode.Nearest, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(s_linear, s_smooth);
    public static readonly ImageRendering HighQuality = new(new SKSamplingOptions(SKCubicResampler.Mitchell), s_smooth);
    public static readonly ImageRendering CrispEdges = new(s_nearest, s_nearest);
    public static readonly ImageRendering Pixelated = new(s_nearest, s_smooth);
    public static readonly ImageRendering Sharp = new(s_linear, new SKSamplingOptions(SKCubicResampler.CatmullRom));
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    internal bool PrefersMipmaps(float density) => density < 0.75f && (Minification.Mipmap is not SKMipmapMode.None || Minification.IsAniso);

    internal static SKSamplingOptions WithoutMipmaps(SKSamplingOptions sampling)
        => sampling switch {
            { IsAniso: true } => s_linear,
            { Mipmap: not SKMipmapMode.None } => new(sampling.Filter),
            _ => sampling,
        };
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
        private const float ScaleSteps = 8f;

        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }

        private Encoded(SKData data, SKImageInfo info, SKEncodedOrigin origin, int frames)
            : base(info.WithSize(Oriented(origin, info.Size).Shown), data)
            => (Data, Origin, FrameCount) = (data, origin, frames);

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).Map(read => (Codec: read, read.Info))
                .Filter(static read => read.Info is { Width: > 0, Height: > 0 })
                .Map(read => new Encoded(data, read.Info, read.Codec.EncodedOrigin, read.Codec.FrameCount)).ToFin(Fault.Of(SkiaReason.Unreadable, data.Size));
        }

        public bool Animated => FrameCount > 1;

        internal SKSizeI CanonicalSize(SKCodec codec, SKSizeI requested) {
            int width = int.Clamp(requested.Width, 1, Info.Width);
            int height = int.Clamp(requested.Height, 1, Info.Height);
            float scale = (float)double.Max((double)width / Info.Width, (double)height / Info.Height);
            return Seq(scale, float.Ceiling(scale * ScaleSteps) / ScaleSteps)
                .Map(ratio => Oriented(Origin, codec.GetScaledDimensions(ratio)).Shown)
                .Find(size => size.Width >= width && size.Height >= height)
                .IfNone(Info.Size);
        }

        internal static (SKSizeI Shown, SKMatrix Matrix) Oriented(SKEncodedOrigin origin, SKSizeI stored)
            => (origin, Transposed: new SKSizeI(stored.Height, stored.Width), Width: (float)stored.Width, Height: (float)stored.Height) switch {
                (SKEncodedOrigin.TopRight, _, var width, _) => (stored, new(-1f, 0f, width, 0f, 1f, 0f, 0f, 0f, 1f)),
                (SKEncodedOrigin.BottomRight, _, var width, var height) => (stored, new(-1f, 0f, width, 0f, -1f, height, 0f, 0f, 1f)),
                (SKEncodedOrigin.BottomLeft, _, _, var height) => (stored, new(1f, 0f, 0f, 0f, -1f, height, 0f, 0f, 1f)),
                (SKEncodedOrigin.LeftTop, var transposed, _, _) => (transposed, new(0f, 1f, 0f, 1f, 0f, 0f, 0f, 0f, 1f)),
                (SKEncodedOrigin.RightTop, var transposed, _, var height) => (transposed, new(0f, -1f, height, 1f, 0f, 0f, 0f, 0f, 1f)),
                (SKEncodedOrigin.RightBottom, var transposed, var width, var height) => (transposed, new(0f, -1f, height, -1f, 0f, width, 0f, 0f, 1f)),
                (SKEncodedOrigin.LeftBottom, var transposed, var width, _) => (transposed, new(0f, 1f, 0f, -1f, 0f, width, 0f, 0f, 1f)),
                _ => (stored, SKMatrix.Identity),
            };
    }

    private readonly RefCountDisposable _ownership;

    public SKImageInfo Info { get; }
    internal IDisposable Lease { get; init; }

    private ImageSource(SKImageInfo info, IDisposable resource) {
        Info = info;
        _ownership = new RefCountDisposable(resource);
        Lease = _ownership;
    }

    internal Option<IDisposable> Leased() => _ownership.GetDisposable() is var lease && !ReferenceEquals(lease, Disposable.Empty) ? Some(lease) : None;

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
        public Option<T> Retain() => source.Leased().Map(lease => source with { Lease = lease });
    }
}
