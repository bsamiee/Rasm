using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics.Statistics;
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
    public sealed record Ordered : ThresholdMap {
        public ReadOnlyMemory2D<float> Thresholds { get; }

        public Ordered(ReadOnlyMemory2D<float> thresholds) => Thresholds = thresholds.ToArray();

        internal Ordered(int side) {
            int depth = int.Log2(side - 1) + 1;
            int[] digits = [.. Enumerable.Range(0, side).Select(value =>
                Enumerable.Range(0, depth).Aggregate(0, (bits, level) => (bits << 2) | ((value >> level) & 1)))];
            IEnumerable<double> order = from row in digits from column in digits select 1d + (row | ((row ^ column) << 1));
            IEnumerable<double> ranks = int.IsPow2(side) ? order : order.Ranks();
            double count = (double)side * side;
            float[] thresholds = [.. ranks.Select(rank => (float)((rank - 0.5d) / count - 0.5d))];
            Thresholds = new(thresholds, side, side);
        }
    }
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
        => Fault.Unless(side >= 2, ImagingReason.Range, side).Bind(_ => PixelExtent.Validated(side, side)).Map(static extent => new Ordered(extent.Width));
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
    public sealed record Uniform(Quantizer Levels, Dither Method, float Amount, uint Period = 0u) : QuantizationScheme;

    public sealed record Posterized : QuantizationScheme {
        private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

        public Quantizer Levels { get; }
        public float Amount { get; }
        public float PreserveHue { get; }
        public float Cell { get; }

        [MethodShape]
        public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
            => Fault.Unless(cell > 0f && TensorPrimitives.IsFiniteAll([cell, amount, preserveHue]), ImagingReason.Range,
                (amount, preserveHue, cell)).Map(_ => new Posterized(levels, amount, preserveHue, cell));
    }

    public sealed record Palette(PaletteSource Source, Dither Method, float Strength, uint Period = 0u) : QuantizationScheme;
    public sealed record Jpeg(RasterCodec.Jpeg Codec, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme;
}
