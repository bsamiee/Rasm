using CsCheck;
using Rasm.RhinoCommon.Viewport.Cameras;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraPacingTests {

    [Fact]
    public void EveryPacingLeavesItsKeyAndArrivesAtTheNextOne()
        => Gen.Enum<CameraPacing>().Sample(static pacing => {
            Assert.Equal(0d, pacing.Eased(0d));
            Assert.Equal(1d, pacing.Eased(1d));
        });

    [Fact]
    public void EveryPacingStaysInsideTheSegmentAndNeverRunsBackwards()
        => Gen.Enum<CameraPacing>().Select(Gen.Double[0d, 1d], Gen.Double[0d, 1d]).Sample(static (pacing, first, second) => {
            (double early, double late) = (double.Min(first, second), double.Max(first, second));
            Assert.InRange(pacing.Eased(early), 0d, 1d);
            Assert.True(pacing.Eased(early) <= pacing.Eased(late));
        });

    [Fact]
    public void HoldKeepsTheDepartingKeyUntilTheSegmentEnds()
        => Gen.Double[0d, 1d].Where(static share => share < 1d).Sample(static share => Assert.Equal(0d, CameraPacing.Hold.Eased(share)));

    [Fact]
    public void EaseInOutIsSymmetricAboutTheSegmentMidpoint()
        => Gen.Double[0d, 1d].Sample(static share =>
            Assert.Equal(1d, CameraPacing.EaseInOut.Eased(share) + CameraPacing.EaseInOut.Eased(1d - share), precision: 12));

    [Fact]
    public void EaseInAndEaseOutMirrorEachOther()
        => Gen.Double[0d, 1d].Sample(static share =>
            Assert.Equal(1d - CameraPacing.EaseIn.Eased(1d - share), CameraPacing.EaseOut.Eased(share), precision: 12));
}
