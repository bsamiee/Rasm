using System.Numerics;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Arches.Viewport.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Quantities;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SettingOutTests {
    [Fact]
    public void TheStringBetweenThePinsReachesEveryPointOfTheEllipseWithoutChangingLength()
        => Gen.Int[5, 150].Select(Gen.Int[0, 180]).Sample(static (percent, degrees) => {
            double rise = percent / 100d;
            ArchShape ellipse = ArchShape.First(ArchType.Elliptical).Risen(rise);
            Seq<Mark> marks = ellipse.Type.Construction(ellipse.Profile);
            Complex[] pins = [.. marks.OfType<Mark.Point>().Where(static mark => mark.Caption.IsSome).Select(static mark => mark.At)];
            Assert.Equal(2, pins.Length);
            Complex pencil = Assert.Single(marks.OfType<Mark.Point>(), static mark => mark.Caption.IsNone).At;
            double length = Assert.Single(marks.OfType<Mark.Trace>(), static trace => trace.Caption.IsSome).Length.ToFin().ThrowIfFail();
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
            Seq<Mark> marks = parabola.Type.Construction(parabola.Profile);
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
        double rise = Assert.Single(type.Own.ToFin().ThrowIfFail().Landmarks, static place => place.At < 0.5).At;
        Mark.Trace chain = Assert.Single(type.Construction(ArchShape.First(type).Risen(rise).Profile).OfType<Mark.Trace>());
        Expect.Close(new Complex(-0.5, 0d), chain.Through[0], 1e-9, static (pin, end) => Complex.Abs(pin - end));
        Expect.Close(new Complex(0.5, 0d), chain.Through[^1], 1e-9, static (pin, end) => Complex.Abs(pin - end));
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
        { nameof(ArchType.PointedHorseshoe), 0.5 + double.Sqrt(2d / 3d), 0.5, 2d / 3d },
    };

    [Theory]
    [MemberData(nameof(Returns))]
    public void TheWidestLineJoinsTheTwoVerticalTangenciesAboveTheFeet(string type, double rise, double height, double halfWidth) {
        ArchShape shape = ArchShape.First(ArchType.Get(type)).Risen(rise);
        Seq<Mark> marks = shape.Type.Construction(shape.Profile);
        Mark.Trace widest = Assert.Single(marks.OfType<Mark.Trace>(), static trace => trace.Dash == Some(Mark.Drawn));
        Assert.Equal(0d, Complex.Abs(widest.Through[0] - new Complex(-halfWidth, height)), 1e-9);
        Assert.Equal(0d, Complex.Abs(widest.Through[^1] - new Complex(halfWidth, height)), 1e-9);
        Assert.Equal(height, Assert.Single(marks.OfType<Mark.Measure>()).To.Imaginary, 1e-9);
    }

    [Fact]
    public void HorseshoeConstructionMarksStayFiniteAtBothLowAndExtremeRises() {
        ArchShape lowPointed = ArchShape.First(ArchType.PointedHorseshoe).Risen(double.Sqrt(5d / 12d));
        Mark.Trace low = Assert.Single(lowPointed.Type.Construction(lowPointed.Profile).OfType<Mark.Trace>());
        Assert.Equal(Some(Mark.Drawn), low.Dash);
        Assert.Equal(0d, low.Through[0].Imaginary, 1e-9);

        ArchShape tall = ArchShape.First(ArchType.Horseshoe).Risen(50d);
        Mark.Trace rest = Assert.Single(tall.Type.Construction(tall.Profile).OfType<Mark.Trace>(), static trace => trace.Dash == Some(Mark.RunOn));
        Assert.Equal(0d, Complex.Abs(rest.Through[0] - 0.5), 1e-9);
        Assert.Equal(0d, Complex.Abs(rest.Through[^1] + 0.5), 1e-9);
        Assert.All(rest.Through, static point => Assert.True(Complex.IsFinite(point)));
    }

    [Theory]
    [InlineData(1d, 9.99d, 1)]
    [InlineData(100d, 9.99d, 1)]
    [InlineData(1d, 10.01d, 0)]
    [InlineData(100d, 10.01d, 0)]
    public void ACompassCenterBeyondTenSpansIsOmittedFromTheCrownAndJointGuides(double span, double radius, int visible) {
        double rise = radius + double.Sqrt(radius * radius - 0.25d);
        ArchShape shape = ArchShape.First(ArchType.Horseshoe).Risen(rise);
        Arch arch = new(shape, ArchSpan.Validated(Point3d.Origin, new(span, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) {
            Ring = new ArchRing(span / 12d, span / 4d),
        };
        Assert.Equal(radius, shape.Profile.Arcs[0].Radius, 9);
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(visible, SettingOut.JointCenters(arch, section).DistinctBy(static guide => guide.At).Count());
        Assert.All(Seq(GuideDrawing.SettingOutOf(arch), GuideDrawing.Joints(arch)), drawing =>
            Assert.Equal(visible, drawing.Parts.Count(static part => part.Frame is PartFrame.Facing && part.Role == WidgetRole.Trace)));
    }

    [Theory]
    [InlineData(0.3d)]
    [InlineData(0.8d)]
    public void ThePinsOfAnEllipseSlideOnOneAxisAndHoldOneStringThroughTheCrownAndTheFoot(double rise) {
        ArchShape shape = ArchShape.First(ArchType.Elliptical).Risen(rise);
        Seq<(double Rise, Complex Center)> centers = SettingOut.Centers(shape, shape.Type.Own.ToFin().ThrowIfFail());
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
        Scale family = ArchFamily.Gothic.Range.ToFin().ThrowIfFail();
        Seq<(double Rise, Complex Center)> centers = SettingOut.Centers(shape, family);
        Assert.Equal(0.5, centers[0].Rise, 12);
        Assert.Contains(centers, sample => sample.Rise == rise);
        Assert.All(centers, sample => {
            Assert.Equal(0d, sample.Center.Imaginary, 12);
            (Complex crown, Complex foot) = (new Complex(0d, sample.Rise), new Complex(-0.5d, 0d));
            Assert.Equal(Complex.Abs(crown - sample.Center), Complex.Abs(foot - sample.Center), 1e-9);
        });
    }
}
