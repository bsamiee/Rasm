using System.Globalization;
using CsCheck;
using NodaTime;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Plotting;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AxisTests {
    private static QuantityFormat Format { get; } = new(CultureInfo.InvariantCulture);

    // --- [CONVERSION]

    [Fact]
    public void FractionAndValueRoundTripOnEveryCase() {
        AxisRange linearRange = AxisRange.Validated(-20f, 80f).ThrowIfFail();
        AxisRange invertedRange = AxisRange.Validated(100f, 0f).ThrowIfFail();
        AxisRange logRange = AxisRange.Validated(1f, 1000f).ThrowIfFail();
        AxisRange timeRange = AxisRange.Validated(0f, 86400f * 3f).ThrowIfFail();
        AxisRange periodicRange = AxisRange.Validated(0f, 360f).ThrowIfFail();

        DateTimeZone ny = DateTimeZoneProviders.Tzdb["America/New_York"];
        Instant dstSpring = Instant.FromUtc(2026, 3, 7, 0, 0);

        Seq<Axis> axes = [
            new Axis.Linear(linearRange),
            new Axis.Linear(invertedRange),
            new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Exponent = Factor.Validated(0.5f).ThrowIfFail() },
            new Axis.SymLog(AxisRange.Validated(-100f, 100f).ThrowIfFail()) { Constant = Factor.Validated(2f).ThrowIfFail() },
            Axis.Log.Validated(logRange, 10f).ThrowIfFail(),
            Axis.Time.Validated(timeRange, dstSpring, ny).ThrowIfFail(),
            Axis.Band.Validated(["A", "B", "C", "D"], Fraction.Validated(0.2f).ThrowIfFail()).ThrowIfFail(),
            new Axis.Warped(AxisRange.Validated(0f, 10f).ThrowIfFail(), static x => x * x, MathF.Sqrt),
            new Axis.Periodic(periodicRange, Grid: 12, Snap: 24),
        ];

        Gen.Int[0, axes.Count - 1].Select(Gen.Float[0.05f, 0.95f]).Sample((index, frac) => {
            Axis axis = axes[index];
            float value = axis.Value(frac);
            float back = axis.Fraction(value);
            Assert.Equal(frac, back, tolerance: 1e-3f);
        });

        Axis.Periodic periodic = new(periodicRange, Grid: 12, Snap: 24);
        Assert.Equal(-20f, periodic.Delta(10f, 350f), precision: 3);
        Assert.Equal(2, periodic.Spans(350f, 20f).Length);

        Axis.Time timeAxis = Axis.Time.Validated(timeRange, dstSpring, ny).ThrowIfFail();
        Assert.NotEmpty(timeAxis.Ticks(0.1f));
        Assert.False(string.IsNullOrEmpty(timeAxis.Spoken(3600f, Format)));
    }

    // --- [TICKS]

    [Fact]
    public void LinearTicksStayInsideLargeOffsetDomainAndRefuseTinySteps() {
        AxisRange largeOffset = AxisRange.Validated(1e10f, 1e10f + 10_000f).ThrowIfFail();
        Axis.Linear axis = new(largeOffset);

        Seq<Tick> ticks = axis.Ticks(0.001f);
        Assert.NotEmpty(ticks);
        Assert.Contains(ticks, static tick => tick.Major);
        Assert.All(ticks, tick => Assert.InRange(tick.Value, largeOffset.Low, largeOffset.High));

        Seq<Tick> tinyStep = new Axis.Linear(AxisRange.Unit).Ticks(1e-11f);
        Assert.Empty(tinyStep);
    }

    // --- [SPOKEN]

    [Theory]
    [InlineData(0f, "0")]
    [InlineData(-1f, "-1")]
    [InlineData(float.NaN, "NaN")]
    public void LogSpokenWritesNonPositiveValuesPlainly(float badValue, string expected) {
        Axis.Log log = Axis.Log.Validated(AxisRange.Validated(1f, 1000f).ThrowIfFail(), 10f).ThrowIfFail();
        Assert.Equal(expected, log.Spoken(badValue, Format), StringComparer.Ordinal);
    }
}
