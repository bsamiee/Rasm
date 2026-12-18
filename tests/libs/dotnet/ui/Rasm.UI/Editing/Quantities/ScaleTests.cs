using System.Globalization;
using CsCheck;
using Rasm.UI.Editing.Quantities;
using UnitsNet.Units;
using Xunit;

namespace Rasm.UI.Tests.Editing.Quantities;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScaleTests {

    // --- [PRECISION]

    [Fact]
    public void CelsiusStepsHaveTheSamePrecisionAsKelvinDifferences()
        => Gen.Int[0, 4].Sample(static places => {
            Scale scale = new(new Notation.Physical(TemperatureUnit.DegreeCelsius)) { Step = double.Pow(10d, -places) };
            QuantityFormat format = new(CultureInfo.InvariantCulture);

            Assert.Equal(1d.ToString(string.Create(format.Culture, $"F{places}"), format.Culture), format.Parts(scale.Notation, 274.15d).Figure, StringComparer.Ordinal);
        });

    [Fact]
    public void AnUnknownPhysicalUnitLeavesTheNumberUnscaledAndUnlabelled() {
        QuantityFormat format = new(CultureInfo.InvariantCulture);
        (string figure, Option<string> unit) = format.Parts(new Notation.Physical(DayOfWeek.Friday), -2.75d);

        Assert.Equal(-2.75d, double.Parse(figure, format.Culture));
        Assert.Empty(unit.ToSeq());
    }

    [Theory]
    [InlineData(1.5d, "↑1,5")]
    [InlineData(0d, "0,0")]
    [InlineData(-1.5d, "-1,5")]
    public void AReadoutUsesTheHostsSignsAndLeavesZeroUnsigned(double value, string expected) {
        CultureInfo culture = new("de-DE") { NumberFormat = { PositiveSign = "↑", NegativeSign = "-" } };
        Assert.Equal(expected, new QuantityFormat(culture).Write(new Notation.Number(1) { Signed = true }, value), StringComparer.Ordinal);
    }

    // --- [PERIODS]

    [Fact]
    public void WholeTurnsReturnToTheSamePhaseFromAnUnboundedOrigin()
        => Gen.Int[-500, 500].Select(Gen.Int[1, 200], Gen.Int[-100, 100]).Sample(static (origin, period, turns) => {
            Scale scale = Scale.Free with { Origin = origin, Low = double.PositiveInfinity, Curve = new ScaleCurve.Periodic(period) };
            double phase = origin + period / 4d;
            Limit reached = scale.Nearest(phase + (double)turns * period);

            Assert.Equal(phase, reached.At);
            Assert.Empty(reached.Refusal.ToSeq());
        });
}
