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

    internal static SKMatrix Mapping(SKRect from, SKRect to)
        => SKMatrix.CreateTranslation(-from.Left, -from.Top)
            .PostConcat(SKMatrix.CreateScale(Ratio(to.Width, from.Width), Ratio(to.Height, from.Height)))
            .PostConcat(SKMatrix.CreateTranslation(to.Left, to.Top));

    private static float Ratio(float to, float from)
        => from switch {
            > 0f => to / from,
            _ => 0f,
        };
}

[SmartEnum]
public sealed partial class ImageRendering {
    private static readonly SKSamplingOptions s_smooth = new(SKFilterMode.Linear, SKMipmapMode.Linear);
    private static readonly SKSamplingOptions s_nearest = new(SKFilterMode.Nearest, SKMipmapMode.None);
    private static readonly SKSamplingOptions s_anisotropy = new(maxAniso: 16);

    public static readonly ImageRendering Auto = new(s_smooth, s_smooth);
    public static readonly ImageRendering HighQuality = new(new SKSamplingOptions(SKCubicResampler.Mitchell), s_smooth);
    public static readonly ImageRendering CrispEdges = new(s_nearest, s_nearest);
    public static readonly ImageRendering Pixelated = new(s_nearest, s_smooth);
    public static readonly ImageRendering Sharp = new(s_smooth, new SKSamplingOptions(SKCubicResampler.CatmullRom));
    public static readonly ImageRendering Anisotropic = new(s_anisotropy, s_anisotropy);

    private readonly SKSamplingOptions _magnified;
    private readonly SKSamplingOptions _minified;

    internal SKSamplingOptions Sampling(float density)
        => density switch {
            > 1f => _magnified,
            _ => _minified,
        };
}

public closed record ImageSource : IDisposable {
    public abstract void Dispose();
    public abstract SKImageInfo Info { get; }

    public sealed record Still(SKImage Image) : ImageSource {
        public override SKImageInfo Info => Image.Info;
        public override void Dispose() => Image.Dispose();
    }

    public sealed record Backed(SKImageInfo Info, Func<PaintDevice, Fin<SKImage>> Open, Action Release) : ImageSource {
        private sealed class References {
            internal int Count = 1;
        }

        private readonly References _references = new();
        private int _disposed;

        public override SKImageInfo Info { get; } = Info;
        public Func<PaintDevice, Fin<SKImage>> Open { get; } = Open;
        public Action Release { get; } = Release;

        private Backed(Backed source) : base(source) {
            (Info, Open, Release, _references) = (source.Info, source.Open, source.Release, source._references);
            int count = Volatile.Read(ref _references.Count);
            while (count is > 0 and < int.MaxValue) {
                int observed = Interlocked.CompareExchange(ref _references.Count, count + 1, count);
                if (observed == count) return;
                count = observed;
            }
            _disposed = 1;
        }

        public Option<Backed> Retain() => new Backed(this) switch {
            { _disposed: 0 } lease => Some(lease),
            _ => None,
        };

        public override void Dispose() {
            if (Interlocked.Exchange(ref _disposed, 1) == 0 && Interlocked.Decrement(ref _references.Count) == 0) Release();
        }

        public bool Equals([NotNullWhen(true)] Backed? other) => ReferenceEquals(_references, other?._references);
        public override int GetHashCode() => RuntimeHelpers.GetHashCode(_references);
    }

    public sealed record Encoded : ImageSource {
        private Encoded(SKData data, SKCodec codec)
            => (Data, FrameCount, Info) = (data, codec.FrameCount, codec.Info.WithSize(Oriented(codec.EncodedOrigin, codec.Info.Size).Shown));

        public override SKImageInfo Info { get; }
        public override void Dispose() => Data.Dispose();
        public SKData Data { get; }
        public int FrameCount { get; }

        [MethodShape]
        public static Fin<Encoded> Validated(SKData data) {
            using SKCodec? codec = SKCodec.Create(data);
            return Optional(codec).ToFin(Fault.Of(UIReason.Unreadable, data.Size)).Map(read => new Encoded(data, read));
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
