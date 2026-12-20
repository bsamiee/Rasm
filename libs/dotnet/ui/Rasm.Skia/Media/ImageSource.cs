using System.Diagnostics.CodeAnalysis;
using System.Reactive.Disposables;
using System.Runtime.CompilerServices;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImageFit(Func<SKRect, SKSize, SKRect> Fitted) {
    public static readonly ImageFit Stretch = new(static (content, _) => content);
    public static readonly ImageFit Contain = new(static (content, natural) => content.AspectFit(natural));
    public static readonly ImageFit Cover = new(static (content, natural) => content.AspectFill(natural));

    internal static SKMatrix Mapping(SKRect from, SKRect to) {
        (float sx, float sy) = (Ratio(to.Width, from.Width), Ratio(to.Height, from.Height));
        return SKMatrix.CreateScaleTranslation(sx, sy, to.Left - from.Left * sx, to.Top - from.Top * sy);
    }

    private static float Ratio(float to, float from)
        => from switch {
            > 0f => to / from,
            _ => 0f,
        };
}

public sealed record ImageRendering(SKSamplingOptions Magnification, SKSamplingOptions Minification) {
    private static readonly SKSamplingOptions s_smooth = new(SKFilterMode.Linear, SKMipmapMode.Linear);
    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_mitchell = new(SKCubicResampler.Mitchell);
    private static readonly SKSamplingOptions s_nearest = new(SKFilterMode.Nearest, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(s_linear, s_smooth);
    public static readonly ImageRendering HighQuality = new(s_mitchell, s_smooth);
    public static readonly ImageRendering CrispEdges = new(s_nearest, s_nearest);
    public static readonly ImageRendering Pixelated = new(s_nearest, s_smooth);
    public static readonly ImageRendering Sharp = new(s_linear, new SKSamplingOptions(SKCubicResampler.CatmullRom));
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    internal bool PrefersMipmaps(float density) => density < 0.75f && (Minification.Mipmap is not SKMipmapMode.None || Minification.IsAniso);

    internal bool WantsDownsample(float density) => density < 0.5f && Minification.Filter is not SKFilterMode.Nearest;

    internal SKSamplingOptions Sampling(float density, bool hasMipmaps = false)
        => density switch {
            > 1f => Magnification.IsAniso && !hasMipmaps ? s_linear : Magnification,
            _ when hasMipmaps => Minification,
            _ when Minification.UseCubic || Minification is { Filter: SKFilterMode.Nearest, IsAniso: false } => Minification,
            < 0.75f => s_mitchell,
            _ => s_linear,
        };
}

public closed class ImageSource : IDisposable, IEquatable<ImageSource> {
    private readonly RefCountDisposable _ownership;
    private readonly IDisposable _lease;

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

    public SKImageInfo Info { get; }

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

    public sealed class Still : ImageSource {
        public Still(SKImage image) : base(image.Info, image) => Image = image;

        private Still(Still source) : base(source) => Image = source.Image;

        public SKImage Image { get; }

        public Option<Still> Retain() => Retained(() => new Still(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);
    }

    public sealed class Backed : ImageSource {
        public Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release)
            : base(info, Disposable.Create(release)) => Open = open;

        private Backed(Backed source) : base(source) => Open = source.Open;

        public Func<PaintDevice, Fin<SKImage>> Open { get; }

        public Option<Backed> Retain() => Retained(() => new Backed(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);
    }

    public sealed class Encoded : ImageSource {
        private static readonly float[] s_probeScales = [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f, 0.0625f];

        private readonly Seq<SKSizeI> _supported;

        private Encoded(SKData data, SKCodec codec)
            : base(codec.Info.WithSize(Oriented(codec.EncodedOrigin, codec.Info.Size).Shown), data) {
            (Data, Origin, FrameCount) = (data, codec.EncodedOrigin, codec.FrameCount);
            _supported = toSeq(s_probeScales.Select(codec.GetScaledDimensions).Where(static size => size is { Width: > 0, Height: > 0 })
                .Select(size => Oriented(Origin, size).Shown).Append(Info.Size).Distinct().OrderBy(static size => (long)size.Width * size.Height)).Strict();
        }

        private Encoded(Encoded source) : base(source)
            => (Data, Origin, FrameCount, _supported) = (source.Data, source.Origin, source.FrameCount, source._supported);

        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }
        public bool Animated => FrameCount > 1;

        public Option<Encoded> Retain() => Retained(() => new Encoded(this));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        public SKSizeI CanonicalSize(SKSizeI requested)
            => _supported.Find(size => size.Width >= int.Max(1, requested.Width) && size.Height >= int.Max(1, requested.Height)).IfNone(Info.Size);

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).ToFin(Fault.Of(SkiaReason.Unreadable, data.Size)).Map(read => new Encoded(data, read));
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
}
