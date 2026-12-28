using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Color.Grading;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HueTests {
    [Fact]
    public void APeriodicHueEditCarriesItsMonotoneSlopeThroughTheRedSeam() {
        ResponseCurve shifted = ResponseCurve.Validated([
            UnitPoint.Clamped(new(0f, 0.1f)), UnitPoint.Clamped(new(0.25f, 0.3f)), UnitPoint.Clamped(new(0.5f, 0.5f)), UnitPoint.Clamped(new(0.75f, 0.55f)),
        ]).ThrowIfFail();
        ColorCurves edited = ColorCurves.Default with { Hue = ColorCurves.Default.Hue.AddOrUpdate(HueCurveKind.HueHue, shifted) };
        ColorTransform.HueCurve hueTransform = Assert.IsType<ColorTransform.HueCurve>(Assert.Single(edited.Graded(GradingStyle.Linear, Gamut.StandardRgb).ThrowIfFail().ToSeq()));
        Arr<Vector3> knots = hueTransform.Curves[HueCurveKind.HueHue];

        Expect.Close([-0.25f, 0f, 0.25f, 0.5f, 0.75f, 1f], [.. knots.Map(static knot => knot.X)], 1e-6f);
        Expect.Close([-0.4f, -0.3f, 0.1f, 0.5f, 0.6f, 0.7f], [.. knots.Map(static knot => knot.Y)], 1e-6f);
        Assert.Equal(0.8f, knots[1].Z, 1e-5f);
        Assert.Equal(0.8f, knots[^1].Z, 1e-5f);
    }

    [Fact]
    public void AHueCenterIsTheSameForAColorAndAnyPositiveScaleOfIt()
        => Assert.Equal(HueRange.Open.Around(new Vector3(1f, -1f, 1f)).ThrowIfFail().Center.X,
            HueRange.Open.Around(new Vector3(float.MaxValue, -float.MaxValue, float.MaxValue)).ThrowIfFail().Center.X);
}
