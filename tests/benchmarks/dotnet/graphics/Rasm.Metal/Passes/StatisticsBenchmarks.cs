using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StatisticsCase(string Name, Measurement Measurement, Func<FrameTextures, Vector4[], bool> Holds) {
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
        new("white", new Measurement.Luminance(FrameStatistic.White, Gamut.Acescg), static (_, white) => white is [{ X: > 0f and < float.PositiveInfinity }]),
        new("comparison", new Measurement.Comparison(new PixelPass.Point(new PixelPass.Frame().Opaque, new ColorTransform.Affine(Matrix4x4.CreateTranslation(0.1f, 0.1f, 0.1f)))), Compared),
    ];

    [GlobalSetup]
    public void Prepare()
        => Start(new PixelPass.Measured(new PixelPass.Frame().Opaque, Case.Measurement), MetalFixtures.Plates(Size.Extent, [211u, 212u], Statistics.Extent(Case.Measurement, Size.Extent)), Case.Holds, Case.Name);

    private static bool Compared(FrameTextures frame, Vector4[] strip)
        => (strip[(int)(frame.Read.Width * frame.Read.Height)], 3d * frame.Read.Width * frame.Read.Height) switch {
            var (totals, count) => double.Sqrt(totals.X / count) is > 0.099d and < 0.101d and var rmse
                && double.Sqrt(totals.X / totals.Y) is > 0.01d and < 0.5d
                && 10d * double.Log10(double.Max(1d, totals.Z) * double.Max(1d, totals.Z) / (rmse * rmse)) is > 30d and < 45d,
        };
}
