using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics.Statistics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What decides between two levels at each pixel")]
public closed record DitherPattern {
    [Description("Nothing, so each pixel takes the nearest level")]
    public sealed record Rounding : DitherPattern;

    [Description("Thresholds that repeat over the picture")]
    public sealed record Ordered : DitherPattern {
        public ReadOnlyMemory2D<float> Thresholds { get; }

        public Ordered(ReadOnlyMemory2D<float> thresholds) => Thresholds = thresholds.ToArray();

        internal Ordered(int side, IEnumerable<double> order) {
            double count = (double)side * side;
            float[] thresholds = [.. order.Ranks(RankDefinition.First).Select(rank => (float)((rank - 0.5d) / count - 0.5d))];
            Thresholds = new(thresholds, side, side);
        }
    }

    public sealed record WhiteNoise : DitherPattern;

    [Description("Noise spread evenly over a tile that repeats")]
    public sealed record Mask(PixelExtent Extent, ProceduralField.NoiseMask Noise) : DitherPattern {
        public Picture Values => new Picture.Generated(Extent, Noise with { Domain = Noise_mask_domain_code.uniform });
    }

    [Description("Spreads what each pixel loses over the pixels still to be written")]
    public sealed record Diffusion : DitherPattern {
        public ReadOnlyMemory2D<float> Weights { get; }
        public int Offset { get; }

        private Diffusion(ReadOnlyMemory2D<float> weights, int offset) => (Weights, Offset) = (weights, offset);

        [MethodShape]
        public static Fin<Diffusion> Validated(ReadOnlyMemory2D<float> weights, int offset)
            => (PixelExtent.Validated(weights.Width, weights.Height), Fault.Unless(offset >= 0 && offset < weights.Width, ImagingReason.Range, offset))
                .Apply(static (extent, _) => extent).As()
                .Bind(Fin<Diffusion> (extent) => {
                    float[,] copied = weights.ToArray();
                    ReadOnlySpan<float> values = copied.AsSpan();
                    return TensorPrimitives.Min(values) >= 0f && TensorPrimitives.Sum(values) is > 0f and < float.PositiveInfinity && !values[..(offset + 1)].ContainsAnyExcept(0f)
                        ? new Diffusion(copied, offset)
                        : Fault.Of(ImagingReason.Range, (extent, offset));
                });

        internal static Diffusion Normalized(int rows, ReadOnlySpan<byte> weights, Option<float> divisor = default) {
            int width = weights.Length / rows;
            float[] scaled = GC.AllocateUninitializedArray<float>(weights.Length);
            TensorPrimitives.ConvertSaturating(weights, scaled.AsSpan());
            TensorPrimitives.Divide(scaled.AsSpan(), divisor.IfNone(TensorPrimitives.Sum(scaled)), scaled.AsSpan());
            return new Diffusion(new(scaled, rows, width), (width - 1) / 2);
        }
    }

    public static Mask BlueNoise { get; } = new(PixelExtent.Validated(64, 64).ThrowIfFail(), new ProceduralField.NoiseMask());

    [Description("Pixels after which the pattern repeats, none for one that runs over the whole picture")]
    public Option<int> Repeat
        => this switch {
            Rounding => Some(1),
            Ordered ordered => Some(ordered.Thresholds.Width),
            Mask mask when mask.Extent.Width == mask.Extent.Height => Some(mask.Extent.Width),
            Mask or WhiteNoise or Diffusion => None,
        };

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

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Off)), new DitherPattern.Rounding());
    public static readonly Dither WhiteNoise = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(WhiteNoise)), new DitherPattern.WhiteNoise());
    public static readonly Dither BlueNoise = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(BlueNoise)), DitherPattern.BlueNoise);
    public static readonly Dither Bayer2 = new("bayer-2", DitherPattern.Bayer(2).ThrowIfFail());
    public static readonly Dither Ordered3 = new("ordered-3", DitherPattern.Bayer(3).ThrowIfFail());
    public static readonly Dither Bayer4 = new("bayer-4", DitherPattern.Bayer(4).ThrowIfFail());
    public static readonly Dither Bayer8 = new("bayer-8", DitherPattern.Bayer(8).ThrowIfFail());
    public static readonly Dither Bayer16 = new("bayer-16", DitherPattern.Bayer(16).ThrowIfFail());
    public static readonly Dither ClusteredDot4 = new("clustered-dot-4", DitherPattern.ClusteredDot(4).ThrowIfFail());
    public static readonly Dither ClusteredDot8 = new("clustered-dot-8", DitherPattern.ClusteredDot(8).ThrowIfFail());
    public static readonly Dither Lines4 = new("lines-4", DitherPattern.Lines(4).ThrowIfFail());
    public static readonly Dither DiagonalLines4 = new("diagonal-lines-4", DitherPattern.DiagonalLines(4).ThrowIfFail());
    public static readonly Dither FloydSteinberg = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(FloydSteinberg)), DitherPattern.Diffusion.Normalized(2, [0, 0, 7, 3, 5, 1]));
    public static readonly Dither Atkinson = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Atkinson)), DitherPattern.Diffusion.Normalized(3, [0, 0, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0], divisor: 8f));
    public static readonly Dither Burkes = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Burkes)), DitherPattern.Diffusion.Normalized(2, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2]));
    public static readonly Dither JarvisJudiceNinke = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(JarvisJudiceNinke)),
        DitherPattern.Diffusion.Normalized(3, [0, 0, 0, 7, 5, 3, 5, 7, 5, 3, 1, 3, 5, 3, 1]));
    public static readonly Dither Sierra2 = new("sierra-2", DitherPattern.Diffusion.Normalized(2, [0, 0, 0, 4, 3, 1, 2, 3, 2, 1]));
    public static readonly Dither Sierra3 = new("sierra-3", DitherPattern.Diffusion.Normalized(3, [0, 0, 0, 5, 3, 2, 4, 5, 4, 2, 0, 2, 3, 2, 0]));
    public static readonly Dither SierraLite = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(SierraLite)), DitherPattern.Diffusion.Normalized(2, [0, 0, 2, 1, 1, 0]));
    public static readonly Dither StevensonArce = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(StevensonArce)),
        DitherPattern.Diffusion.Normalized(4, [0, 0, 0, 0, 0, 32, 0, 12, 0, 26, 0, 30, 0, 16, 0, 12, 0, 26, 0, 12, 0, 5, 0, 12, 0, 12, 0, 5]));
    public static readonly Dither Stucki = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Stucki)), DitherPattern.Diffusion.Normalized(3, [0, 0, 0, 8, 4, 2, 4, 8, 4, 2, 1, 2, 4, 2, 1]));

    public DitherPattern Pattern { get; }

    public static implicit operator DitherPattern(Dither method) => method.Pattern;
}

