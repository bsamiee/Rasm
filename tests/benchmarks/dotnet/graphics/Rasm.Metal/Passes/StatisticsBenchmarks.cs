using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StatisticsCase(string Name, Func<PixelPass, Measurement> Measurement, Func<PixelExtent, PixelExtent> Output, Func<FrameTextures, Vector4[], bool> Holds) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Statistics")]
public class StatisticsBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public Resolution Size { get; init; }

    [ParamsSource(nameof(Cases))]
    public StatisticsCase Case { get; init; } = Cases().First();

    public static IEnumerable<StatisticsCase> Cases() => [
        new("white", static _ => new Measurement.Luminance(FrameStatistic.White, Gamut.Acescg), static _ => MetalFixtures.Texel, static (_, white) => white is [{ X: > 0f and < float.PositiveInfinity }]),
        new("comparison", static pass => new Measurement.Comparison(new PixelPass.Point(pass, new ColorTransform.Affine(Matrix4x4.CreateTranslation(0.1f, 0.1f, 0.1f)))),
            static extent => PixelExtent.Validated(extent.Width, extent.Height + 1).ThrowIfFail(), Compared),
    ];

    private PixelPass? _source;
    private Measurement? _measurement;

    [GlobalSetup(Target = nameof(Encode))]
    public void Prepare() {
        PixelPass source = new PixelPass.Frame().Opaque;
        Start(new PixelPass.Measured(source, Case.Measurement(source)), MetalFixtures.Plates(Size.Extent, [211u, 212u], Case.Output(Size.Extent)), Case.Holds, Case.Name);
    }

    [GlobalSetup(Target = nameof(Measure))]
    public void PrepareMeasurement() {
        _source = MetalFixtures.Data(Size.Extent, MetalFixtures.Plate(Size.Extent, 213u)).Opaque;
        _measurement = Case.Measurement(_source);
        _ = Verified();
    }

    [Benchmark]
    public MeasuredValue Measure() {
        MeasuredValue result = PassEncoder.Measure(ProceduralFixtures.Required(_source), ProceduralFixtures.Required(_measurement)).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return result;
    }

    private protected override Unit Verified()
        => Optional(_measurement).Iter(_ => DigestValidator.Require(Case.Name, Measure() is MeasuredValue.Statistic { Value.X: > 0f and < float.PositiveInfinity }
            or MeasuredValue.Comparison { Psnr: > 30d and < 45d, Nrmse.IsSome: true }));

    private static bool Compared(FrameTextures frame, Vector4[] strip)
        => (strip[(int)(frame.Read.Width * frame.Read.Height)], 3d * frame.Read.Width * frame.Read.Height) switch {
            var (totals, count) => double.Sqrt(totals.X / count) is > 0.099d and < 0.101d and var rmse
                && double.Sqrt(totals.X / totals.Y) is > 0.01d and < 0.5d
                && 10d * double.Log10(double.Max(1d, totals.Z) * double.Max(1d, totals.Z) / (rmse * rmse)) is > 30d and < 45d,
        };
}
