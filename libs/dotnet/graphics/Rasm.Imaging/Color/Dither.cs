using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics.Statistics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DitherPattern {
    public sealed record Ordered : DitherPattern {
        public ReadOnlyMemory2D<float> Thresholds { get; }

        public Ordered(ReadOnlyMemory2D<float> thresholds) => Thresholds = thresholds.ToArray();

        internal Ordered(int side, Func<int, int, double> order) {
            double count = (double)side * side;
            IEnumerable<double> values = from row in Enumerable.Range(0, side) from column in Enumerable.Range(0, side) select order(column, row);
            float[] thresholds = [.. values.Ranks(RankDefinition.First).Select(rank => (float)((rank - 0.5d) / count - 0.5d))];
            Thresholds = new(thresholds, side, side);
        }
    }

    public sealed record Noise(Option<(PixelExtent Extent, NoiseMask Mask)> Tile = default) : DitherPattern {
        public Option<Picture> Values => Tile.Map(static Picture (tile) => new Picture.Generated(tile.Extent, tile.Mask with { Domain = NoiseMaskDomain.Uniform }));
    }

    public sealed record Diffusion(ErrorDiffusion Errors) : DitherPattern;

    public static Noise BlueNoise { get; } = new(Some((PixelExtent.Validated(64, 64).ThrowIfFail(), new NoiseMask())));

    public static Fin<Ordered> Bayer(int side)
        => Interleaved(side, static (digits, column, row) => digits[row] | ((digits[row] ^ digits[column]) << 1));

    public static Fin<Ordered> ClusteredDot(int side)
        => Ranked(side, (column, row) => Vector2.DistanceSquared(new(column, row), new(0.5f * (side - 1))) + float.Atan2(row - 0.5f * (side - 1), column - 0.5f * (side - 1)) / (4f * float.Pi));

    public static Fin<Ordered> Lines(int side) => Interleaved(side, static (digits, _, row) => digits[row]);

    public static Fin<Ordered> DiagonalLines(int side) => Interleaved(side, static (digits, column, row) => digits[(column + row) % digits.Length]);

    public static Fin<Ordered> Ranked(int side, Func<int, int, double> order) => Square(side).Map(extent => new Ordered(extent.Width, order));

    private static Fin<Ordered> Interleaved(int side, Func<int[], int, int, int> order)
        => Square(side).Map(extent => {
            int levels = int.Log2(extent.Width - 1) + 1;
            int[] digits = [.. Enumerable.Range(0, extent.Width).Select(value => Enumerable.Range(0, levels).Aggregate(0, (bits, level) => (bits << 2) | ((value >> level) & 1)))];
            return new Ordered(extent.Width, (column, row) => order(digits, column, row));
        });

    private static Fin<PixelExtent> Square(int side) => Fault.Unless(side >= 2, ImagingReason.Range, side).Bind(_ => PixelExtent.Validated(side, side));
}

public sealed record NoiseMask(int Frames = 1, NoiseMaskDomain Domain = NoiseMaskDomain.Uniform, uint Seed = 0u) : PictureGenerator {
    public float Deviation { get; init; } = 1.9f;
    public float Persistence { get; init; } = 1.9f;
}

[SmartEnum<string>]
public sealed partial class Dither {
    public static readonly Dither Off = new(Preset.Key(), new DitherPattern.Ordered(1, static (_, _) => 0d));
    public static readonly Dither WhiteNoise = new(Preset.Key(), new DitherPattern.Noise());
    public static readonly Dither BlueNoise = new(Preset.Key(), DitherPattern.BlueNoise);
    public static readonly Dither Bayer2 = new(Preset.Key(), DitherPattern.Bayer(2).ThrowIfFail());
    public static readonly Dither Ordered3 = new(Preset.Key(), DitherPattern.Bayer(3).ThrowIfFail());
    public static readonly Dither Bayer4 = new(Preset.Key(), DitherPattern.Bayer(4).ThrowIfFail());
    public static readonly Dither Bayer8 = new(Preset.Key(), DitherPattern.Bayer(8).ThrowIfFail());
    public static readonly Dither Bayer16 = new(Preset.Key(), DitherPattern.Bayer(16).ThrowIfFail());
    public static readonly Dither ClusteredDot4 = new(Preset.Key(), DitherPattern.ClusteredDot(4).ThrowIfFail());
    public static readonly Dither ClusteredDot8 = new(Preset.Key(), DitherPattern.ClusteredDot(8).ThrowIfFail());
    public static readonly Dither Lines4 = new(Preset.Key(), DitherPattern.Lines(4).ThrowIfFail());
    public static readonly Dither DiagonalLines4 = new(Preset.Key(), DitherPattern.DiagonalLines(4).ThrowIfFail());
    public static readonly Dither FloydSteinberg = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.FloydSteinberg));
    public static readonly Dither Atkinson = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Atkinson));
    public static readonly Dither Burkes = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Burkes));
    public static readonly Dither JarvisJudiceNinke = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.JarvisJudiceNinke));
    public static readonly Dither Sierra2 = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Sierra2));
    public static readonly Dither Sierra3 = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Sierra3));
    public static readonly Dither SierraLite = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.SierraLite));
    public static readonly Dither StevensonArce = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.StevensonArce));
    public static readonly Dither Stucki = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Stucki));
    public static readonly Dither Droplets = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Droplets));
    public static readonly Dither Stencil = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.Stencil));
    public static readonly Dither SingleDots = new(Preset.Key(), new DitherPattern.Diffusion(ErrorDiffusion.SingleDots));

    public DitherPattern Pattern { get; }

    public static implicit operator DitherPattern(Dither method) => method.Pattern;
}

