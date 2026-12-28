using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DrivenTests {
    private static readonly Key s_heat = new Key.Named("heat");
    private static readonly Key s_age = new Key.Named("age");
    private static readonly Response<double> s_bow = new(new Knot<double>(1200d, 0d), new Knot<double>(1420d, 0.004d));
    private static readonly Response<double> s_wear = new(new Knot<double>(0d, 0.001d), new Knot<double>(30d, 0.002d), new Knot<double>(30d, 0.003d));

    // --- [SWITCHING]

    [Fact]
    public void TenTurnsBetweenANumberAFieldAndASharedValueLoseNothing() {
        Driven<double> held = toSeq(Range(0, 10)).Fold(new Driven<double>(0.0025d).Follow(s_heat, s_bow).Follow(s_age, s_wear),
            static (driven, _) => driven.Hold().Follow(s_heat).Follow(s_age));

        Assert.Equal(Some(new Following<double>(s_age, s_wear)), held.Following);
        Assert.Equal(Some(new Following<double>(s_heat, s_bow)), held.Follow(s_heat).Following);
        Assert.Equal(0.0025d, held.Hold().Value);
        Assert.Equal(None, held.Hold().Following);
    }

    [Fact]
    public void ANumberWrittenByAPlainEditorTakesTheControlBackAndKeepsItsPoints() {
        Driven<double> following = new Driven<double>(0.0025d).Follow(s_heat, s_bow);

        Driven<double> typed = Domain.Numbered(Some(following), 0.003d).IfNone(static () => throw new InvalidOperationException()).ThrowIfFail();

        Assert.Equal(0.003d, typed.Value);
        Assert.Equal(None, typed.Following);
        Assert.Equal(following, typed.Hold(0.0025d).Follow(s_heat));
    }

    [Fact]
    public void AValueThatFollowsReadsAsTheNameOfItsDriver() {
        Domain<Driven<double>> domain = new Domain<double>.Measured(Scale.Length).Driven(new Driver(s_heat, "Kiln heat"));

        Assert.Equal("Kiln heat", domain.Written(new QuantityFormat(System.Globalization.CultureInfo.InvariantCulture), new Driven<double>(0.0025d).Follow(s_heat, s_bow)));
    }

    [Fact]
    public void PointsMovedToSharesOfTheSurfaceAndBackAreThePointsAPersonSet() {
        Driver heat = new(s_heat, "Kiln heat") { Distribution = Some<IDistribution>(Distribution.Of([1150d, 1250d, 1300d, 1310d]).ThrowIfFail()) };
        Driven<double> following = new Driven<double>(0.0025d).Follow(s_heat, s_bow);

        Driven<double> shared = following.Measured(heat, ResponseMeasure.Area);

        Assert.Equal(Some(Seq(0.375d, 1d)), shared.Following.Map(static held => held.Response.Knots.Map(static knot => knot.At)));
        Assert.Equal(following.Following, shared.Measured(heat, ResponseMeasure.Value).Following);
    }

    // --- [ANSWERS]

    [Theory]
    [InlineData(-1d, 0d)]
    [InlineData(0.5d, 0.5208333333333334d)]
    [InlineData(1d, 1d)]
    [InlineData(2d, 1.5833333333333333d)]
    [InlineData(4d, 2d)]
    public void ASmoothAnswerRunsThroughItsPointsWithTheSlopesOfTheNativeFormula(double driver, double expected)
        => Close(expected, new Response<double>(new Knot<double>(0d, 0d), new Knot<double>(1d, 1d), new Knot<double>(3d, 2d)), driver);

    [Theory]
    [InlineData(0.999d, 0d)]
    [InlineData(1d, 1d)]
    public void TwoPointsAtOnePlaceMakeAStepThatBelongsToTheSecond(double driver, double expected)
        => Close(expected, new Response<double>(new Knot<double>(0d, 0d), new Knot<double>(1d, 0d), new Knot<double>(1d, 1d), new Knot<double>(2d, 1d)), driver);

    [Fact]
    public void NoPointsPassTheDriverThroughAndOneIsAConstant() {
        Close(7d, Response<double>.Through, 7d);
        Close(3d, new Response<double>(new Knot<double>(0d, 3d)), 7d);
    }

    [Fact]
    public void ColorsMixAsPigmentsByTheirAbsorption() {
        Response<Unicolour> paint = new(new Knot<Unicolour>(0d, Gray(0.25d)), new Knot<Unicolour>(1d, Gray(0.75d))) { Blend = ResponseBlend.Pigment };

        Expect.Close(0.355756678d, paint.At(0.5d).Map(static color => color.RgbLinear.G).IfNone(double.NaN), 1e-8d, static (left, right) => double.Abs(left - right));

        static Unicolour Gray(double level) => new(ColourSpace.RgbLinear, level, level, level);
    }

    [Fact]
    public void AnAnswerWithNoWayBetweenItsValuesHoldsTheLastOneReached() {
        Response<string> glaze = new(new Knot<string>(0d, "matt"), new Knot<string>(1d, "gloss"));

        Assert.Equal(Some("matt"), glaze.At(0.9d));
        Assert.Equal(Some("gloss"), glaze.At(1d));
    }

    private static void Close(double expected, Response<double> response, double driver)
        => Expect.Close(expected, response.At(driver).IfNone(double.NaN), 1e-12d, static (left, right) => double.Abs(left - right));
}
