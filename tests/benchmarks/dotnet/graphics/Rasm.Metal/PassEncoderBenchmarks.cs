using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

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
        new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(0.35f))),
        (GradingPrimary.Neutral(GradingStyle.Linear) with { Contrast = GradingRgbm.Unit with { Master = 1.15f }, Saturation = 1.08f })
            .Graded(GradingStyle.Linear, Gamut.Acescg)
            .IfNone(static () => throw new InvalidOperationException("Primary grade transform missing.")),
        new ColorTransform.GamutCompression(GamutCompression.Reference),
        (GradingTone.Neutral(GradingStyle.Linear) with { SContrast = 1.12f })
            .Graded(GradingStyle.Linear)
            .IfNone(static () => throw new InvalidOperationException("Tone zones transform missing.")),
        ViewTransform.AcesFitted.Formed(new(Gamut.Acescg, new Transfer.Linear()), DisplayDevice.DisplayP3.Encoding),
    ];
    private static readonly PixelPass s_fusedLook = new PixelPass.Point(
        s_lookPrefix.Fold(new PixelPass.Frame(), static (PixelPass input, ColorTransform step) => new PixelPass.Point(input, step)),
        new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(0.25f))));
    private static readonly PixelPass s_retainedPrefix = s_lookPrefix.Fold(
        new PixelPass.Frame(), static (PixelPass input, ColorTransform step) => new PixelPass.Retained(new PixelPass.Point(input, step)));
    private static readonly PixelPass s_retainedLook = new PixelPass.Retained(
        new PixelPass.Point(s_retainedPrefix, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(0.25f)))));
    private static readonly Seq<PixelPass.Measured> s_liveReadings = [
        new(s_fusedLook, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg)),
        new(s_fusedLook, new Measurement.Percentiles(0.01f, 0.99f, Gamut.Acescg)),
        new(s_fusedLook, new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
        new(s_fusedLook, new Measurement.Scope(Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail())),
    ];

    [ParamsAllValues]
    public LookExecution Regime { get; init; }

    private protected override MTLPixelFormat TargetFormat => Regime is LookExecution.HalfFloatPresent ? MTLPixelFormat.RGBA16Float : MTLPixelFormat.RGBA32Float;

    private protected override Seq<PixelPass.Measured> Readings => Regime is LookExecution.LookWithLiveReadings ? s_liveReadings : [];

    private protected override bool ReusesSource => Regime is LookExecution.InteractiveTailEdit;

    private protected override Option<int> ExpectedStages
        => Regime switch {
            LookExecution.FusedLook or LookExecution.InteractiveTailEdit or LookExecution.HalfFloatPresent => 2,
            LookExecution.RetainedLook or LookExecution.LookWithLiveReadings => 7,
        };

    private protected override PixelPass PassAt(int slot)
        => Regime switch {
            LookExecution.FusedLook or LookExecution.HalfFloatPresent or LookExecution.LookWithLiveReadings => s_fusedLook,
            LookExecution.RetainedLook => s_retainedLook,
            LookExecution.InteractiveTailEdit => new PixelPass.Point(s_retainedPrefix, new ColorTransform.Affine(Matrix4x4.CreateScale(float.Exp2(0.15f + slot * 0.3f)))),
        };

    [Benchmark]
    public MTLCommandBufferStatus Encode() => SubmitNextFrame();
}
