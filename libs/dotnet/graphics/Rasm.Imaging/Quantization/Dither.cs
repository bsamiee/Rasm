using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing.Processors.Dithering;

namespace Rasm.Imaging.Quantization;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ThresholdMap {

    // --- [EDGES]

    public Seq<PixelPass> Inputs =>
        Switch<Seq<PixelPass>>(
            rounding: static _ => [],
            ordered: static _ => [],
            whiteNoise: static _ => [],
            blueNoise: static _ => [BlueNoise.Texture]);

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    // --- [CASES]

    public sealed record Rounding : ThresholdMap;
    public sealed record Ordered(ReadOnlyMemory2D<float> Thresholds) : ThresholdMap;
    public sealed record WhiteNoise : ThresholdMap;

    public sealed record BlueNoise : ThresholdMap {
        private const string Resource = "HDR_RGBA_4.png";

        public static PixelPass Texture { get; } =
            Optional(typeof(BlueNoise).Assembly.GetManifestResourceStream(Resource)).ToFin(Fault.Of(ImagingReason.Missing, Resource)).Bind(Decoded).ThrowIfFail();

        private static Fin<PixelPass> Decoded(Stream stream) {
            using Stream owned = stream;
            using Image<RgbaVector> image = Image.Load<RgbaVector>(owned);
            return PixelExtent.Validated(image.Width, image.Height).Map(PixelPass (extent) =>
                new PixelPass.Image(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block))))));
        }
    }

    // --- [MATRICES]

    public static ThresholdMap Of(OrderedDither dither) => Matrix(ref dither) switch { var matrix => new Ordered(new(matrix.Data, matrix.Rows, matrix.Columns)) };

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "thresholdMatrix")]
    private static extern ref readonly DenseMatrix<float> Matrix(ref OrderedDither dither);
}

public sealed record DiffusionKernel(ReadOnlyMemory2D<float> Weights, int Offset) {
    public static DiffusionKernel Of(ErrorDither dither) => Matrix(ref dither) switch { var matrix => new(new(matrix.Data, matrix.Rows, matrix.Columns), Start(ref dither)) };

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "matrix")]
    private static extern ref readonly DenseMatrix<float> Matrix(ref ErrorDither dither);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "offset")]
    private static extern ref readonly int Start(ref ErrorDither dither);
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Dithering {

    // --- [EDGES]

    public Seq<PixelPass> Inputs =>
        Switch<Seq<PixelPass>>(
            threshold: static threshold => threshold.Thresholds.Inputs,
            diffusion: static _ => []);

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    // --- [CASES]

    public sealed record Threshold(ThresholdMap Thresholds) : Dithering;
    public sealed record Diffusion(DiffusionKernel Kernel) : Dithering;

    // --- [MATRICES]

    public static Dithering Of(OrderedDither dither) => new Threshold(ThresholdMap.Of(dither));

    public static Dithering Of(ErrorDither dither) => new Diffusion(DiffusionKernel.Of(dither));
}

[SmartEnum<string>]
public sealed partial class Dither {

    // --- [METHODS]

    private static readonly ThresholdMap Bayer = ThresholdMap.Of(OrderedDither.Bayer8x8);

