using CsCheck;
using Rasm.Imaging.Cameras;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class IrisTests {
    private static Fin<Iris> Pupil(int sides, double roundness, double squeeze = 1d)
        => Iris.TryCreate(sides, 0d, roundness, 0d, squeeze, out Iris? iris, out Fault<ImagingReason>? fault) ? iris : fault;

    [Fact]
    public void ABladedIrisWithSharpCornersEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Sample(static sides => {
            double corner = Pupil(sides, 0d).ThrowIfFail().Circumradius;

            Assert.Equal(double.Pi, sides * corner * corner * double.SinPi(2d / sides) / 2d, 1e-10d);
        });

    [Fact]
    public void ARoundedIrisEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Select(Gen.Int[1, 9]).Sample(static sample => {
            (int sides, int tenths) = sample;
            double roundness = tenths / 10d;
            double corner = Pupil(sides, roundness).ThrowIfFail().Circumradius;
            double half = double.Pi / sides;
            double bulge = corner / roundness;
            double center = corner * double.Cos(half) - bulge * double.Sqrt(1d - double.Pow(roundness * double.Sin(half), 2d));
            const int Steps = 1 << 12;
            double area = sides * Enumerable.Range(0, Steps).Sum(step => {
                (double sine, double cosine) = double.SinCos(half * ((2d * step + 1d) / Steps - 1d));
                double edge = center * cosine + double.Sqrt(bulge * bulge - double.Pow(center * sine, 2d));
                return edge * edge * half / Steps;
            });

            Assert.Equal(double.Pi, area, 1e-6d);
        });

    [Theory]
    [InlineData(0.5d, 2d)]
    [InlineData(1d, 1d)]
    [InlineData(2d, 1d)]
    public void ASqueezedRoundIrisReachesAsFarAsItsLongerAxis(double squeeze, double reach)
        => Assert.Equal(reach, Pupil(6, 1d, squeeze).ThrowIfFail().Reach, 1e-10d);

    [Fact]
    public void ACompletelyRoundedPupilHasNoBladeCorners()
        => Gen.Int[3, 64].Sample(static sides => Assert.Equal(1d, Pupil(sides, 1d).ThrowIfFail().Circumradius, 1e-10d));

    [Theory]
    [InlineData(2, 0d, 0d, 1d)]
    [InlineData(6, 1.5d, 0d, 1d)]
    [InlineData(6, 0.5d, 1.01d, 1d)]
    [InlineData(6, 0.5d, 0d, 0.49d)]
    [InlineData(6, 0.5d, 0d, 2.01d)]
    public void AnImpossibleApertureIsRefusedBeforeSampling(int blades, double roundness, double obstruction, double squeeze)
        => Expect.FailedReason(Iris.TryCreate(blades, 0d, roundness, obstruction, squeeze, out _, out Fault<ImagingReason>? fault), fault, ImagingReason.Range);
}
