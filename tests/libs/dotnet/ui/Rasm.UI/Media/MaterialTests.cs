using Rasm.Testing;
using Rasm.UI.Media;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MaterialTests {

    [Fact]
    public void DrawnValidatedRejectsSyntaxStrayAndUnboundUniformsAndConvolveRejectsMisshapenKernels() {
        Expect.FailedReason(Material.Drawn.Validated("this is not valid sksl"), UIReason.Refused);
        Expect.FailedReason(
            Material.Drawn.Validated("half4 main(float2 p) { return half4(1.0); }", colors: HashMap<string, ColorValue>(("stray", new ColorValue.Fixed(Css.Red)))),
            UIReason.Missing);
        Expect.FailedReason(
            Material.Drawn.Validated("uniform float missing; half4 main(float2 p) { return half4(missing); }"),
            UIReason.Missing);

        Material.Drawn valid = Material.Drawn.Validated(
            "uniform float2 size; uniform float time; layout(color) uniform half4 tint; half4 main(float2 p) { return tint; }",
            colors: HashMap<string, ColorValue>(("tint", new ColorValue.Fixed(Css.White)))).ThrowIfFail();
        Assert.True(valid.Inputs.Timed);
        Assert.False(valid.Inputs.Pointing);

        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(3, 3), [1f, 2f], 1f, 0f), UIReason.Range);
        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(0, 3), [], 1f, 0f), UIReason.Range);
        Assert.True(Filter.Convolve.Validated(new SKSizeI(3, 3), [0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f], 1f, 0f).IsSucc);
    }
}
