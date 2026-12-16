using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing.Processors.Quantization;

namespace Rasm.Imaging.Quantization;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ThresholdMap {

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

    public static ThresholdMap Bayer8 { get; } = Of(8);

    internal static ThresholdMap Of(int side) {
        int[] values = [.. Enumerable.Range(0, side * side).Select(at => Bayer(at / side, at % side, (int)BitOperations.RoundUpToPowerOf2((uint)side)))];
        return new Ordered(new([.. values.Select(value => (values.Count(other => other < value) + 0.5f) / values.Length - 0.5f)], side, side));
    }

    private static int Bayer(int row, int column, int side)
        => side switch {
            1 => 0,
            _ => 4 * Bayer(row % (side / 2), column % (side / 2), side / 2) + 2 * ((row / (side / 2)) ^ (column / (side / 2))) + row / (side / 2),
        };
}

public sealed record DiffusionKernel(ReadOnlyMemory2D<float> Weights, int Offset) {
    internal static DiffusionKernel Of(float divisor, int offset, float[,] weights) {
        float[,] scaled = new float[weights.GetLength(0), weights.GetLength(1)];
        TensorPrimitives.Divide(weights.AsSpan(), divisor, scaled.AsSpan());
        return new(new(scaled), offset);
    }
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new("off", new ThresholdMap.Rounding());
    public static readonly Dither WhiteNoise = new("white-noise", new ThresholdMap.WhiteNoise());
    public static readonly Dither BlueNoise = new("blue-noise", new ThresholdMap.BlueNoise());
    public static readonly Dither Bayer2 = new("bayer-2", ThresholdMap.Of(2));
    public static readonly Dither Ordered3 = new("ordered-3", ThresholdMap.Of(3));
    public static readonly Dither Bayer4 = new("bayer-4", ThresholdMap.Of(4));
    public static readonly Dither Bayer8 = new("bayer-8", ThresholdMap.Bayer8);
    public static readonly Dither Bayer16 = new("bayer-16", ThresholdMap.Of(16));
    public static readonly Dither FloydSteinberg = new("floyd-steinberg", DiffusionKernel.Of(16f, 1, new float[,] { { 0, 0, 7 }, { 3, 5, 1 } }));
    public static readonly Dither Atkinson = new("atkinson", DiffusionKernel.Of(8f, 1, new float[,] { { 0, 0, 1, 1 }, { 1, 1, 1, 0 }, { 0, 1, 0, 0 } }));
    public static readonly Dither Burkes = new("burkes", DiffusionKernel.Of(32f, 2, new float[,] { { 0, 0, 0, 8, 4 }, { 2, 4, 8, 4, 2 } }));
    public static readonly Dither JarvisJudiceNinke = new("jarvis-judice-ninke", DiffusionKernel.Of(48f, 2, new float[,] {
        { 0, 0, 0, 7, 5 }, { 3, 5, 7, 5, 3 }, { 1, 3, 5, 3, 1 },
    }));
    public static readonly Dither Sierra2 = new("sierra-2", DiffusionKernel.Of(16f, 2, new float[,] { { 0, 0, 0, 4, 3 }, { 1, 2, 3, 2, 1 } }));
    public static readonly Dither Sierra3 = new("sierra-3", DiffusionKernel.Of(32f, 2, new float[,] { { 0, 0, 0, 5, 3 }, { 2, 4, 5, 4, 2 }, { 0, 2, 3, 2, 0 } }));
    public static readonly Dither SierraLite = new("sierra-lite", DiffusionKernel.Of(4f, 1, new float[,] { { 0, 0, 2 }, { 1, 1, 0 } }));
    public static readonly Dither StevensonArce = new("stevenson-arce", DiffusionKernel.Of(200f, 3, new float[,] {
        { 0, 0, 0, 0, 0, 32, 0 }, { 12, 0, 26, 0, 30, 0, 16 }, { 0, 12, 0, 26, 0, 12, 0 }, { 5, 0, 12, 0, 12, 0, 5 },
    }));
    public static readonly Dither Stucki = new("stucki", DiffusionKernel.Of(42f, 2, new float[,] { { 0, 0, 0, 8, 4 }, { 2, 4, 8, 4, 2 }, { 1, 2, 4, 2, 1 } }));

    public Either<ThresholdMap, DiffusionKernel> Pattern { get; }
}

public closed record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource {
        public int Count => int.Clamp(Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors);
    }

    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

public closed record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, Dither Method, float Amount) : QuantizationScheme;

    public sealed record Posterized : QuantizationScheme {
        private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

        public Quantizer Levels { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }

        [MethodShape]
        public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
            => Fault.Unless(float.IsFinite(cell) && cell > 0f, ImagingReason.Range, cell).Map(_ => new Posterized(levels, amount, preserveHue, cell));
    }

    public sealed record Palette(PaletteSource Source, Dither Method, float Strength) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
