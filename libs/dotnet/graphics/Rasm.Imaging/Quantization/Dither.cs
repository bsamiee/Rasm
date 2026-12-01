using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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
public abstract partial record Dithering {
    public sealed record Rounding : Dithering;
    public sealed record Ordered(ReadOnlyMemory2D<float> Thresholds) : Dithering;
    public sealed record WhiteNoise : Dithering;

    public sealed record BlueNoise : Dithering {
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

    public sealed record ErrorDiffusion(ReadOnlyMemory2D<float> Weights, int Offset) : Dithering;

    public static Dithering Of(OrderedDither dither) => new Ordered(View(ThresholdMatrix(ref dither)));

    public static Dithering Of(ErrorDither dither) => new ErrorDiffusion(View(ErrorMatrix(ref dither)), ErrorOffset(ref dither));

    private static ReadOnlyMemory2D<float> View(in DenseMatrix<float> matrix) => new(matrix.Data, matrix.Rows, matrix.Columns);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "thresholdMatrix")]
    private static extern ref readonly DenseMatrix<float> ThresholdMatrix(ref OrderedDither dither);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "matrix")]
    private static extern ref readonly DenseMatrix<float> ErrorMatrix(ref ErrorDither dither);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "offset")]
    private static extern ref readonly int ErrorOffset(ref ErrorDither dither);
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new("off", new Dithering.Rounding());
    public static readonly Dither WhiteNoise = new("white-noise", new Dithering.WhiteNoise());
    public static readonly Dither BlueNoise = new("blue-noise", new Dithering.BlueNoise());
    public static readonly Dither Bayer = new("bayer", Dithering.Of(OrderedDither.Bayer8x8));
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

    public QuantizationScheme Quantized(Quantizer levels, float amount) =>
        Dithering.Map(rounding: false, ordered: false, whiteNoise: false, blueNoise: false, errorDiffusion: true)
            ? new QuantizationScheme.Diffused(levels, this, amount)
            : new QuantizationScheme.Threshold(levels, this, amount, 0f, 1f);

    public static Fin<QuantizationScheme> Posterized(Quantizer levels, float amount, float preserveHue, float cell) =>
        Fault.Unless(float.IsFinite(cell) && cell > 0f, ImagingReason.Range, cell).Map(QuantizationScheme (_) => new QuantizationScheme.Threshold(levels, Bayer, amount, preserveHue, cell));
}

[SmartEnum<string>]
public sealed partial class PaletteDither {
    public static readonly PaletteDither Bayer2 = new("bayer-2", Dithering.Of(OrderedDither.Bayer2x2));
    public static readonly PaletteDither Ordered3 = new("ordered-3", Dithering.Of(OrderedDither.Ordered3x3));
    public static readonly PaletteDither Bayer4 = new("bayer-4", Dithering.Of(OrderedDither.Bayer4x4));
    public static readonly PaletteDither Bayer8 = new("bayer-8", Dithering.Of(OrderedDither.Bayer8x8));
    public static readonly PaletteDither Bayer16 = new("bayer-16", Dithering.Of(OrderedDither.Bayer16x16));
    public static readonly PaletteDither FloydSteinberg = new("floyd-steinberg", Dithering.Of(ErrorDither.FloydSteinberg));
    public static readonly PaletteDither Atkinson = new("atkinson", Dithering.Of(ErrorDither.Atkinson));
    public static readonly PaletteDither Burkes = new("burkes", Dithering.Of(ErrorDither.Burkes));
    public static readonly PaletteDither JarvisJudiceNinke = new("jarvis-judice-ninke", Dithering.Of(ErrorDither.JarvisJudiceNinke));
    public static readonly PaletteDither Stucki = new("stucki", Dithering.Of(ErrorDither.Stucki));
    public static readonly PaletteDither Sierra2 = new("sierra-2", Dithering.Of(ErrorDither.Sierra2));
    public static readonly PaletteDither Sierra3 = new("sierra-3", Dithering.Of(ErrorDither.Sierra3));
    public static readonly PaletteDither SierraLite = new("sierra-lite", Dithering.Of(ErrorDither.SierraLite));
    public static readonly PaletteDither StevensonArce = new("stevenson-arce", Dithering.Of(ErrorDither.StevensonArce));

    public Dithering Dithering { get; }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource;
    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record QuantizationScheme {
    public sealed record Threshold(Quantizer Levels, Dither Method, float Amount, float PreserveHue, float Cell) : QuantizationScheme;
    public sealed record Diffused(Quantizer Levels, Dither Method, float Amount) : QuantizationScheme;
    public sealed record Palette(PaletteSource Source, PaletteDither Dither, float Strength) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
