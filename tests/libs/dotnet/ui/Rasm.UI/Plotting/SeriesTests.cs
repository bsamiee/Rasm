using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SeriesTests {

    [Fact]
    public void HistogramKeepsOneFullBinAndRefusesUnorderedEdges() {
        Key key = new Key.Named("histogram");
        float[] points = [0.25f, 0.75f, 1.25f];
        Samples data = new(points);

        Series series = Series.Histogram(key, "Histogram", data, Some<Seq<float>>([0f, 1f])).ThrowIfFail();

        Assert.Equal([2f], Assert.IsType<Figure.Bars>(series.Figure).Values.Values.ToArray());
        Assert.True(Series.Histogram(key, "Histogram", data, Some<Seq<float>>([1f, 0f])).IsFail);
        Assert.True(Series.Histogram(key, "Histogram", data, Some<Seq<float>>([0f])).IsFail);
    }

    [Fact]
    public void HistogramDensityRegressionAndNormalizedStackingMatchAnalyticalOracles() {
        float[] histData = [0.5f, 1.5f, 1.8f, 2.5f];
        Series hist = Series.Histogram(new Key.Named("h"), "Hist", new Samples(histData), Some<Seq<float>>([0f, 1f, 2f, 3f])).ThrowIfFail();
        Figure.Bars histBars = Assert.IsType<Figure.Bars>(hist.Figure);
        Assert.Equal([1f, 2f, 1f], histBars.Values.Values.ToArray());

        float[] kdeData = [0f, 0.2f, -0.2f];
        Series density = Series.Density(new Key.Named("d"), "KDE", new Samples(kdeData), Factor.Validated(0.5f).ThrowIfFail(), AxisRange.Validated(-2f, 2f).ThrowIfFail(), 16).ThrowIfFail();
        Figure.Curve kdeCurve = Assert.IsType<Figure.Curve>(density.Figure);
        Assert.True(kdeCurve.Samples.Values.Span[8] > kdeCurve.Samples.Values.Span[0]);

        Seq<Vector2> quadratic = [new(0f, 1f), new(1f, 4f), new(2f, 9f), new(3f, 16f)];
        Series regression = Series.Regression(new Key.Named("r"), "Fit", quadratic, order: 2).ThrowIfFail();
        Figure.Graph fitGraph = Assert.IsType<Figure.Graph>(regression.Figure);
        Assert.Equal(25f, fitGraph.Function(4f), precision: 2);

        AxisRange domain = AxisRange.Validated(0f, 2f).ThrowIfFail();
        float[] s1Data = [1f, 2f, 3f];
        float[] s2Data = [3f, 2f, 1f];
        Seq<Series> series = [
            new(new Key.Named("s1"), "S1", new Figure.Bars(domain, new Samples(s1Data))),
            new(new Key.Named("s2"), "S2", new Figure.Bars(domain, new Samples(s2Data))),
        ];
        Seq<Series> normalized = Stacking.Normalized.Arranged(series, PlotPlane.Cartesian.Unit).ThrowIfFail();
        Figure.Bars topBars = Assert.IsType<Figure.Bars>(normalized[1].Figure);
        Assert.Equal([1f, 1f, 1f], topBars.Values.Values.ToArray());
    }
}
