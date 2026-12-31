using System.Numerics;
using BenchmarkDotNet.Attributes;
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
        ViewTransform.AcesFitted.Formed(ColorEncoding.Linear(Gamut.Acescg), DisplayDevice.DisplayP3.Encoding),
    ];

    private static readonly Picture s_fusedPrefix = s_lookPrefix.Fold(
        new Picture.Frame(), static (Picture input, ColorTransform step) => new Picture.Transformed(input, step));

    private static readonly Picture s_retainedPrefix = s_lookPrefix.Fold(
        new Picture.Frame(), static (Picture input, ColorTransform step) => new Picture.Retained(new Picture.Transformed(input, step)));

    private static readonly Picture s_fusedLook = new Picture.Transformed(s_fusedPrefix, Exposure(0.25f));
    private static readonly Picture s_retainedLook = new Picture.Retained(new Picture.Transformed(s_retainedPrefix, Exposure(0.25f)));
    private static readonly Reading<Unit> s_liveReadings = LiveReadings(s_fusedLook);

    [ParamsAllValues]
    public LookExecution Execution { get; init; }

    private protected override Pass PassAt(int slot) {
        Picture Tail(Picture prefix) => new Picture.Transformed(prefix, Exposure(0.15f + slot * 0.3f));
        return Execution switch {
            LookExecution.FusedLook => new(s_fusedLook, 2, s_retainedLook),
            LookExecution.RetainedLook => new(s_retainedLook, 7, s_fusedLook),
            LookExecution.LookWithLiveReadings => new(s_fusedLook, 7, s_retainedLook) { Readings = s_liveReadings },
            LookExecution.InteractiveTailEdit => new(Tail(s_retainedPrefix), 2, Tail(s_fusedPrefix)) { ReusesSource = true },
        };
    }

    private protected override FramePixels Source(int seed)
        => Plates.Hdr(Extent, new PixelContent.Colors(AlphaConvention.Straight), seed, static pixel => pixel with { W = float.ScaleB(1f, float.ILogB(pixel.W)) });

    [Benchmark]
    public Unit Encode() => SubmitNextFrame();

    private static ColorTransform.Affine Exposure(float stops) => new(Matrix4x4.CreateScale(float.Exp2(stops)));
}
