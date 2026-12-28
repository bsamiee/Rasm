using System.Numerics;
using CsCheck;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Testing;
using Xunit;

namespace Rasm.Skia.Charts.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SeriesTests {

    // --- [HISTOGRAMS]

    [Fact]
    public void EachBoundarySampleBelongsOnlyToTheBinItCloses()
        => Gen.Int[-2, 6].Array[0, 64].Sample(static halves => {
            float[] values = [0f, 1f, 1f, 2f, float.NaN, float.PositiveInfinity, .. halves.Select(static half => half / 2f)];
            Series series = Series.Histogram("Reading", values, edges: Some<Seq<float>>([0f, 1f, 2f]));

            Assert.Equal([values.Count(static value => value is >= 0f and <= 1f), values.Count(static value => value is > 1f and <= 2f)],
                Plotted<Figure.Bars>(series).Values.Items.ToArray());
        });

    public static TheoryData<float[]> InvalidHistogramCuts => [new([0f]), new([0f, 0f, 1f]), new([1f, 0f]), new([0f, float.PositiveInfinity])];

    [Theory]
    [MemberData(nameof(InvalidHistogramCuts))]
    public void HistogramRefusesCutsThatCannotDefineOrderedFiniteBins(float[] cuts)
        => Expect.FailedReason(Histogram.Of(new Samples(cuts), edges: Some(toSeq(cuts))), ChartReason.Order);

    [Fact]
    public void AHistogramReachesExactlyAcrossItsBinsFromOneBinUp()
        => Gen.Int[-8, 8].Select(Gen.Int[1, 8], Gen.Int[1, 4]).Sample(static (low, width, bins) => {
            Seq<float> cuts = toSeq(Enumerable.Range(0, bins + 1).Select(index => (float)(low + index * width)));
            Series series = Series.Histogram<float>("Reading", [low + width / 2f], edges: Some(cuts));

            AxisRange reach = Assert.Single(Plotted<Figure.Bars>(series).Extent(PhysicalAxis.Horizontal).Range.ToSeq());

            Assert.Equal(low, reach.From);
            Assert.Equal(low + bins * width, reach.To);
        });

    // --- [ESTIMATES]

    [Fact]
    public void GaussianDensityNormalizesByBandwidthAndFiniteSampleCount() {
        const float Bandwidth = 0.5f;
        Series series = Series.Density<float>("Reading", [-1f, 1f, float.NaN], Factor.Validated(Bandwidth).ThrowIfFail(),
            AxisRange.Validated(-1f, 1f).ThrowIfFail(), count: 3);
        ReadOnlySpan<float> actual = Plotted<Figure.Curve>(series).Samples.Items.AsSpan();

        float atSample = (1f + float.Exp(-8f)) / MathF.Sqrt(2f * MathF.PI);
        float between = 2f * float.Exp(-2f) / MathF.Sqrt(2f * MathF.PI);
        Expect.Close([atSample, between, atSample], actual, 1e-6f);
    }

    [Fact]
    public void QuadraticRegressionKeepsLocalShapeAtALargeAbscissa() {
        const float Origin = 1_048_576f;
        Seq<Vector2> points = [new(Origin, 1f), new(Origin + 1f, 4f), new(Origin + 2f, 9f), new(Origin + 3f, 16f), new(Origin + 4f, float.NaN)];

        Series fit = Series.Regression("Reading", points, order: 2);

        Assert.Equal(25f, Assert.Single(Plotted<Figure.Curve>(fit).Samples.Function.ToSeq())(Origin + 4f), tolerance: 1e-4f);
    }

    [Fact]
    public void RegressionRefusesAnOrderUnsupportedByDistinctAbscissas() {
        Seq<Vector2> points = [new(1f, 2f), new(1f, 3f), new(2f, 5f), new(2f, 7f)];

        Error refused = Assert.Single(Series.Regression("Reading", points, order: 2).Failure.ToSeq());

        Assert.True(refused.HasReason(ChartReason.Range));
    }

    private static T Plotted<T>(Series series) where T : Figure => Assert.IsType<T>(Assert.Single(series.Plotted.ToSeq()));
}
