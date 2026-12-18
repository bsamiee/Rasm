using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ImageFit {
    public static readonly ImageFit Stretch = new(static (content, _) => content);
    public static readonly ImageFit Contain = new(static (content, natural) => content.AspectFit(natural));
    public static readonly ImageFit Cover = new(static (content, natural) => content.AspectFill(natural));

    [UseDelegateFromConstructor]
    public partial SKRect Fitted(SKRect content, SKSize natural);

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

[SmartEnum]
public sealed partial class ImageRendering {
    private static readonly SKSamplingOptions s_smooth = new(SKFilterMode.Linear, SKMipmapMode.Linear);
    private static readonly SKSamplingOptions s_linear = new(SKFilterMode.Linear, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_mitchell = new(SKCubicResampler.Mitchell);
    private static readonly SKSamplingOptions s_catmullRom = new(SKCubicResampler.CatmullRom);
    private static readonly SKSamplingOptions s_nearest = new(SKFilterMode.Nearest, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(s_linear, s_smooth);
    public static readonly ImageRendering HighQuality = new(s_mitchell, s_smooth);
    public static readonly ImageRendering CrispEdges = new(s_nearest, s_nearest);
    public static readonly ImageRendering Pixelated = new(s_nearest, s_smooth);
    public static readonly ImageRendering Sharp = new(s_linear, s_catmullRom);
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    private readonly SKSamplingOptions _magnified;
    private readonly SKSamplingOptions _minified;

    internal bool PrefersMipmaps(float density) => density < 0.75f && (_minified.Mipmap is not SKMipmapMode.None || _minified.MaxAniso > 0);

    internal bool WantsDownsample(float density) => density < 0.5f && this != CrispEdges;

    internal SKSamplingOptions Sampling(float density) => Sampling(density, hasMipmaps: false, isGpu: false);

    internal SKSamplingOptions Sampling(float density, bool hasMipmaps, bool isGpu)
        => density switch {
            > 1f => _magnified.MaxAniso > 0 && (!isGpu || !hasMipmaps) ? s_linear : _magnified,
            _ when hasMipmaps && isGpu => _minified,
            _ when this == CrispEdges => s_nearest,
            _ when this == Sharp => s_catmullRom,
            < 0.75f => s_mitchell,
            _ => s_linear,
        };
}

public closed record ImageSource : IDisposable {
    private static long s_generations;

    private protected ImageSource(long generation) => Generation = generation;

    public long Generation { get; }

    public abstract SKImageInfo Info { get; }

    public abstract Option<ImageSource> RetainSource();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) { }

    public sealed record Still : ImageSource {
        private readonly Atom<long> _references;
        private readonly Atom<int> _released = Atom(0);

        public Still(SKImage image) : this(image, Atom(1L), Interlocked.Increment(ref s_generations)) { }

        private Still(SKImage image, Atom<long> references, long generation) : base(generation) => (Image, _references) = (image, references);

        public SKImage Image { get; }

        public override SKImageInfo Info => Image.Info;

        public Option<Still> Retain() => _references.Swap(static count => count > 0L ? count + 1L : 0L) > 0L ? new Still(Image, _references, Generation) : None;

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        protected override void Dispose(bool disposing) {
            ignore(disposing && _released.Swap(static state => int.Min(state + 1, 2)) is 1
                && _references.Swap(static count => count > 0L ? count - 1L : 0L) is 0L ? fun(Image.Dispose)() : unit);
            base.Dispose(disposing);
        }

        public bool Equals([NotNullWhen(true)] Still? other) => other is not null && (ReferenceEquals(_references, other._references) || ReferenceEquals(Image, other.Image));
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(Image);
    }

    public sealed record Backed : ImageSource {
        private readonly Atom<long> _references;
        private readonly Atom<int> _released = Atom(0);

        public Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release)
            : this(info, open, release, Atom(1L), Interlocked.Increment(ref s_generations)) { }

        private Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release, Atom<long> references, long generation)
            : base(generation) => (Info, Open, Release, _references) = (info, open, release, references);

        public override SKImageInfo Info { get; }
        public Func<PaintDevice, Fin<SKImage>> Open { get; }
        public Action Release { get; }

        public Option<Backed> Retain() => _references.Swap(static count => count > 0L ? count + 1L : 0L) > 0L ? new Backed(Info, Open, Release, _references, Generation) : None;

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        protected override void Dispose(bool disposing) {
            ignore(disposing && _released.Swap(static state => int.Min(state + 1, 2)) is 1
                && _references.Swap(static count => count > 0L ? count - 1L : 0L) is 0L ? fun(Release)() : unit);
            base.Dispose(disposing);
        }

        public bool Equals([NotNullWhen(true)] Backed? other) => ReferenceEquals(_references, other?._references);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(_references);
    }

    public sealed record Encoded : ImageSource {
        private static readonly float[] s_probeScales = [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f, 0.0625f];

        private readonly Atom<long> _references;
        private readonly Atom<int> _released = Atom(0);
        private readonly Seq<SKSizeI> _supported;

        private Encoded(SKData data, SKCodec codec) : this(
            data,
            codec.FrameCount,
            codec.EncodedOrigin,
            codec.Info,
            codec.Info.WithSize(Oriented(codec.EncodedOrigin, codec.Info.Size).Shown),
            toSeq(s_probeScales.Select(codec.GetScaledDimensions).Where(static size => size is { Width: > 0, Height: > 0 }).Append(codec.Info.Size)
                .Distinct().OrderBy(static size => (long)size.Width * size.Height)).Strict(),
            Atom(1L),
            Interlocked.Increment(ref s_generations)) { }

        private Encoded(SKData data, int frameCount, SKEncodedOrigin origin, SKImageInfo rawInfo, SKImageInfo info, Seq<SKSizeI> supported, Atom<long> references, long generation)
            : base(generation) => (Data, FrameCount, Origin, RawInfo, Info, _supported, _references) = (data, frameCount, origin, rawInfo, info, supported, references);

        public override SKImageInfo Info { get; }
        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }
        internal SKImageInfo RawInfo { get; }
        public bool Animated => FrameCount > 1;

        public Option<Encoded> Retain()
            => _references.Swap(static count => count > 0L ? count + 1L : 0L) > 0L
                ? new Encoded(Data, FrameCount, Origin, RawInfo, Info, _supported, _references, Generation)
                : None;

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        public SKSizeI CanonicalSize(SKSizeI requested) {
            SKSizeI rawTarget = Oriented(Origin, new SKSizeI(int.Max(1, requested.Width), int.Max(1, requested.Height))).Shown;
            SKSizeI chosen = _supported.Find(size => size.Width >= rawTarget.Width && size.Height >= rawTarget.Height).IfNone(RawInfo.Size);
            return Oriented(Origin, chosen).Shown;
        }

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).ToFin(Fault.Of(UIReason.Unreadable, data.Size)).Map(read => new Encoded(data, read));
        }

        protected override void Dispose(bool disposing) {
            ignore(disposing && _released.Swap(static state => int.Min(state + 1, 2)) is 1
                && _references.Swap(static count => count > 0L ? count - 1L : 0L) is 0L ? fun(Data.Dispose)() : unit);
            base.Dispose(disposing);
        }

        public bool Equals([NotNullWhen(true)] Encoded? other) => ReferenceEquals(_references, other?._references);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(_references);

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
