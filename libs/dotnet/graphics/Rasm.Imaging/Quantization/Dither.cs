using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics.Statistics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using SixLabors.ImageSharp.Processing.Processors.Quantization;

namespace Rasm.Imaging.Quantization;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ThresholdMap {
    public sealed record Rounding : ThresholdMap;
    public sealed record Ordered : ThresholdMap {
        public ReadOnlyMemory2D<float> Thresholds { get; }

        public Ordered(ReadOnlyMemory2D<float> thresholds) => Thresholds = thresholds.ToArray();

        internal Ordered(int side, IEnumerable<double> order) {
            double count = (double)side * side;
            float[] thresholds = [.. order.Ranks(RankDefinition.First).Select(rank => (float)((rank - 0.5d) / count - 0.5d))];
            Thresholds = new(thresholds, side, side);
        }
    }
    public sealed record WhiteNoise : ThresholdMap;
    public sealed record BlueNoise : ThresholdMap {
        public static Mask Default { get; } = new(PixelExtent.Validated(64, 64).ThrowIfFail(), new ProceduralField.NoiseMask());
    }
    public sealed record Mask(PixelExtent Extent, ProceduralField.NoiseMask Noise) : ThresholdMap {
        public PixelPass Values => new PixelPass.Generated(Extent, Noise with { Domain = Noise_mask_domain_code.uniform });
    }

    public static ThresholdMap Bayer8 { get; } = Bayer(8).ThrowIfFail();

    public static Fin<Ordered> Bayer(int side)
        => Ranked(side, (column, row) => Digits(row, side) | ((Digits(row, side) ^ Digits(column, side)) << 1));

    public static Fin<Ordered> ClusteredDot(int side)
        => Ranked(side, (column, row) => Vector2.DistanceSquared(new(column, row), new(0.5f * (side - 1))) + float.Atan2(row - 0.5f * (side - 1), column - 0.5f * (side - 1)) / (4f * float.Pi));

    public static Fin<Ordered> Lines(int side) => Ranked(side, (_, row) => Digits(row, side));

    public static Fin<Ordered> DiagonalLines(int side) => Ranked(side, (column, row) => Digits((column + row) % side, side));

    public static Fin<Ordered> Ranked(int side, Func<int, int, double> order)
        => Fault.Unless(side >= 2, ImagingReason.Range, side).Bind(_ => PixelExtent.Validated(side, side))
            .Map(extent => new Ordered(extent.Width, from row in Enumerable.Range(0, extent.Height) from column in Enumerable.Range(0, extent.Width) select order(column, row)));

    private static int Digits(int value, int side)
        => Enumerable.Range(0, int.Log2(side - 1) + 1).Aggregate(0, (bits, level) => (bits << 2) | ((value >> level) & 1));
}

public sealed record DiffusionKernel {
    public ReadOnlyMemory2D<float> Weights { get; }
    public int Offset { get; }

    private DiffusionKernel(ReadOnlyMemory2D<float> weights, int offset) => (Weights, Offset) = (weights, offset);

    [MethodShape]
    public static Fin<DiffusionKernel> Validated(ReadOnlyMemory2D<float> weights, int offset)
        => (PixelExtent.Validated(weights.Width, weights.Height), Fault.Unless(offset >= 0 && offset < weights.Width, ImagingReason.Range, offset))
            .Apply(static (extent, _) => extent).As()
            .Bind(Fin<DiffusionKernel> (extent) => {
                float[,] copied = weights.ToArray();
                ReadOnlySpan<float> values = copied.AsSpan();
                return TensorPrimitives.Min(values) >= 0f && TensorPrimitives.Sum(values) is > 0f and < float.PositiveInfinity && !values[..(offset + 1)].ContainsAnyExcept(0f)
                    ? new DiffusionKernel(copied, offset)
                    : Fault.Of(ImagingReason.Range, (extent, offset));
            });