public closed record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, DitherPattern Pattern, float Amount, uint Period = 0u) : QuantizationScheme {
        public Transfer Encoding { get; init; } = new Transfer.Linear();
        public float Evenness { get; init; }
    }

    public sealed record Jpeg(Video.Jpeg Coding, int Generations, Option<PixelExtent> Coded, Transfer Encoding) : QuantizationScheme {
        public Option<PixelExtent> Shown { get; init; }
    }
}

public sealed record OutputDither(Dither Method, [property: Range(0f, 2f), Usual(0d, 2d)] float Amount = 1f) : IEffect<OutputDither> {
    public static OutputDither Default { get; } = new(Dither.BlueNoise);

    [Description("0 keeps the mean light of every level, 1 gives every level noise of equal strength")]
    public float Evenness { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Refreshed => Amount is not 0f && Method.Pattern is not (DitherPattern.Rounding or DitherPattern.Diffusion);

    public EffectNeeds Needs => Refreshed ? Clock.Reseeding : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context) => Amount is 0f ? new EffectReach(0) : Method.Pattern.Repeat.Map(static pixels => new EffectReach(0, pixels));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Map(EffectResult (levels) => new Picture.Quantized(input, new QuantizationScheme.Uniform(
            levels, Method, Amount, Refreshed ? Clock.At(context).Period : 0u) { Encoding = context.Signal, Evenness = Evenness }));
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

public sealed record Posterize(
    [property: Description("Levels each color channel rounds to")][property: Range(2d, double.PositiveInfinity), Usual(2d, 24d)] int Levels = 9,
    [property: Description("0 posterizes each channel alone, 1 keeps the hue of each light")] float RetainHue = 0f,
    [property: Description("Ordered dither added before rounding, in steps of one level")] float DitherStrength = 0f) : IEffect<Posterize> {
    public static Posterize Default { get; } = new();

    [Description("Side of one ordered dither cell, one pixel unless set")]
    public Option<ShortSideLength> DitherCell { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from levels in Quantizer.Validated(Levels)
           from scheme in Posterized.Validated(levels, DitherStrength, RetainHue, DitherCell.Map(cell => (float)cell.Pixels(context.Canvas)).IfNone(1f))
           select Some<EffectResult>(new Picture.Quantized(input, scheme with { Encoding = context.Signal }));
}
