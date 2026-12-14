using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing.Processors.Dithering;
using SixLabors.ImageSharp.Processing.Processors.Quantization;

namespace Rasm.Imaging.Quantization;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ThresholdMap {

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
                PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Values(), block => image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block)))));
        }
    }

    // --- [MATRICES]

    public static ThresholdMap Bayer8 { get; } = Of(OrderedDither.Bayer8x8);

    internal static ThresholdMap Of(OrderedDither dither) {
        DenseMatrix<float> matrix = Matrix(ref dither);
        float[] thresholds = GC.AllocateUninitializedArray<float>(matrix.Count);
        TensorPrimitives.Subtract(matrix.Data, 0.5f / matrix.Count, thresholds);
        return new Ordered(new(thresholds, matrix.Rows, matrix.Columns));
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "thresholdMatrix")]
    private static extern ref readonly DenseMatrix<float> Matrix(ref OrderedDither dither);
}

public sealed record DiffusionKernel(ReadOnlyMemory2D<float> Weights, int Offset) {
    internal static DiffusionKernel Of(ErrorDither dither) {
        DenseMatrix<float> matrix = Matrix(ref dither);
        return new(new(matrix.Data, matrix.Rows, matrix.Columns), Start(ref dither));
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "matrix")]
    private static extern ref readonly DenseMatrix<float> Matrix(ref ErrorDither dither);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "offset")]
    private static extern ref readonly int Start(ref ErrorDither dither);
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new("off", new ThresholdMap.Rounding());
    public static readonly Dither WhiteNoise = new("white-noise", new ThresholdMap.WhiteNoise());
    public static readonly Dither BlueNoise = new("blue-noise", new ThresholdMap.BlueNoise());
    public static readonly Dither Bayer2 = new("bayer-2", ThresholdMap.Of(OrderedDither.Bayer2x2));
    public static readonly Dither Ordered3 = new("ordered-3", ThresholdMap.Of(OrderedDither.Ordered3x3));
    public static readonly Dither Bayer4 = new("bayer-4", ThresholdMap.Of(OrderedDither.Bayer4x4));
    public static readonly Dither Bayer8 = new("bayer-8", ThresholdMap.Bayer8);
    public static readonly Dither Bayer16 = new("bayer-16", ThresholdMap.Of(OrderedDither.Bayer16x16));
    public static readonly Dither FloydSteinberg = new("floyd-steinberg", DiffusionKernel.Of(ErrorDither.FloydSteinberg));
    public static readonly Dither Atkinson = new("atkinson", DiffusionKernel.Of(ErrorDither.Atkinson));
    public static readonly Dither Burkes = new("burkes", DiffusionKernel.Of(ErrorDither.Burkes));
    public static readonly Dither JarvisJudiceNinke = new("jarvis-judice-ninke", DiffusionKernel.Of(ErrorDither.JarvisJudiceNinke));
    public static readonly Dither Sierra2 = new("sierra-2", DiffusionKernel.Of(ErrorDither.Sierra2));
    public static readonly Dither Sierra3 = new("sierra-3", DiffusionKernel.Of(ErrorDither.Sierra3));
    public static readonly Dither SierraLite = new("sierra-lite", DiffusionKernel.Of(ErrorDither.SierraLite));
    public static readonly Dither StevensonArce = new("stevenson-arce", DiffusionKernel.Of(ErrorDither.StevensonArce));
    public static readonly Dither Stucki = new("stucki", DiffusionKernel.Of(ErrorDither.Stucki));

    public Either<ThresholdMap, DiffusionKernel> Pattern { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource {
        public int Count => int.Clamp(Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors);
    }

    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, Dither Method, float Amount) : QuantizationScheme;

    public sealed record Posterized : QuantizationScheme {
        private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

        public Quantizer Levels { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }

        public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
            => Fault.Unless(float.IsFinite(cell) && cell > 0f, ImagingReason.Range, cell).Map(_ => new Posterized(levels, amount, preserveHue, cell));
    }

    public sealed record Palette(PaletteSource Source, Dither Method, float Strength) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