    public static readonly Dither Off = new("off", new Dithering.Threshold(new ThresholdMap.Rounding()));
    public static readonly Dither WhiteNoise = new("white-noise", new Dithering.Threshold(new ThresholdMap.WhiteNoise()));
    public static readonly Dither BlueNoise = new("blue-noise", new Dithering.Threshold(new ThresholdMap.BlueNoise()));
    public static readonly Dither Bayer2 = new("bayer-2", Dithering.Of(OrderedDither.Bayer2x2));
    public static readonly Dither Ordered3 = new("ordered-3", Dithering.Of(OrderedDither.Ordered3x3));
    public static readonly Dither Bayer4 = new("bayer-4", Dithering.Of(OrderedDither.Bayer4x4));
    public static readonly Dither Bayer8 = new("bayer-8", new Dithering.Threshold(Bayer));
    public static readonly Dither Bayer16 = new("bayer-16", Dithering.Of(OrderedDither.Bayer16x16));
    public static readonly Dither FloydSteinberg = new("floyd-steinberg", Dithering.Of(ErrorDither.FloydSteinberg));
    public static readonly Dither Atkinson = new("atkinson", Dithering.Of(ErrorDither.Atkinson));
    public static readonly Dither Burkes = new("burkes", Dithering.Of(ErrorDither.Burkes));
    public static readonly Dither JarvisJudiceNinke = new("jarvis-judice-ninke", Dithering.Of(ErrorDither.JarvisJudiceNinke));
    public static readonly Dither Sierra2 = new("sierra-2", Dithering.Of(ErrorDither.Sierra2));
    public static readonly Dither Sierra3 = new("sierra-3", Dithering.Of(ErrorDither.Sierra3));
    public static readonly Dither SierraLite = new("sierra-lite", Dithering.Of(ErrorDither.SierraLite));
    public static readonly Dither StevensonArce = new("stevenson-arce", Dithering.Of(ErrorDither.StevensonArce));
    public static readonly Dither Stucki = new("stucki", Dithering.Of(ErrorDither.Stucki));

    public Dithering Dithering { get; }

    // --- [BUILDERS]

    public QuantizationScheme Quantized(Quantizer levels, float amount) =>
        Dithering.Switch<(Quantizer Levels, float Amount), QuantizationScheme>((levels, amount),
            threshold: static (state, threshold) => QuantizationScheme.Threshold.Of(state.Levels, threshold.Thresholds, state.Amount),
            diffusion: static (state, diffusion) => new QuantizationScheme.Diffused(state.Levels, diffusion.Kernel, state.Amount));

    public static Fin<QuantizationScheme> Posterized(Quantizer levels, float amount, float preserveHue, float cell) =>
        QuantizationScheme.Threshold.Validated(levels, Bayer, amount, preserveHue, cell);
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PaletteSource {

    // --- [EDGES]

    public Seq<PixelPass> Inputs =>
        Switch<Seq<PixelPass>>(
            reduced: static _ => [],
            mapped: static mapped => [mapped.Lights]);

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    // --- [CASES]

    public sealed record Reduced(Option<int> Colors) : PaletteSource;
    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record QuantizationScheme {

    // --- [EDGES]

    public Seq<PixelPass> Inputs =>
        Switch<Seq<PixelPass>>(
            threshold: static threshold => threshold.Thresholds.Inputs,
            diffused: static _ => [],
            palette: static palette => palette.Source.Inputs + palette.Method.Dithering.Inputs,
            jpeg: static _ => []);

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    // --- [CASES]

    public sealed record Threshold : QuantizationScheme {
        private Threshold(Quantizer levels, ThresholdMap thresholds, float amount, float preserveHue, float cell) =>
            (Levels, Thresholds, Amount, PreserveHue, Cell) = (levels, thresholds, amount, preserveHue, cell);

        public Quantizer Levels { get; }
        public ThresholdMap Thresholds { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }

        internal static Threshold Of(Quantizer levels, ThresholdMap thresholds, float amount) => new(levels, thresholds, amount, 0f, 1f);

        internal static Fin<QuantizationScheme> Validated(Quantizer levels, ThresholdMap thresholds, float amount, float preserveHue, float cell) =>
            Fault.Unless(float.IsFinite(cell) && cell > 0f, ImagingReason.Range, cell).Map(QuantizationScheme (_) => new Threshold(levels, thresholds, amount, preserveHue, cell));
    }

    public sealed record Diffused(Quantizer Levels, DiffusionKernel Kernel, float Amount) : QuantizationScheme;
    public sealed record Palette(PaletteSource Source, Dither Method, float Strength) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
