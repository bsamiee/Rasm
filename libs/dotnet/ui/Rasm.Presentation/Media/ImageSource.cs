using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.Presentation.Rendering;
using SkiaSharp;

namespace Rasm.Presentation.Media;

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
    private static readonly SKSamplingOptions s_nearest = new(SKFilterMode.Nearest, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(s_linear, s_smooth);
    public static readonly ImageRendering HighQuality = new(s_mitchell, s_smooth);
    public static readonly ImageRendering CrispEdges = new(s_nearest, s_nearest);
    public static readonly ImageRendering Pixelated = new(s_nearest, s_smooth);
    public static readonly ImageRendering Sharp = new(s_linear, new SKSamplingOptions(SKCubicResampler.CatmullRom));
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    private readonly SKSamplingOptions _magnified;
    private readonly SKSamplingOptions _minified;

    internal bool PrefersMipmaps(float density) => density < 0.75f && (_minified.Mipmap is not SKMipmapMode.None || _minified.MaxAniso > 0);

    internal bool WantsDownsample(float density) => density < 0.5f && _minified.Filter is not SKFilterMode.Nearest;

    internal SKSamplingOptions Sampling(float density, bool hasMipmaps = false)
        => density switch {
            > 1f => _magnified.MaxAniso > 0 && !hasMipmaps ? s_linear : _magnified,
            _ when hasMipmaps => _minified,
            _ when _minified.UseCubic || _minified is { Filter: SKFilterMode.Nearest, MaxAniso: 0 } => _minified,
            < 0.75f => s_mitchell,
            _ => s_linear,
        };
}

public closed record ImageSource : IDisposable {
    private readonly Atom<long> _references;
    private readonly Atom<int> _released = Atom(0);

    private protected ImageSource() : this(Atom(1L)) { }

    private protected ImageSource(Atom<long> references) => _references = references;

    internal object Identity => _references;

    private protected Option<T> Retained<T>(Func<Atom<long>, T> copy) where T : ImageSource
        => _references.Swap(static count => count > 0L ? count + 1L : 0L) > 0L ? Some(copy(_references)) : None;

    public abstract SKImageInfo Info { get; }

    public abstract Option<ImageSource> RetainSource();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing && _released.Swap(static state => int.Min(state + 1, 2)) is 1)
            Released();
    }

    private void Released() {
        if (_references.Swap(static count => count - 1L) is 0L)
            ReleaseResource();
    }

    private protected abstract void ReleaseResource();

    public sealed record Still : ImageSource {
        public Still(SKImage image) => (Image, Info) = (image, image.Info);

        private Still(SKImage image, SKImageInfo info, Atom<long> references) : base(references) => (Image, Info) = (image, info);

        public SKImage Image { get; }

        public override SKImageInfo Info { get; }

        public Option<Still> Retain() => Retained(references => new Still(Image, Info, references));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        private protected override void ReleaseResource() => Image.Dispose();

        public bool Equals([NotNullWhen(true)] Still? other) => ReferenceEquals(Identity, other?.Identity);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(Identity);
    }

    public sealed record Backed : ImageSource {
        public Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release) => (Info, Open, Release) = (info, open, release);

        private Backed(SKImageInfo info, Func<PaintDevice, Fin<SKImage>> open, Action release, Atom<long> references)
            : base(references) => (Info, Open, Release) = (info, open, release);

        public override SKImageInfo Info { get; }
        public Func<PaintDevice, Fin<SKImage>> Open { get; }
        public Action Release { get; }

        public Option<Backed> Retain() => Retained(references => new Backed(Info, Open, Release, references));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        private protected override void ReleaseResource() => Release();

        public bool Equals([NotNullWhen(true)] Backed? other) => ReferenceEquals(Identity, other?.Identity);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(Identity);
    }

    public sealed record Encoded : ImageSource {
        private static readonly float[] s_probeScales = [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f, 0.0625f];

        private readonly Seq<SKSizeI> _supported;

        private Encoded(SKData data, SKCodec codec) : this(
            data,
            codec.FrameCount,
            codec.EncodedOrigin,
            codec.Info,
            codec.Info.WithSize(Oriented(codec.EncodedOrigin, codec.Info.Size).Shown),
            toSeq(s_probeScales.Select(codec.GetScaledDimensions).Where(static size => size is { Width: > 0, Height: > 0 }).Append(codec.Info.Size)
                .Distinct().OrderBy(static size => (long)size.Width * size.Height)).Strict(),
            Atom(1L)) { }

        private Encoded(SKData data, int frameCount, SKEncodedOrigin origin, SKImageInfo rawInfo, SKImageInfo info, Seq<SKSizeI> supported, Atom<long> references)
            : base(references) => (Data, FrameCount, Origin, RawInfo, Info, _supported) = (data, frameCount, origin, rawInfo, info, supported);

        public override SKImageInfo Info { get; }
        public SKData Data { get; }
        public int FrameCount { get; }
        public SKEncodedOrigin Origin { get; }
        internal SKImageInfo RawInfo { get; }
        public bool Animated => FrameCount > 1;

        public Option<Encoded> Retain()
            => Retained(references => new Encoded(Data, FrameCount, Origin, RawInfo, Info, _supported, references));

        public override Option<ImageSource> RetainSource() => Retain().Map<ImageSource>(static held => held);

        public SKSizeI CanonicalSize(SKSizeI requested) {
            SKSizeI rawTarget = Oriented(Origin, new SKSizeI(int.Max(1, requested.Width), int.Max(1, requested.Height))).Shown;
            SKSizeI chosen = _supported.Find(size => size.Width >= rawTarget.Width && size.Height >= rawTarget.Height).IfNone(RawInfo.Size);
            return Oriented(Origin, chosen).Shown;
        }

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).ToFin(Fault.Of(PresentationReason.Unreadable, data.Size)).Map(read => new Encoded(data, read));
        }

        private protected override void ReleaseResource() => Data.Dispose();

        public bool Equals([NotNullWhen(true)] Encoded? other) => ReferenceEquals(Identity, other?.Identity);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(Identity);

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