    internal static DiffusionKernel Normalized(int rows, ReadOnlySpan<byte> weights, Option<float> divisor = default) {
        int width = weights.Length / rows;
        float[] scaled = GC.AllocateUninitializedArray<float>(weights.Length);
        TensorPrimitives.ConvertSaturating(weights, scaled.AsSpan());
        TensorPrimitives.Divide(scaled.AsSpan(), divisor.IfNone(TensorPrimitives.Sum(scaled)), scaled.AsSpan());
        return new DiffusionKernel(new(scaled, rows, width), (width - 1) / 2);
    }
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Off)), new ThresholdMap.Rounding());
    public static readonly Dither WhiteNoise = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(WhiteNoise)), new ThresholdMap.WhiteNoise());
    public static readonly Dither BlueNoise = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(BlueNoise)), new ThresholdMap.BlueNoise());
    public static readonly Dither Bayer2 = new("bayer-2", ThresholdMap.Bayer(2).ThrowIfFail());
    public static readonly Dither Ordered3 = new("ordered-3", ThresholdMap.Bayer(3).ThrowIfFail());
    public static readonly Dither Bayer4 = new("bayer-4", ThresholdMap.Bayer(4).ThrowIfFail());
    public static readonly Dither Bayer8 = new("bayer-8", ThresholdMap.Bayer8);
    public static readonly Dither Bayer16 = new("bayer-16", ThresholdMap.Bayer(16).ThrowIfFail());
    public static readonly Dither ClusteredDot4 = new("clustered-dot-4", ThresholdMap.ClusteredDot(4).ThrowIfFail());
    public static readonly Dither ClusteredDot8 = new("clustered-dot-8", ThresholdMap.ClusteredDot(8).ThrowIfFail());
    public static readonly Dither Lines4 = new("lines-4", ThresholdMap.Lines(4).ThrowIfFail());
    public static readonly Dither DiagonalLines4 = new("diagonal-lines-4", ThresholdMap.DiagonalLines(4).ThrowIfFail());
    public static readonly Dither FloydSteinberg = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(FloydSteinberg)), DiffusionKernel.Normalized(2, [0, 0, 7, 3, 5, 1]));
    public static readonly Dither Atkinson = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Atkinson)), DiffusionKernel.Normalized(3, [0, 0, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0], divisor: 8f));
    public static readonly Dither Burkes = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Burkes)), DiffusionKernel.Normalized(2, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2]));
    public static readonly Dither JarvisJudiceNinke = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(JarvisJudiceNinke)),
        DiffusionKernel.Normalized(3, [0, 0, 0, 7, 5, 3, 5, 7, 5, 3, 1, 3, 5, 3, 1]));
    public static readonly Dither Sierra2 = new("sierra-2", DiffusionKernel.Normalized(2, [0, 0, 0, 4, 3, 1, 2, 3, 2, 1]));
    public static readonly Dither Sierra3 = new("sierra-3", DiffusionKernel.Normalized(3, [0, 0, 0, 5, 3, 2, 4, 5, 4, 2, 0, 2, 3, 2, 0]));
    public static readonly Dither SierraLite = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(SierraLite)), DiffusionKernel.Normalized(2, [0, 0, 2, 1, 1, 0]));
    public static readonly Dither StevensonArce = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(StevensonArce)),
        DiffusionKernel.Normalized(4, [0, 0, 0, 0, 0, 32, 0, 12, 0, 26, 0, 30, 0, 16, 0, 12, 0, 26, 0, 12, 0, 5, 0, 12, 0, 12, 0, 5]));
    public static readonly Dither Stucki = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Stucki)), DiffusionKernel.Normalized(3, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2, 1, 2, 4, 2, 1]));

    public Either<ThresholdMap, DiffusionKernel> Pattern { get; }
}

public closed record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource {
        public int Count => int.Clamp(Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors);
    }

    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

public closed record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, Dither Method, float Amount, uint Period = 0u) : QuantizationScheme {
        public Transfer Encoding { get; init; } = new Transfer.Linear();
        public float Evenness { get; init; }
    }

    public sealed record Posterized : QuantizationScheme {
        public Quantizer Levels { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }
        public Transfer Encoding { get; init; } = new Transfer.Linear();

        private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

        [MethodShape]
        public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
            => Fault.Unless(cell > 0f && TensorPrimitives.IsFiniteAll([cell, amount, preserveHue]), ImagingReason.Range,
                (amount, preserveHue, cell)).Map(_ => new Posterized(levels, amount, preserveHue, cell));
    }

    public sealed record Palette(PaletteSource Source, Dither Method, float Strength, uint Period = 0u) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme {
        public Option<PixelExtent> Shown { get; init; }
    }
}
