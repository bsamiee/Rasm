using System.Diagnostics.CodeAnalysis;
using System.Reactive.Disposables;
using System.Runtime.CompilerServices;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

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

public closed class ImageSource : IDisposable, IEquatable<ImageSource> {
    public sealed class Still : ImageSource {
        public SKImage Image { get; }

        public Still(SKImage image) : base(image.Info, image) => Image = image;

        private Still(Still source) : base(source) => Image = source.Image;

        public Option<Still> Retain() => Retained(() => new Still(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);
    }

    public sealed class Backed : ImageSource {
        public Func<PaintDevice, Fin<SKImage>> Open { get; }

        public Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release)
            : base(info, Disposable.Create(release)) => Open = open;

        private Backed(Backed source) : base(source) => Open = source.Open;

        public Option<Backed> Retain() => Retained(() => new Backed(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);
    }

    public sealed class Encoded : ImageSource {
        private const float ScaleSteps = 8f;

        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }

        private Encoded(SKData data, SKImageInfo info, SKEncodedOrigin origin, int frames)
            : base(info.WithSize(Oriented(origin, info.Size).Shown), data)
            => (Data, Origin, FrameCount) = (data, origin, frames);

        private Encoded(Encoded source) : base(source)
            => (Data, Origin, FrameCount) = (source.Data, source.Origin, source.FrameCount);

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).Map(read => (Codec: read, read.Info))
                .Filter(static read => read.Info is { Width: > 0, Height: > 0 })
                .Map(read => new Encoded(data, read.Info, read.Codec.EncodedOrigin, read.Codec.FrameCount)).ToFin(Fault.Of(SkiaReason.Unreadable, data.Size));
        }

        public bool Animated => FrameCount > 1;

        public Option<Encoded> Retain() => Retained(() => new Encoded(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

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
    private readonly IDisposable _lease;

    public SKImageInfo Info { get; }

    private ImageSource(SKImageInfo info, IDisposable resource) {
        Info = info;
        _ownership = new RefCountDisposable(resource);
        _lease = _ownership;
    }

    private ImageSource(ImageSource source) {
        Info = source.Info;
        _ownership = source._ownership;
        _lease = _ownership.GetDisposable();
    }

    private static Option<T> Retained<T>(Func<T> acquire) where T : ImageSource
        => acquire() is var held && !ReferenceEquals(held._lease, Disposable.Empty) ? Some(held) : None;

    public abstract Option<ImageSource> RetainSource();

    public bool Equals([NotNullWhen(true)] ImageSource? other) => ReferenceEquals(_ownership, other?._ownership);
    public override bool Equals([NotNullWhen(true)] object? obj) => obj is ImageSource other && Equals(other);
    public override int GetHashCode() => RuntimeHelpers.GetHashCode(_ownership);

    public static bool operator ==(ImageSource? source, ImageSource? other) => Equals(source, other);
    public static bool operator !=(ImageSource? source, ImageSource? other) => !Equals(source, other);

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            _lease.Dispose();
    }
}
