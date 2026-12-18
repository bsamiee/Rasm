using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LookExecution {
    FusedLook,
    RetainedLook,
    InteractiveTailEdit,
    HalfFloatPresent,
    LookWithLiveReadings,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("PassEncoder")]
public class PassEncoderBenchmarks : FramePassBenchmarks {
    private static readonly Seq<ColorTransform> s_lookPrefix = [
        Exposure(0.35f),
        (GradingPrimary.Neutral(GradingStyle.Linear) with { Contrast = GradingRgbm.Unit with { Master = 1.15f }, Saturation = 1.08f })
            .Graded(GradingStyle.Linear, Gamut.Acescg)
            .IfNone(static () => throw new InvalidOperationException("Primary grade transform missing.")),
        new ColorTransform.GamutCompression(GamutCompression.Reference),
        (GradingTone.Neutral(GradingStyle.Linear) with { SContrast = 1.12f })
            .Graded(GradingStyle.Linear)
            .IfNone(static () => throw new InvalidOperationException("Tone zones transform missing.")),
        ViewTransform.AcesFitted.Formed(new(Gamut.Acescg, new Transfer.Linear()), DisplayDevice.DisplayP3.Encoding),
    ];
    private static readonly PixelPass s_fusedPrefix = s_lookPrefix.Fold(
        new PixelPass.Frame(), static (PixelPass input, ColorTransform step) => new PixelPass.Point(input, step));
    private static readonly PixelPass s_retainedPrefix = s_lookPrefix.Fold(
        new PixelPass.Frame(), static (PixelPass input, ColorTransform step) => new PixelPass.Retained(new PixelPass.Point(input, step)));
    private static readonly PixelPass s_fusedLook = new PixelPass.Point(s_fusedPrefix, Exposure(0.25f));
    private static readonly PixelPass s_retainedLook = new PixelPass.Retained(new PixelPass.Point(s_retainedPrefix, Exposure(0.25f)));
    private static readonly Seq<PixelPass.Measured> s_liveReadings = [
        new(s_fusedLook, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg)),
        new(s_fusedLook, new Measurement.Percentiles(0.01f, 0.99f, Gamut.Acescg)),
        new(s_fusedLook, new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
        new(s_fusedLook, new Measurement.Scope(Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail())),
    ];

    [ParamsAllValues]
    public LookExecution Execution { get; init; }

    private protected override MTLPixelFormat TargetFormat => Execution is LookExecution.HalfFloatPresent ? MTLPixelFormat.RGBA16Float : MTLPixelFormat.RGBA32Float;

    private protected override Seq<PixelPass.Measured> Readings => Execution is LookExecution.LookWithLiveReadings ? s_liveReadings : [];

    private protected override bool ReusesSource => Execution is LookExecution.InteractiveTailEdit;

    private protected override FramePixels Source(uint seed)
        => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Straight),
            PixelSamples.Fill(Plates.Hdr(Extent, seed).Select(static pixel => pixel with { W = float.ScaleB(1f, float.ILogB(pixel.W)) }).ToArray()));

    private protected override int ExpectedStages
        => Execution switch {
            LookExecution.FusedLook or LookExecution.InteractiveTailEdit or LookExecution.HalfFloatPresent => 2,
            LookExecution.RetainedLook or LookExecution.LookWithLiveReadings => 7,
        };

    private protected override PixelPass PassAt(int slot)
        => Execution switch {
            LookExecution.FusedLook or LookExecution.HalfFloatPresent or LookExecution.LookWithLiveReadings => s_fusedLook,
            LookExecution.RetainedLook => s_retainedLook,
            LookExecution.InteractiveTailEdit => new PixelPass.Point(s_retainedPrefix, Exposure(TailStops(slot))),
        };

    private protected override Option<PixelPass> Equivalent(int slot)
        => Execution switch {
            LookExecution.FusedLook or LookExecution.LookWithLiveReadings => s_retainedLook,
            LookExecution.RetainedLook or LookExecution.HalfFloatPresent => s_fusedLook,
            LookExecution.InteractiveTailEdit => new PixelPass.Point(s_fusedPrefix, Exposure(TailStops(slot))),
        };

    [Benchmark]
    public MTLCommandBufferStatus Encode() => SubmitNextFrame();

    private static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));

    private static float TailStops(int slot) => 0.15f + slot * 0.3f;
}
