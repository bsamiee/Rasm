using System.Diagnostics.CodeAnalysis;
using System.Reflection;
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
        => (from.Width > 0f ? to.Width / from.Width : 0f, from.Height > 0f ? to.Height / from.Height : 0f) switch {
            var (x, y) => SKMatrix.CreateScaleTranslation(x, y, to.Left - from.Left * x, to.Top - from.Top * y),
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

    internal SKSamplingOptions Sampling(float density) => density > 1f ? _magnified : _minified;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageSource {
    public abstract SKImageInfo Info { get; }

    public sealed record Still(SKImage Image) : ImageSource {
        public override SKImageInfo Info => Image.Info;
    }

    public sealed record Encoded : ImageSource {
        private Encoded(SKData data, SKCodec codec)
            => (Data, FrameCount, Info) = (data, codec.FrameCount, codec.Info.WithSize(Oriented(codec.EncodedOrigin, codec.Info.Size).Shown));

        public override SKImageInfo Info { get; }
        public SKData Data { get; }
        public int FrameCount { get; }

        public static Fin<Encoded> Validated(SKData data)
            => Optional(SKCodec.Create(data)).ToFin(Fault.Of(UIReason.Unreadable, data.Size)).Map(codec => codec.Using(read => new Encoded(data, read)));

        internal static (SKSizeI Shown, SKMatrix Matrix) Oriented(SKEncodedOrigin origin, SKSizeI stored)
            => (new SKSizeI(stored.Height, stored.Width), (float)stored.Width, (float)stored.Height) switch {
                var (transposed, width, height) => origin switch {
                    SKEncodedOrigin.TopRight => (stored, new(-1f, 0f, width, 0f, 1f, 0f, 0f, 0f, 1f)),
                    SKEncodedOrigin.BottomRight => (stored, new(-1f, 0f, width, 0f, -1f, height, 0f, 0f, 1f)),
                    SKEncodedOrigin.BottomLeft => (stored, new(1f, 0f, 0f, 0f, -1f, height, 0f, 0f, 1f)),
                    SKEncodedOrigin.LeftTop => (transposed, new(0f, 1f, 0f, 1f, 0f, 0f, 0f, 0f, 1f)),
                    SKEncodedOrigin.RightTop => (transposed, new(0f, -1f, height, 1f, 0f, 0f, 0f, 0f, 1f)),
                    SKEncodedOrigin.RightBottom => (transposed, new(0f, -1f, height, -1f, 0f, width, 0f, 0f, 1f)),
                    SKEncodedOrigin.LeftBottom => (transposed, new(0f, 1f, 0f, -1f, 0f, width, 0f, 0f, 1f)),
                    _ => (stored, SKMatrix.Identity),
                },
            };
    }
}

public sealed record GlyphSource {
    public GlyphSource(string key, SKData light) => (Key, Light, Animated) = (key, light, light.AsSpan().TrimStart(" \t\r\n\uFEFF"u8) is [(byte)'{', ..]);

    public string Key { get; }
    public SKData Light { get; }
    public Option<SKData> Dark { get; init; }
    public bool Tinted { get; init; }
    public HashMap<string, ColorValue> Classes { get; init; }

    internal bool Animated { get; }

    private static readonly double s_crossover = double.Sqrt((Flare + 1d) * Flare) - Flare;

    private const double Flare = 0.05d;

    public bool Equals([NotNullWhen(true)] GlyphSource? other)
        => ReferenceEquals(this, other) || (other is not null && string.Equals(Key, other.Key, StringComparison.Ordinal) && Tinted == other.Tinted && Classes == other.Classes
            && Same(Light, other.Light) && (from one in Dark from shade in other.Dark select Same(one, shade)).IfNone(Dark.IsNone && other.Dark.IsNone));

    public override int GetHashCode() => HashCode.Combine(StringComparer.Ordinal.GetHashCode(Key), Dark.IsSome, Tinted);

    public static Fin<GlyphSource> Embedded(Assembly assembly, string resource, Option<string> dark = default)
        => (Read(assembly, resource), dark.Traverse(name => Read(assembly, name)).As())
            .Apply((light, shade) => new GlyphSource(string.Join('/', [assembly.GetName().Name, resource, .. dark.ToSeq()]), light) { Dark = shade })
            .As();

    internal bool Shaded(SKColorF under) => Dark.IsSome && under.ToUnicolour().RelativeLuminance < s_crossover;

    internal SKData Shown(bool shaded) => shaded ? Dark.IfNone(Light) : Light;

    private static bool Same(SKData one, SKData other) => ReferenceEquals(one, other) || one.AsSpan().SequenceEqual(other.AsSpan());

    private static Fin<SKData> Read(Assembly assembly, string resource)
        => Optional(assembly.GetManifestResourceStream(resource)).ToFin(Fault.Of(UIReason.Missing, resource)).Map(static stream => stream.Using(static held => SKData.Create(held)));
}
