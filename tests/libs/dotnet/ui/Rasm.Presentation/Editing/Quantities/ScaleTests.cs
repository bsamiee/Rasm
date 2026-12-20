using System.Globalization;
using CsCheck;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using UnitsNet.Units;
using Xunit;

namespace Rasm.Presentation.Tests.Editing.Quantities;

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

    [Theory]
    [InlineData(typeof(UnitsNet.Length), 1)]
    [InlineData(typeof(UnitsNet.Area), 2)]
    [InlineData(typeof(UnitsNet.Volume), 3)]
    public void SpatialReadoutsPreserveTheMeasurementAcrossCoordinateScales(Type quantity, int power) {
        StateShape.Value shape = Assert.IsType<StateShape.Value>(StateShape.Of(quantity));
        Notation.Spatial spatial = Assert.IsType<Notation.Spatial>(Assert.Single(shape.Notation.ToSeq()));
        Assert.Equal(power, spatial.Power);

        Scale scale = new(spatial with { Places = Some(2) }) { Step = 1d };
        QuantityFormat physical = new(CultureInfo.InvariantCulture);
        QuantityFormat coordinates = physical.Rescaled(2d).Rescaled(4d);
        double value = 1.25d * double.Pow(8d, power);
        string label = coordinates.Write(scale.Notation, value);

        Assert.Equal("1.25", coordinates.Parts(scale.Notation, value).Figure);
        Assert.Equal(physical.Write(scale.Notation, 1.25d), label);
        Assert.Equal(value, coordinates.Read(scale.Notation, 0d, label).ThrowIfFail());
        Assert.Equal(value, coordinates.Read(scale.Notation, 0d, "1.25").ThrowIfFail());
        Assert.Equal(value, coordinates.Read(scale.Notation, value * 2d, "50%").ThrowIfFail());
    }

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
