using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ValuesTests {

    // --- [FRACTION]

    [Theory]
    [InlineData(0f)]
    [InlineData(0.25f)]
    [InlineData(1f)]
    public void FractionValidatedAcceptsUnitInterval(float value) => Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail());

    [Theory]
    [InlineData(-0.0001f)]
    [InlineData(1.0001f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FractionValidatedRejectsOutsideUnitInterval(float value) => Expect.FailedReason(Fraction.Validated(value), UIReason.Range);

    [Fact]
    public void FractionComplementMidpointAndTowardObeyUnitIntervalArithmetic() {
        Fraction quarter = Fraction.Validated(0.25f).ThrowIfFail();
        Fraction threeQuarters = Fraction.Validated(0.75f).ThrowIfFail();

        Assert.Equal(0.75f, (float)quarter.Complement, precision: 6);
        Assert.Equal(0.5f, (float)quarter.Midpoint(threeQuarters), precision: 6);
        Assert.Equal(0.5f, (float)quarter.Toward(threeQuarters, 0.5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(1f, (float)quarter.Toward(threeQuarters, 5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(0f, (float)quarter.Toward(threeQuarters, -5f).IfNone(Fraction.MaxValue), precision: 6);
        Assert.True(quarter.Toward(threeQuarters, float.NaN).IsNone);
    }

    [Theory]
    [InlineData(-1, new float[0])]
    [InlineData(0, new float[0])]
    [InlineData(1, new[] { 0f })]
    [InlineData(2, new[] { 0f, 1f })]
    [InlineData(5, new[] { 0f, 0.25f, 0.5f, 0.75f, 1f })]
    public void FractionPartitionDividesUnitIntervalAndHandlesNonPositiveCounts(int count, float[] expected) {
        Seq<float> actual = Fraction.Partition(count).Map(static f => (float)f);
        Assert.Equal(toSeq(expected), actual);
    }

    // --- [FACTOR]

    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FactorValidatedRejectsNonPositiveOrNonFinite(float value) => Expect.FailedReason(Factor.Validated(value), UIReason.Range);

    // --- [COLOR_RAMP]

    [Fact]
    public void SmoothSteppedMappedAndBandedSampleWithinDeltaEThreshold() {
        ColorRamp.Smooth smooth = new([
            new Stop(new ColorValue.Fixed(Css.Red), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(Css.Blue), Fraction.MaxValue),
        ]);
        Func<ColorValue, Option<SKColorF>> resolve = static value => value.Literal.Map(static color => color.ToSKColorF());

        Seq<(Fraction At, SKColorF Color)> dense = smooth.Dense(resolve, ColourSpace.Rgb).IfNone(static () => throw FailException.ForFailure("expected dense ramp"));
        Assert.True(dense.Count >= 2);
        Assert.All(dense.Zip(dense.Tail), pair => {
            ((Fraction At, SKColorF Color) low, (Fraction At, SKColorF Color) high) = pair;
            Fraction mid = low.At.Midpoint(high.At);
            SKColorF actual = smooth.At(mid).Bind(resolve).IfNone(static () => throw FailException.ForFailure("expected midpoint color"));
            Unicolour approx = low.Color.ToUnicolour().Mix(high.Color.ToUnicolour(), ColourSpace.Rgb, premultiplyAlpha: false);
            Assert.True(approx.Difference(actual.ToUnicolour(), DeltaE.Ok) <= 0.025d);
        });

        ColorRamp bandedEmpty = smooth.Banded(0);
        Assert.Empty(bandedEmpty.Stops);

        ColorRamp banded4 = smooth.Banded(4);
        Assert.Equal(4, banded4.Stops.Count);
        Assert.Equal(0f, (float)banded4.Stops[0].At, precision: 5);
        Assert.Equal(0.75f, (float)banded4.Stops[3].At, precision: 5);

        ColorRamp.Mapped mapped = new(Colourmaps.Viridis) { Under = Css.Black, Over = Css.White };
        Assert.True(mapped.Stops.Count >= 2);
        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(Css.Black)), mapped.Valued(-0.5d));
        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(Css.White)), mapped.Valued(1.5d));
    }
}
