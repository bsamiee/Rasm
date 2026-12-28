using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Editing.Values;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum LookExecution {
    FusedLook,
    RetainedLook,
    InteractiveTailEdit,
    LookWithLiveReadings,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("MetalRenderer")]
public class MetalRendererBenchmarks : FramePassBenchmarks {
    private static readonly Seq<ColorTransform> s_lookPrefix = [
        Exposure(0.35f),
        new GradingPrimary.Linear { Contrast = GradingRgbm.Unit with { Master = 1.15f }, Saturation = 1.08f }.Graded(Gamut.Acescg)
            .IfNone(static () => throw new InvalidOperationException("Primary grade transform missing.")),
        new ColorTransform.GamutCompression(GamutCompression.Reference),
        (ToneZones.Default with { Contrast = 1.12f })
            .Graded(GradingStyle.Linear)
            .IfNone(static () => throw new InvalidOperationException("Tone zones transform missing.")),
        ViewTransform.AcesFitted.Formed(new(Gamut.Acescg, new Transfer.Linear()), DisplayDevice.DisplayP3.Encoding),
    ];
    private static readonly Picture s_fusedPrefix = s_lookPrefix.Fold(
        new Picture.Frame(), static (Picture input, ColorTransform step) => new Picture.Transformed(input, step));
    private static readonly Picture s_retainedPrefix = s_lookPrefix.Fold(
        new Picture.Frame(), static (Picture input, ColorTransform step) => new Picture.Retained(new Picture.Transformed(input, step)));
    private static readonly Picture s_fusedLook = new Picture.Transformed(s_fusedPrefix, Exposure(0.25f));
    private static readonly Picture s_retainedLook = new Picture.Retained(new Picture.Transformed(s_retainedPrefix, Exposure(0.25f)));
    private static readonly Reading<Unit> s_liveReadings = (
            s_fusedLook.Read(new Measurement.Luminance(FrameStatistic.MeanColor) { Working = Gamut.Acescg }),
            s_fusedLook.Read(new Measurement.Percentiles(Fraction.Create(0.01f), Fraction.Create(0.99f)) { Working = Gamut.Acescg }),
            s_fusedLook.Read(new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
            s_fusedLook.Read(new Measurement.Histogram(HistogramScale.Highlights(binsPerStop: 16, topStop: 8).ThrowIfFail()) { Working = Gamut.Acescg }))
        .Apply(static (_, _, _, _) => unit).As();

    [ParamsAllValues]
    public LookExecution Execution { get; init; }

    private protected override Reading<Unit> Readings => Execution is LookExecution.LookWithLiveReadings ? s_liveReadings : base.Readings;

    private protected override bool ReusesSource => Execution is LookExecution.InteractiveTailEdit;

    private protected override FramePixels Source(int seed)
        => Plates.Hdr(Extent, new PixelContent.Colors(AlphaConvention.Straight), seed, static pixel => pixel with { W = float.ScaleB(1f, float.ILogB(pixel.W)) });

    private protected override int ExpectedStages
        => Execution switch {
            LookExecution.FusedLook or LookExecution.InteractiveTailEdit => 2,
            LookExecution.RetainedLook or LookExecution.LookWithLiveReadings => 7,
        };

    private protected override Picture PassAt(int slot)
        => Execution switch {
            LookExecution.FusedLook or LookExecution.LookWithLiveReadings => s_fusedLook,
            LookExecution.RetainedLook => s_retainedLook,
            LookExecution.InteractiveTailEdit => new Picture.Transformed(s_retainedPrefix, Exposure(TailStops(slot))),
        };

    private protected override Option<Picture> Equivalent(int slot)
        => Execution switch {
            LookExecution.FusedLook or LookExecution.LookWithLiveReadings => s_retainedLook,
            LookExecution.RetainedLook => s_fusedLook,
            LookExecution.InteractiveTailEdit => new Picture.Transformed(s_fusedPrefix, Exposure(TailStops(slot))),
        };

    [Benchmark]
    public Unit Encode() => SubmitNextFrame();

    private static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));

    private static float TailStops(int slot) => 0.15f + slot * 0.3f;
}
