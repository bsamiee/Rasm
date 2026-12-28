using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Xunit;

namespace Rasm.Masonry.Tests.Arches;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchNameTests {
    private static ArchShape Found(string text) => ArchName.Search(text).Head.ToFin().ThrowIfFail().Shape;

    [Theory]
    [InlineData("Kashani's second", 0.598685, 1.650644)]
    [InlineData("Kashani's third", 0.638, 1.712)]
    [InlineData("Kashani's fourth", 0.645, 1.757)]
    public void AnArchOfKashaniHasTheCrownAndTheSoffitHisTableOf1427Gives(string name, double crown, double soffit) {
        ArchProfile profile = Found(name).Profile;
        Assert.Equal(crown, profile.Rise, 1e-3);
        Assert.Equal(soffit, 2d * profile.Line.Length, 1e-3);
    }

    [Fact]
    public void TheFirstArchOfKashaniTurnsASixthOfItsCircleAndThenDoublesTheRadiusFromAcrossIt() {
        Seq<CircularArc> arcs = Found("Kashani's first").Profile.Line.Arcs;
        Assert.Equal(-double.Pi / 3d, arcs[0].Sweep, 1e-9);
        Assert.Equal(1d, arcs[1].Radius, 1e-9);
        Assert.Equal(0d, Complex.Abs(arcs[0].End + arcs[1].Center), 1e-9);
    }

    [Theory]
    [InlineData("Panj-o-haft, steep", 45d)]
    [InlineData("Panj-o-haft, blunt", 54.7)]
    public void ThePanjOHaftHaunchTurnsTheAngleMemarianIsDrawnWith(string name, double degrees) {
        Seq<CircularArc> arcs = Found(name).Profile.Line.Arcs;
        Assert.Equal(degrees, -double.RadiansToDegrees(arcs[0].Sweep), 0.05);
        Assert.Equal(0.5, arcs[1].Center.Real, 1e-9);
    }

    [Fact]
    public void TheFlatPanjOHaftSeatsItsLastArcOnTheCrownOfASteepOneOverHalfTheSpan() {
        Complex seat = ArchShape.First(ArchType.Kofteh).Profile.Line.Arcs[1].End;
        Assert.Equal(0d, Complex.Abs(seat - new Complex(-0.25, Found("Panj-o-haft, steep").Rise / 2d)), 1e-9);
    }

    [Fact]
    public void AStringOfHalfAgainTheSpanDrawsEachSideOfAChamanehFromAFootAndTheMiddle() {
        ProfileLine line = ArchShape.First(ArchType.Chamaneh).Profile.Line;
        Assert.All(Enumerable.Range(0, 9), step => {
            Complex pencil = line.At(step / 8d);
            Assert.Equal(1.5, Complex.Abs(pencil) + Complex.Abs(pencil - 0.5), 1e-9);
        });
        Assert.Equal(4d / 3d, line.At(1d).Imaginary / 0.5, 1e-9);
    }

    [Theory]
    [InlineData("Haluchin, blunt", 1d / 2d)]
    [InlineData("Haluchin, steep", 1d)]
    [InlineData("Bastu", 4d / 3d)]
    public void AStringDrawsAStandingEllipseFromPegsAsFarApartAsItsSourceSays(string name, double apart) {
        double Cord(Complex pencil) => Complex.Abs(pencil - (Complex.ImaginaryOne * apart / 2d)) + Complex.Abs(pencil + (Complex.ImaginaryOne * apart / 2d));
        ProfileLine line = Found(name).Profile.Line;
        Assert.All(Enumerable.Range(0, 9), step => Assert.Equal(Cord(0.5), Cord(line.At(step / 8d)), 1e-9));
    }

    [Fact]
    public void TheSteepShabdariOfKheshtazinHasItsFarCenterOnTheLineFromTheTopOfTheCircleThroughAPoint30DegreesDown() {
        Complex center = Found("Shabdari, steep, from below the foot").Profile.Line.Arcs[1].Center;
        Complex top = new(0d, 0.5);
        Complex across = Complex.FromPolarCoordinates(0.5, -double.Pi / 6d);
        Assert.Equal(0d, ((center - top) * Complex.Conjugate(across - top)).Imaginary, 1e-9);
        Assert.Equal(0.5, center.Real, 1e-9);
    }

