using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SettingOutTests {

    [Theory]
    [InlineData(0.3, 0.8, 0d, 0.3, 5)]
    [InlineData(1000.3, 1000.8, 1000d, 1000.3, 5)]
    [InlineData(1000.2999999999997, 1000.8, 1000d, 1000.2, 6)]
    [InlineData(-0.3, 0.3, 0d, -0.3, 6)]
    [InlineData(-0.26, 0.33, 0.05, -0.35, 7)]
    public void TheCoursesCoverTheWallWithoutRepeatingAnEndJoint(double bottom, double top, double datum, double start, int count) {
        (double first, WallCourses courses) = WallCourses.Between((bottom, top), 0.1, datum);
        Assert.Equal(start, first, 12);
        Assert.Equal(count, courses.Count);
        Seq<double> levels = courses.Levels(first, 0.1);
        Assert.Equal(count + 1, levels.Count);
        Assert.All(levels, (level, index) => Assert.Equal(count - index, WallCourses.Between((level, levels[^1]), 0.1, datum).Courses.Count));
        Assert.All(courses.Levels(levels[^1], -0.1), (level, index) => Assert.Equal(levels[count - index], level, 12));
    }

    // --- [MARKS]

    [Fact]
    public void TheStringBetweenThePinsReachesEveryPointOfTheEllipseWithoutChangingLength()
        => Gen.Int[5, 150].Select(Gen.Int[0, 180]).Sample(static (percent, degrees) => {
            double rise = percent / 100d;
            ArchShape ellipse = ArchShape.First(ArchType.Elliptical).Risen(rise);
            Seq<Mark> marks = ellipse.Type.Marking(ellipse.Profile);
            Complex[] pins = [.. marks.OfType<Mark.Point>().Where(static mark => mark.Subject.IsSome).Select(static mark => mark.At)];
            Assert.Equal(2, pins.Length);
            Complex pencil = Assert.Single(marks.OfType<Mark.Point>(), static mark => mark.Subject.IsNone).At;
            double length = Assert.Single(marks.OfType<Mark.Trace>(), static trace => trace.Subject.IsSome).Length.ToFin().ThrowIfFail();
            Assert.All(pins, pin => Assert.Contains(marks.OfType<Mark.Trace>(), trace => trace.Through.Exists(pencil.Equals) && trace.Through.Exists(pin.Equals)));
            Assert.Equal(1d, double.Pow(2d * pencil.Real, 2d) + double.Pow(pencil.Imaginary / rise, 2d), 8);
            Assert.Equal(double.Max(1d, 2d * rise), length, 10);
            Complex anywhere = new(double.CosPi(degrees / 180d) / 2d, rise * double.SinPi(degrees / 180d));
            Assert.Equal(length, pins.Sum(pin => Complex.Abs(anywhere - pin)), 9);
        });

    [Fact]
    public void EveryStringOfTheParabolicFanIsTangentWhereTheFocusAndDirectrixAreEquidistant()
        => Gen.Int[5, 150].Sample(static percent => {
            double rise = percent / 100d;
            ArchShape parabola = ArchShape.First(ArchType.Parabolic).Risen(rise);
            Seq<Mark> marks = parabola.Type.Marking(parabola.Profile);
            Complex focus = Assert.Single(marks.OfType<Mark.Point>(), mark => mark.At.Imaginary < rise).At;
            double directrix = rise + Complex.Abs(focus - new Complex(0d, rise));
            Mark.Trace[] strings = [.. marks.OfType<Mark.Trace>()];
            Assert.Equal(3, strings.Count(static trace => trace.Through[0].Real < 0d && trace.Through[^1].Real > 0d));
            Assert.All(strings, trace => {
                Complex start = trace.Through[0];
                Complex delta = trace.Through[^1] - start;
                double slope = delta.Imaginary / delta.Real;
                double x = -slope / (8d * rise);
                Complex contact = start + delta * ((x - start.Real) / delta.Real);
                Assert.InRange(x, -0.5, 0.5);
                Assert.Equal(rise * (1d - 4d * x * x), contact.Imaginary, 10);
                Assert.Equal(directrix - contact.Imaginary, Complex.Abs(contact - focus), 10);
            });
        });

    [Fact]
    public void AChainHangsOneFullArcLengthBetweenItsPinsAtTheLeastPossibleEndTension() {
        ArchType type = ArchType.Catenary;
        double rise = Assert.Single(type.Own.ToFin().ThrowIfFail().Proportions, static mark => mark.Rise < 0.5).Rise;
        Mark.Trace chain = Assert.Single(type.Marking(ArchShape.First(type).Risen(rise).Profile).OfType<Mark.Trace>());
        Expect.Close(new Complex(-0.5, 0d), chain.Through[0], 1e-9);
        Expect.Close(new Complex(0.5, 0d), chain.Through[^1], 1e-9);
        double length = chain.Length.ToFin().ThrowIfFail();
        double tension = (length * length / 4d + rise * rise) / (2d * rise);
        double horizontal = tension - rise;
        Assert.Equal(1d, 2d * horizontal * double.Asinh(length / (2d * horizontal)), 1e-8);
        Assert.Equal(tension, horizontal * double.Cosh(0.5 / horizontal), 1e-8);
        Assert.Equal(length / 2d, 2d * horizontal * tension, 1e-8);
        Assert.All(chain.Through, point => Assert.Equal(horizontal * double.Cosh(point.Real / horizontal) - tension, point.Imaginary, 1e-8));
    }

    public static TheoryData<string, double, double, double> Returns
        => new() {
            { nameof(ArchType.Horseshoe), 1d, 0.375, 0.625 },
            { nameof(ArchType.Horseshoe), 50d, 24.9975, 25.0025 },
            { nameof(ArchType.PointedHorseshoe), double.Sqrt(5d / 12d), 0d, 0.5 },
            { nameof(ArchType.PointedHorseshoe), 0.5 + double.Sqrt(2d / 3d), 0.5, 2d / 3d },
        };

    [Theory]
    [MemberData(nameof(Returns))]
    public void TheWidestLineJoinsTheVerticalTangenciesAndTheCircleRunsOnFromItDownToTheFoot(string type, double rise, double height, double halfWidth) {
        ArchShape shape = ArchShape.First(ArchType.Get(type)).Risen(rise);
        Seq<Mark> marks = shape.Type.Marking(shape.Profile);
        Mark.Trace widest = Assert.Single(marks.OfType<Mark.Trace>(), static trace => trace.Line is MarkLine.Guide);
        Expect.Close(new Complex(-halfWidth, height), widest.Through[0], 1e-9);
        Expect.Close(new Complex(halfWidth, height), widest.Through[^1], 1e-9);
        Assert.Equal(height, Assert.Single(marks.OfType<Mark.Measure>()).To.Imaginary, 1e-9);
        Mark.Trace[] rest = [.. marks.OfType<Mark.Trace>().Where(static trace => trace.Line is MarkLine.Extension)];
        Assert.Equal(height > 0d ? 1 : 0, rest.Length);
        Assert.All(rest, trace => {
            Expect.Close(trace.Whole ? new Complex(0.5, 0d) : widest.Through[0], trace.Through[0], 1e-9);
            Expect.Close(new Complex(-0.5, 0d), trace.Through[^1], 1e-9);
            Assert.All(trace.Through, static point => Assert.True(Complex.IsFinite(point)));
        });
    }

    // --- [CENTERS]

    [Theory]
    [InlineData(0.3d)]
    [InlineData(0.8d)]
    public void ThePinsOfAnEllipseSlideOnOneAxisAndHoldOneStringThroughTheCrownAndTheFoot(double rise) {
        ArchShape shape = ArchShape.First(ArchType.Elliptical).Risen(rise);
        Seq<(double Rise, Complex Center)> centers = shape.Centers(shape.Type.Own.ToFin().ThrowIfFail());
        Assert.Contains(centers, sample => sample.Rise == rise);
        Assert.True(centers.Count > 2);
        Assert.All(centers, sample => {
            Assert.True(rise < 0.5d ? sample.Rise <= 0.5d : sample.Rise >= 0.5d);
            (Complex crown, Complex foot) = (new Complex(0d, sample.Rise), new Complex(0.5d, 0d));
            Assert.Equal(Complex.Abs(foot - sample.Center) + Complex.Abs(foot + sample.Center), Complex.Abs(crown - sample.Center) + Complex.Abs(crown + sample.Center), 1e-9);
        });
    }

    [Theory]
    [InlineData(0.6d)]
    [InlineData(1.2d)]
    public void TheCenterOfAPointedArchRunsAlongTheSpringingLineFromTheHalfCircleAndStrikesBothFootAndCrown(double rise) {
        ArchShape shape = ArchShape.First(ArchType.Drop).Risen(rise);
        RiseRange family = ArchFamily.Gothic.Range.ToFin().ThrowIfFail();
        Seq<(double Rise, Complex Center)> centers = shape.Centers(family);
        Assert.Equal(0.5, centers[0].Rise, 12);
        Assert.Contains(centers, sample => sample.Rise == rise);
        Assert.All(centers, sample => {
            Assert.Equal(0d, sample.Center.Imaginary, 12);
            (Complex crown, Complex foot) = (new Complex(0d, sample.Rise), new Complex(-0.5d, 0d));
            Assert.Equal(Complex.Abs(crown - sample.Center), Complex.Abs(foot - sample.Center), 1e-9);
        });
    }
}
