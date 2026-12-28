using System.Numerics;
using CsCheck;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraTests {
    [Fact]
    public void NonFiniteShaderCoefficientsAreRefusedEvenWhenTheDoubleIsFinite() {
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, double.MaxValue, 0d, 0d), ImagingReason.Range);
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, 0d, 0d, double.NaN), ImagingReason.Range);
    }

    [Fact]
    public void LensDistortionFoldChoosesTheEarliestPositiveRootOfFactoredRadialPolynomials()
        => Gen.Int[1, 8].Select(Gen.Int[1, 8], Gen.Int[1, 8]).Sample(static sample => {
            (int first, int separation, int negative) = sample;
            double a = 1d / first;
            double b = 1d / (first + separation);
            double c = 1d / negative;
            Assert.Equal(first, Fold((c - a - b) / 3d, (a * b - a * c - b * c) / 5d, a * b * c / 7d), 2e-3f);
        });

    [Theory]
    [InlineData(-0.2d, 0d, 0d, 1d / 0.6d)]
    [InlineData(-2d / 9d, -1d / 60d, 1d / 84d, 2d)]
    public void LensDistortionFoldDetectsLinearAndRepeatedPositiveRoots(double k1, double k2, double k3, double expected)
        => Assert.Equal((float)expected, Fold(k1, k2, k3), 2e-3f);

    [Theory]
    [InlineData(0d, 0d, 0d)]
    [InlineData(1d / 3d, 1d / 5d, 1d / 7d)]
    [InlineData(-2d / 3d, 2d / 5d, 0d)]
    public void LensDistortionWithNoPositiveRealRootDoesNotFold(double k1, double k2, double k3)
        => Assert.Equal(0f, Fold(k1, k2, k3));

    private static float Fold(double k1, double k2, double k3)
        => ShadingTypes.shading_camera_folding(new shading_camera_distortion { k1 = (float)k1, k2 = (float)k2, k3 = (float)k3 }).fold;

    [Theory]
    [InlineData(40d, 2.8d, false)]
    [InlineData(50d, 2.8d, false)]
    [InlineData(100d, 0d, false)]
    [InlineData(100d, double.PositiveInfinity, false)]
    [InlineData(850d, 2.8d, true)]
    [InlineData(null, 2.8d, true)]
    public void OpticalDefocusUsesTheEditedFocusAndRefusesSingularSettings(double? focus, double aperture, bool accepted) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        Camera camera = new(Matrix4x4.Identity, new Projection.Rectilinear(extent, ViewWindow.Centered(1f, extent).ThrowIfFail()), None);
        UnitsNet.Length lensFocus = UnitsNet.Length.FromMeters(2d);
        Option<UnitsNet.Length> distance = focus is double millimeters ? Some(UnitsNet.Length.FromMillimeters(millimeters)) : None;
        Fin<Option<Picture>> adjusted = new LensFocus { FocalLength = UnitsNet.Length.FromMillimeters(50d), Distance = lensFocus, FNumber = (float)aperture }.Focusing
            .Bind(optics => Bokeh.Depth(new Picture.Frame(), new Picture.Frame(), new BokehShape(Iris.Round), camera, new VaryingNumber(8f),
                distance, Some(optics)));

        double? focused = adjusted.Match<double?>(
            Succ: picture => {
                ImageFilter.BokehGather gather = Assert.IsType<ImageFilter.BokehGather>(Assert.IsType<Picture.Filtered>(Assert.Single(picture.ToSeq())).Filter);
                return (double)Assert.IsType<PositionalOperation.BokehDepth>(Assert.IsType<Picture.Positional>(gather.Radius).Operation).Focus.Distance.Meters;
            },
            Fail: _ => {
                Expect.FailedReason(adjusted, ImagingReason.Range);
                return null;
            });

        Assert.Equal(accepted ? (double)distance.IfNone(lensFocus).Meters : null, focused);
    }

    [Fact]
    public void AFullTurnHasNoFiniteStereographicFrame() => Expect.FailedReason(Projection.Stereographic.Validated(PixelExtent.Reference, Angle.FromRadians(double.Tau)), ImagingReason.Range);
}

public sealed class IrisTests {
    private static Iris Pupil(int sides, double roundness, double squeeze = 1d) => new() { Blades = sides, Roundness = (float)roundness, Squeeze = (float)squeeze };

    [Fact]
    public void ABladedIrisWithSharpCornersEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Sample(static sides => {
            double corner = Pupil(sides, 0d).Circumradius;

            Assert.Equal(double.Pi, sides * corner * corner * double.SinPi(2d / sides) / 2d, 2e-6d);
        });

    [Fact]
    public void ARoundedIrisEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Select(Gen.Int[1, 9]).Sample(static sample => {
            (int sides, int tenths) = sample;
            double roundness = tenths / 10d;
            double corner = Pupil(sides, roundness).Circumradius;
            double half = double.Pi / sides;
            double bulge = corner / roundness;
            double center = corner * double.Cos(half) - bulge * double.Sqrt(1d - double.Pow(roundness * double.Sin(half), 2d));
            const int Steps = 1 << 12;
            double area = sides * Enumerable.Range(0, Steps).Sum(step => {
                (double sine, double cosine) = double.SinCos(half * ((2d * step + 1d) / Steps - 1d));
                double edge = center * cosine + double.Sqrt(bulge * bulge - double.Pow(center * sine, 2d));
                return edge * edge * half / Steps;
            });

            Assert.Equal(double.Pi, area, 2e-6d);
        });

    [Theory]
    [InlineData(0.5d, 2d)]
    [InlineData(1d, 1d)]
    [InlineData(2d, 1d)]
    public void ASqueezedRoundIrisReachesAsFarAsItsLongerAxis(double squeeze, double reach)
        => Assert.Equal(reach, Pupil(6, 1d, squeeze).Reach, 1e-6d);

    [Fact]
    public void ACompletelyRoundedPupilHasNoBladeCorners()
        => Gen.Int[3, 64].Sample(static sides => Assert.Equal(1d, Pupil(sides, 1d).Circumradius, 1e-6d));

    [Theory]
    [InlineData(2, 0d, 0d, 1d)]
    [InlineData(6, 1.5d, 0d, 1d)]
    [InlineData(6, 0.5d, 1.01d, 1d)]
    [InlineData(6, 0.5d, 0d, 0.1d)]
    [InlineData(6, 0.5d, 0d, 8.1d)]
    public void AnImpossibleApertureIsRefusedBeforeSampling(int blades, double roundness, double obstruction, double squeeze)
        => Assert.True(StateLimits.Admitted(Pupil(blades, roundness, squeeze) with { Obstruction = (float)obstruction }).IsFail);
}
