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
