using CsCheck;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NumberRangeTests {
    [Fact]
    public void NumberScaleLinearAndLogarithmicInvertExactlyAcrossDomain() {
        Seq<(NumberRange Range, double Midpoint)> cases = [
            (new(-50d, 150d), 50d),
            (new(0.1d, 1000d) { Scale = NumberScale.Logarithmic }, 10d),
        ];

        Assert.All(cases, static row => {
            NumberRange range = row.Range;
            Assert.Equal(row.Midpoint, range.Scale.Value(range, 0.5d), precision: 12);
            Gen.Double[0d, 1d].Sample(fraction => {
                double value = range.Scale.Value(range, fraction);
                Assert.InRange(value, range.Low, range.High);
                Assert.Equal(fraction, range.Scale.Fraction(range, value), tolerance: 5e-13);
            });
        });
    }

    [Fact]
    public void NumberRangeClampsStepsAndSnapsWithOriginAndDefaultDivisions() {
        NumberRange stepped = new(0d, 10d) { Step = Some(0.5d), Origin = Some(0.25d) };
        Assert.Equal(0d, stepped.Clamped(-3d));
        Assert.Equal(10d, stepped.Clamped(40d));
        Assert.Equal(3.5d, stepped.Stepped(2d, 3d), precision: 12);
        Assert.Equal(10d, stepped.Stepped(9d, 5d), precision: 12);
        Assert.Equal(1.25d, stepped.Snapped(1.3d), precision: 12);
        Assert.Equal(1.75d, stepped.Snapped(1.6d), precision: 12);

        NumberRange continuous = new(0d, 100d);
        Assert.Equal(13d, continuous.Stepped(10d, 3d), precision: 12);
        Assert.Equal(42d, continuous.Snapped(42.4d), precision: 12);

        NumberRange unbounded = new(double.MinValue, double.MaxValue);
        Assert.Equal((0d, Option<double>.None), (unbounded.Anchor, unbounded.Increment));
        Assert.Equal(-2.4d, unbounded.Snapped(-2.4d));
        Assert.Equal(-1.4d, unbounded.Stepped(-2.4d, 1d), precision: 12);
    }

    [Fact]
    public void RangesWithoutAValidClampStepOrLogarithmAreRefused() {
        Seq<(RhinoReason Reason, Func<NumberRange> Make)> refused = [
            (RhinoReason.Invalid, static () => new(1d, 0d)),
            (RhinoReason.Invalid, static () => new(double.NaN, 1d)),
            (RhinoReason.Invalid, static () => new(double.PositiveInfinity, double.PositiveInfinity)),
            (RhinoReason.Invalid, static () => new(0d, 1d) { Scale = NumberScale.Logarithmic }),
            (RhinoReason.OutOfRange, static () => new(0d, 1d) { Step = Some(0d) }),
            (RhinoReason.OutOfRange, static () => new(0d, 1d) { Origin = Some(double.NaN) }),
            (RhinoReason.Invalid, static () => new NumberRange(1d, 2d) { Scale = NumberScale.Logarithmic }.Within(0d, 2d)),
        ];

        Assert.All(refused, static row => _ = Expect.FailedReason(Try.lift(row.Make).Run(), row.Reason));
    }
}