    [Theory]
    [InlineData(0.2)]
    [InlineData(1d / 3d)]
    [InlineData(0.45)]
    public void AnInflexedArchIsTwoHollowArcsWithTheirCentersAboveIt(double rise) {
        ProfileLine line = ArchShape.First(ArchType.Inflexed).Risen(rise).Profile.Line;
        CircularArc arc = Assert.Single(line.Arcs);
        Assert.True(arc.Center.Imaginary > rise);
        Assert.All(Enumerable.Range(0, 9), step => Assert.InRange(line.At(step / 8d).Imaginary, -1e-12, 2d * rise * (line.At(step / 8d).Real + 0.5) + 1e-12));
    }

    [Theory]
    [InlineData("پنج\u200cاو\u200cهفت تند", nameof(ArchType.PanjOHaft))]
    [InlineData("PANJ O HAFT", nameof(ArchType.PanjOHaft))]
    [InlineData("كليل", nameof(ArchType.Kalil))]
    [InlineData("kelil azari", nameof(ArchType.KalilAzari))]
    [InlineData("anse de panier", nameof(ArchType.BasketHandle))]
    [InlineData("arc inflechi", nameof(ArchType.Inflexed))]
    public void ANameIsFoundInPersianAndLatinLettersHoweverItIsSpelled(string text, string type)
        => Assert.Equal(type, Found(text).Type.Key);

    [Theory]
    [InlineData("شبدری کند", 2009)]
    [InlineData("shabdari-ye tond", 2009)]
    [InlineData("shakh-e bozi-ye kond", 2009)]
    [InlineData("arc en tiers-point", 1737)]
    [InlineData("Persian arch", 2012)]
    public void ANameSeveralArchesShareFindsTheOneWithTheBestAndOldestSourceFirst(string name, int year) {
        Seq<(ArchName Name, ArchShape Shape)> found = ArchName.Search(name);
        Assert.True(found.Map(static row => row.Shape.Rise).Distinct().Count > 1);
        Assert.Equal(year, found.Head.Bind(static row => row.Name.Source).ToFin().ThrowIfFail().Year);
    }

    [Theory]
    [InlineData("")]
    [InlineData("  ")]
    [InlineData(" - \u200c")]
    public void TextWithoutALetterFindsNoArch(string text) => Assert.Empty(ArchName.Search(text));

    [Fact]
    public void AnArchMovedOntoTheCurveOfAnotherIsToldEveryNameOfIt() {
        static Seq<string> Named(ArchShape shape) => shape.Named().Map(static row => row.Name.Title);
        ArchShape drop = ArchShape.First(ArchType.Drop);
        Assert.Equal(Seq("Quint-point"), Named(drop));
        Assert.Equal(Seq("Kashani's fourth", "Tiers-point, on thirds"), toSeq(Named(drop.Risen(double.Sqrt(5d / 12d))).Order(StringComparer.Ordinal)));
        Assert.Contains("Equilateral", Named(ArchShape.First(ArchType.PanjOHaft).Risen(double.Sqrt(3d) / 2d)));
        Assert.Contains("Half circle", Named(ArchShape.First(ArchType.Shabdari).Risen(0.5)));
        Assert.Empty(Named(drop.Risen(0.7)));
    }

    [Fact]
    public void AMeasuredArchIsNamedByTheNearestConstructionWithinTheErrorOfItsSurvey() {
        ArchShape surveyed = ArchShape.First(ArchType.PanjOHaft).Risen(0.486);
        (ArchName name, _, double apart) = surveyed.Named(0.01).Head.ToFin().ThrowIfFail();
        Assert.Equal("Panj-o-haft, steep", name.Title);
        Assert.InRange(apart, 1e-4, 0.01);
    }
}
