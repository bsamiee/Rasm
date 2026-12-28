using System.Numerics;
using CsCheck;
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

    // --- [DISTORTION]

    [Fact]
    public void ACoefficientOutsideTheRangeOfAShaderIsRefused() {
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, double.MaxValue, 0d, 0d), ImagingReason.Range);
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, 0d, 0d, double.NaN), ImagingReason.Range);
    }

    [Fact]
    public void APictureFoldsAtTheFirstPositiveRootOfTheSlopeOfItsRadius()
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
    [InlineData(-2d / 3d, 2d / 5d, 0d, 0d)]
    [InlineData(1d / 3d, 1d / 5d, 1d / 7d, 0d)]
    [InlineData(0d, 0d, 0d, 0d)]
    public void ALinearOrRepeatedRootFoldsThePictureAndALensWithoutAPositiveOneDoesNot(double k1, double k2, double k3, double expected)
        => Assert.Equal((float)expected, Fold(k1, k2, k3), 2e-3f);

    private static float Fold(double k1, double k2, double k3)
        => ShadingTypes.shading_camera_folding(new shading_camera_distortion { k1 = (float)k1, k2 = (float)k2, k3 = (float)k3 }).fold;

    // --- [FOCUS]

    [Theory]
    [InlineData(40d, 2.8d)]
    [InlineData(50d, 2.8d)]
    [InlineData(100d, 0d)]
    [InlineData(100d, double.PositiveInfinity)]
    public void ALensCannotFocusWithinItsFocalLengthOrThroughAnOpeningOfNoSize(double millimeters, double aperture)
        => Expect.FailedReason(Focused(Some(UnitsNet.Length.FromMillimeters(millimeters)), aperture), ImagingReason.Range);

    [Fact]
    public void AStatedFocusTakesThePlaceOfTheLensesOwn() {
        Assert.Equal(0.85d, Focused(Some(UnitsNet.Length.FromMillimeters(850d)), 2.8d).ThrowIfFail());
        Assert.Equal(2d, Focused(None, 2.8d).ThrowIfFail());
    }

    private static Fin<double> Focused(Option<UnitsNet.Length> distance, double aperture) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        Camera camera = new(Matrix4x4.Identity, new LensProjection.Rectilinear(extent, ViewWindow.Centered(1f, extent).ThrowIfFail()), None);
        return new LensFocus { FocalLength = UnitsNet.Length.FromMillimeters(50d), Distance = UnitsNet.Length.FromMeters(2d), FNumber = (float)aperture }.Focusing
            .Bind(optics => Bokeh.Depth(new Picture.Frame(), new Picture.Frame(), new ImageFilter.Defocused(LensPupil.Round, 0d), camera, new VaryingNumber(8f), distance, Some(optics)))
            .Map(static picture => (double)Assert.Single(Assert.IsType<ImageFilter.Defocused>(Assert.IsType<Picture.Filtered>(Assert.Single(picture.ToSeq())).Filter).Lens.ToSeq())
                .Focus.Distance.Meters);
    }

    [Fact]
    public void AFullTurnHasNoFiniteStereographicFrame() => Expect.FailedReason(LensProjection.Stereographic.Validated(PixelExtent.Reference, Angle.FromRadians(double.Tau)), ImagingReason.Range);

    // --- [IRIS]

    [Theory]
    [InlineData(0.5d, 2d)]
    [InlineData(1d, 1d)]
    [InlineData(2d, 1d)]
    public void ASqueezedRoundIrisReachesAsFarAsItsLongerAxis(double squeeze, double reach)
        => Assert.Equal(reach, new Iris { Blades = 6, Roundness = 1f, Squeeze = (float)squeeze }.Reach, 1e-6d);
}