public closed record QuantizationScheme {
    public sealed record Uniform(Quantizer Levels, DitherPattern Pattern, float Amount, uint Period = 0u) : QuantizationScheme {
        public ColorEncoding Encoding { get; init; } = ColorEncoding.LinearSrgb;
        public float Evenness { get; init; }
        public float PreserveHue { get; init; }
        public float Cell { get; init; } = 1f;
        public Point First { get; init; }
    }

    public sealed record Palettized(Either<PaletteClustering, Picture> Colors, DitherPattern Pattern, float Strength, uint Period = 0u) : QuantizationScheme {
        public Point First { get; init; }
    }

    public sealed record Jpeg(Seq<Video.JpegSave> Saves) : QuantizationScheme;

    internal Option<EffectReach> Reach(EffectContext context)
        => this switch {
            Uniform { Amount: 0f } or Uniform { Pattern: not DitherPattern.Diffusion } => new EffectReach(0),
            Palettized { Colors.IsRight: true, Strength: 0f } or Palettized { Colors.IsRight: true, Pattern: not DitherPattern.Diffusion } => new EffectReach(0),
            Uniform or Palettized or Jpeg => context.Reach(this),
        };
}

public sealed record OutputDither(Dither Method, [property: Range(0f, 2f)][property: Usual(0d, 2d)] float Amount = 1f) : IEffect<OutputDither> {
    public static OutputDither Default { get; } = new(Dither.BlueNoise);

    public float Evenness { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Refreshed => Amount is not 0f && Method != Dither.Off && Method.Pattern is not DitherPattern.Diffusion;
    public EffectNeeds Needs => Refreshed ? Clock.Reseeding : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Match(Some: levels => Rounded(levels, context).Reach(context), None: static () => new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Depth.Bind(static depth => depth.Levels).Map(EffectResult (levels) => new Picture.Quantized(input, Rounded(levels, context)));

    private QuantizationScheme.Uniform Rounded(Quantizer levels, EffectContext context)
        => new(levels, Method, Amount, Refreshed ? Clock.At(context).Period : 0u) { Encoding = context.Encoding, Evenness = Evenness, First = context.Origin };
}

public sealed record Posterize(
    [property: Range(2d, double.PositiveInfinity)][property: Usual(2d, 24d)] int Levels = 9,
    [property: Range(0f, 1f)] float RetainHue = 0f,
    [property: Range(0d, double.PositiveInfinity)][property: Usual(0d, 1d)] float DitherStrength = 0f)
    : IEffect<Posterize> {
    public static Posterize Default { get; } = new();

    public Dither Method { get; init; } = Dither.Bayer8;

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<ShortSideLength> DitherCell { get; init; }

    public Option<EffectReach> Reach(EffectContext context) => Quantizer.Validated(Levels).ToOption().Bind(levels => Rounded(levels, context).Reach(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Quantizer.Validated(Levels).Map(levels => Some<EffectResult>(new Picture.Quantized(input, Rounded(levels, context))));

    private QuantizationScheme.Uniform Rounded(Quantizer levels, EffectContext context)
        => new(levels, Method, DitherStrength) {
            Encoding = context.Encoding, PreserveHue = RetainHue, Cell = DitherCell.Map(cell => (float)cell.Pixels(context.Canvas)).IfNone(1f), First = context.Origin,
        };
}
