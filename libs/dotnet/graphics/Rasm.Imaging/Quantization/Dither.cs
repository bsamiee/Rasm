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

    public static ThresholdMap Bayer8 { get; } = Bayer(8).ThrowIfFail();

    public static Fin<Ordered> Bayer(int side)
        => Fault.Unless(side >= 2, ImagingReason.Range, side)
            .Bind(_ => PixelExtent.Validated(side, side))
            .Map(_ => {
                int depth = BitOperations.Log2((uint)(side - 1)) + 1;
                int count = side * side;
                uint[] raw = [.. Enumerable.Range(0, count).Select(cell => {
                    (int row, int column) = int.DivRem(cell, side);
                    return Enumerable.Range(0, depth).Aggregate(0u, (bits, level) => {
                        uint xorBit = ((uint)(row ^ column) >> level) & 1u;
                        uint rowBit = ((uint)row >> level) & 1u;
                        return (bits << 2) | (xorBit << 1) | rowBit;
                    });
                })];
                uint[] ranks = int.IsPow2(side)
                    ? raw
                    : [.. raw.Index().OrderBy(static cell => cell.Item).Index().OrderBy(static ranked => ranked.Item.Index).Select(static ranked => (uint)ranked.Index)];
                float[] thresholds = [.. ranks.Select(rank => (rank + 0.5f) / count - 0.5f)];
                return new Ordered(new(thresholds, side, side));
            });
}

public sealed record DiffusionKernel {
    private DiffusionKernel(ReadOnlyMemory2D<float> weights, int offset) => (Weights, Offset) = (weights, offset);

    public ReadOnlyMemory2D<float> Weights { get; }
    public int Offset { get; }

    [MethodShape]
    public static Fin<DiffusionKernel> Validated(ReadOnlyMemory2D<float> weights, int offset)
        => (PixelExtent.Validated(weights.Width, weights.Height), Fault.Unless(offset >= 0 && offset < weights.Width, ImagingReason.Range, offset))
            .Apply(static (extent, _) => extent).As()
            .Bind(Fin<DiffusionKernel> (extent) => {
                float[] copied = GC.AllocateUninitializedArray<float>(extent.Width * extent.Height);
                weights.Span.CopyTo(copied);
                ReadOnlySpan<float> values = copied;
                return TensorPrimitives.IsFiniteAll(values) && TensorPrimitives.Min(values) >= 0f && TensorPrimitives.Sum(values) is > 0f and < float.PositiveInfinity
                    && values[..(offset + 1)].IndexOfAnyExcept(0f) < 0
                        ? new DiffusionKernel(new(copied, extent.Height, extent.Width), offset)
                        : Fault.Of(ImagingReason.Range, (extent, offset));
            });

    internal static DiffusionKernel Normalized(int offset, float divisor, int rows, ReadOnlySpan<byte> weights) {
        float[] scaled = GC.AllocateUninitializedArray<float>(weights.Length);
        TensorPrimitives.ConvertSaturating(weights, scaled.AsSpan());
        TensorPrimitives.Divide(scaled.AsSpan(), divisor, scaled.AsSpan());
        return Validated(new(scaled, rows, weights.Length / rows), offset).ThrowIfFail();
    }
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new("off", new ThresholdMap.Rounding());
    public static readonly Dither WhiteNoise = new("white-noise", new ThresholdMap.WhiteNoise());
    public static readonly Dither BlueNoise = new("blue-noise", new ThresholdMap.BlueNoise());
    public static readonly Dither Bayer2 = new("bayer-2", ThresholdMap.Bayer(2).ThrowIfFail());
    public static readonly Dither Ordered3 = new("ordered-3", ThresholdMap.Bayer(3).ThrowIfFail());
    public static readonly Dither Bayer4 = new("bayer-4", ThresholdMap.Bayer(4).ThrowIfFail());
    public static readonly Dither Bayer8 = new("bayer-8", ThresholdMap.Bayer8);
    public static readonly Dither Bayer16 = new("bayer-16", ThresholdMap.Bayer(16).ThrowIfFail());
    public static readonly Dither FloydSteinberg = new("floyd-steinberg", DiffusionKernel.Normalized(1, 16, 2, [0, 0, 7, 3, 5, 1]));
    public static readonly Dither Atkinson = new("atkinson", DiffusionKernel.Normalized(1, 8, 3, [0, 0, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0]));
    public static readonly Dither Burkes = new("burkes", DiffusionKernel.Normalized(2, 32, 2, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2]));
    public static readonly Dither JarvisJudiceNinke = new("jarvis-judice-ninke", DiffusionKernel.Normalized(2, 48, 3, [0, 0, 0, 7, 5, 3, 5, 7, 5, 3, 1, 3, 5, 3, 1]));
    public static readonly Dither Sierra2 = new("sierra-2", DiffusionKernel.Normalized(2, 16, 2, [0, 0, 0, 4, 3, 1, 2, 3, 2, 1]));
    public static readonly Dither Sierra3 = new("sierra-3", DiffusionKernel.Normalized(2, 32, 3, [0, 0, 0, 5, 3, 2, 4, 5, 4, 2, 0, 2, 3, 2, 0]));
    public static readonly Dither SierraLite = new("sierra-lite", DiffusionKernel.Normalized(1, 4, 2, [0, 0, 2, 1, 1, 0]));
    public static readonly Dither StevensonArce = new(
        "stevenson-arce", DiffusionKernel.Normalized(3, 200, 4, [0, 0, 0, 0, 0, 32, 0, 12, 0, 26, 0, 30, 0, 16, 0, 12, 0, 26, 0, 12, 0, 5, 0, 12, 0, 12, 0, 5]));
    public static readonly Dither Stucki = new("stucki", DiffusionKernel.Normalized(2, 42, 3, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2, 1, 2, 4, 2, 1]));

    public Either<ThresholdMap, DiffusionKernel> Pattern { get; }
}

public closed record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource {
        public int Count => int.Clamp(Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors);
    }

    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

public closed record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, Dither Method, float Amount, uint Period = 0u) : QuantizationScheme;

    public sealed record Posterized : QuantizationScheme {
        private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

        public Quantizer Levels { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }

        [MethodShape]
        public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
            => Fault.Unless(cell is > 0f and < float.PositiveInfinity && float.IsFinite(amount) && float.IsFinite(preserveHue), ImagingReason.Range,
                (amount, preserveHue, cell)).Map(_ => new Posterized(levels, amount, preserveHue, cell));
    }

    public sealed record Palette(PaletteSource Source, Dither Method, float Strength, uint Period = 0u) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
