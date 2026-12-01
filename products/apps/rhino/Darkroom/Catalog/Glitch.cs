using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct GlitchOffsets(
    Vector2 Block, Vector2 Shift, float Jitter, float Density, float Tear, float TearPeriod, uint Blocked, int Seed, uint Period, uint Stream);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct GlitchCorruption(Vector2 Block, float Density, float Luma, float Chroma, int Seed, uint Period, uint Stream);

internal sealed record PixelSort(SortMetric Key, float Low, float High, SortDirection Direction) : IPixelStage<PixelSort> {
    public static PixelSort Default { get; } = new(SortMetric.Luma, 0f, 0.3f, SortDirection.Right);

    public static Fin<Option<PixelPass>> Pass(PixelSort state, PixelPass input, PassContext context) =>
        Some(state.Direction.Sorted(input, state.Key, context.Formed ? GradingStyle.Video : GradingStyle.Linear, context.Working, state.Low, state.High));
}

internal sealed record CodecDamage(int Quality, JpegColor ColorType, int Generations) : IPixelStage<CodecDamage> {
    public static CodecDamage Default { get; } = new(75, JpegColor.Ratio420, 1);

    public static CodecDamage Jpeg { get; } = Default with { Quality = 60, Coded = 360 };

    public static Seq<(string Name, Func<CodecDamage, CodecDamage> Look)> Looks { get; } = [(nameof(Jpeg), static _ => Jpeg)];

    public Option<int> Coded { get; init; }

    public static Fin<Option<PixelPass>> Pass(CodecDamage state, PixelPass input, PassContext context) =>
        state.Coded.Traverse(lines =>
                PixelExtent.Validated(int.CreateSaturating(double.Max(1d, double.Round((double)context.Extent.Width * lines / context.Extent.Height, MidpointRounding.ToEven))), lines)).As()
            .Map(size => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Jpeg(
                new RasterCodec.Jpeg(state.Quality, state.ColorType), state.Generations, size, VideoStandard.Encoding(context)))));
}

internal sealed record Glitch(
    ShortSideLength BlockWidth, ShortSideLength BlockHeight, float BlockDensity, ShortSideLength TearPeriod, float Split, Angle SplitDirection, float SplitJitter, float Slide,
    VideoStandard Matrix, float LumaCorruption, float ChromaCorruption, WrapMode Wrap, int Seed, Timing Timing, Hold Hold) : IPixelStage<Glitch> {
    private const uint Stream = 3u;

    public static Glitch Default { get; } = new(
        ShortSideLength.Create(1f / (5f * 0.1f)), ShortSideLength.Create(1f / 5f), 0f, ShortSideLength.Create(MathF.Tau / 20f), 0f, Angle.Zero, 0f, 0f, VideoStandard.Rec601, 0f, 0f,
        WrapMode.Periodic, 0, Timing.Default, Hold.MinValue);

    public static Glitch Corruption { get; } = Default with {
        BlockWidth = ShortSideLength.Create(0.03f * ReferenceFrame.GreaterSide),
        BlockHeight = ShortSideLength.Create(0.03f * ReferenceFrame.GreaterSide),
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Create(0.004f * ReferenceFrame.GreaterSide),
        ChromaCorruption = 0.6f,
        Hold = Hold.Create(Duration.FromSeconds(12d / 24d)),
    };

    public static Glitch BlockGlitch { get; } = Default with {
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Create(0.05f * ReferenceFrame.GreaterSide),
        Split = 0.03f * ReferenceFrame.GreaterSide,
        Hold = Hold.Create(Duration.FromSeconds(2d / 24d)),
    };

    public static Seq<(string Name, Func<Glitch, Glitch> Look)> Looks { get; } = [(nameof(Corruption), static _ => Corruption), (nameof(BlockGlitch), static _ => BlockGlitch)];

    public Option<ShortSideLength> BlockShift { get; init; }
    public Option<ShortSideLength> BlockLift { get; init; }
    public Option<ShortSideLength> Tear { get; init; }

    private bool Blocks => BlockDensity is not 0f && (BlockShift.IsSome || BlockLift.IsSome);

    private bool Moves => Blocks || Tear.IsSome;

    private bool Corrupts => BlockDensity is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f);

    public static Fin<Option<PixelPass>> Pass(Glitch state, PixelPass input, PassContext context) =>
        (state.Displaced(input, context), state.Corrupts) switch {
            (var displaced, true) => state.Matrix.Decomposed(displaced.IfNone(input), context, signal => state.Corrupted(signal, context)).Map(static corrupted => Some(corrupted)),
            (var displaced, false) => displaced,
        };

    private Option<PixelPass> Displaced(PixelPass input, PassContext context) =>
        (Split is not 0f, Moves, Plane: Offsets(context)) switch {
            (true, _, var plane) => Some<PixelPass>(new PixelPass.Warped(
                input,
                CoordinateMap.Integrated(
                    context.Integration,
                    tau => Sample(plane, 1d - Slide + (Slide * tau), Vector4.UnitX),
                    tau => Sample(plane, (Slide * (1d - tau)) - 1d, Vector4.UnitZ))
                .Add(Sample(plane, 0d, new Vector4(0f, 1f, 0f, 1f))))),
            (false, true, var plane) => Some<PixelPass>(new PixelPass.Warped(input, [new WarpSample(Moved(plane), Vector4.One)])),
            (false, false, _) => None,
        };

    private PixelPass.Kernel Offsets(PassContext context) =>
        new(new PixelKernel<GlitchOffsets>(new GlitchOffsets(
                Block(context.Extent), new Vector2((float)BlockShift.Pixels(context.Extent), (float)BlockLift.Pixels(context.Extent)), SplitJitter, BlockDensity, (float)Tear.Pixels(context.Extent),
                (float)TearPeriod.Pixels(context.Extent), Convert.ToUInt32(Blocks), Seed, Hold.Period(Timing.At(context)), Stream)),
            [], context.Extent);

    private WarpSample Sample(PixelPass.Kernel plane, double share, Vector4 gains) =>
        (Reach: (float)(share * Split * plane.Extent.ShortSide), Along: float.SinCos((float)SplitDirection.Radians.ToDouble())) switch {
            var (reach, along) => new CoordinateMap.Offsets(
                plane, new Matrix4x4(0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, -reach * along.Cos, reach * along.Sin, 0f, 0f, 0f, 0f, 0f, 1f), Sampling.Linear, (Wrap, Wrap)) switch {
                    var split => new WarpSample(Moves ? new CoordinateMap.Composed(Moved(plane), split) : split, gains),
                },
        };

    private CoordinateMap.Offsets Moved(PixelPass.Kernel plane) => new(plane, Matrix4x4.CreateScale(1f, 1f, 0f), Sampling.Nearest, (Wrap, Wrap));

    private PixelPass.Kernel Corrupted(PixelPass signal, PassContext context) =>
        new(new PixelKernel<GlitchCorruption>(new GlitchCorruption(
                Block(context.Extent), BlockDensity, LumaCorruption, ChromaCorruption, Seed, Hold.Period(Timing.At(context)), Stream)),
            [signal], context.Extent);

    private Vector2 Block(PixelExtent extent) => new((float)BlockWidth.Pixels(extent), (float)BlockHeight.Pixels(extent));
}
