using System.Numerics;
using Rasm.Testing;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SamplesTests {

    [Fact]
    public void DecimatedKeepsBruteForceExtremaRunsSplitAtNonFiniteAndSummaryOrders() {
        float[] raw = [.. Enumerable.Range(0, 512).Select(static i => i switch {
            73 => 42.5f,
            319 => -37.25f,
            _ => MathF.Sin(i * 0.17f) * 10f,
        })];

        Samples samples = new(raw);
        AxisRange domain = AxisRange.Validated(0f, 511f).ThrowIfFail();
        PlotPlane.Cartesian plane = new(new Axis.Linear(domain), new Axis.Linear(AxisRange.Validated(-50f, 50f).ThrowIfFail()));

        Seq<Vector2[]> decimated = samples.Decimated(plane, domain, 16f, [(0, raw.Length)]);
        Seq<float> yFractions = decimated.Bind(static line => toSeq(line)).Map(static p => p.Y).Strict();
        float expectedMinFrac = plane.Fraction(PhysicalAxis.Vertical, -37.25f);
        float expectedMaxFrac = plane.Fraction(PhysicalAxis.Vertical, 42.5f);

        Assert.Equal(expectedMinFrac, yFractions.Min(float.PositiveInfinity), precision: 3);
        Assert.Equal(expectedMaxFrac, yFractions.Max(float.NegativeInfinity), precision: 3);

        Samples withGaps = new(new[] { 1f, 2f, float.NaN, 4f, 5f, float.PositiveInfinity, 7f });
        Seq<(int Start, int End)> runs = withGaps.Runs((0, 7));
        Assert.Equal([(0, 2), (3, 5), (6, 7)], runs);

        float[] fiveValues = [1f, 2f, 3f, 4f, 5f];
        Summary summary = Summary.Of(new Samples(fiveValues)).ThrowIfFail();
        Assert.Equal(1f, summary.Minimum);
        Assert.Equal(3f, summary.Median);
        Assert.Equal(5f, summary.Maximum);
        Expect.FailedReason(Summary.Validated(5f, 4f, 3f, 2f, 1f), UIReason.Order);
    }
}
