using Rasm.RhinoCommon.Viewport.Pages;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Pages;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameArrangementTests {
    [Fact]
    public void ADeletedDetailLeavesItsCellVacantAndTheShortLastRowUsesTheWholeWidth() {
        Guid first = Guid.NewGuid();
        Guid last = Guid.NewGuid();
        FrameArrangement grid = new FrameArrangement.Grid([[Guid.NewGuid(), first], [last]], FrameAlignment.Start, FrameAlignment.Center);
        BoundingBox frame = new(3, 2, 0, 13, 8, 0);

        Assert.Equal(Seq((first, new Vector3d(37, 65, 0)), (last, new Vector3d(-23, 25, 0))),
            grid.Offsets(new BoundingBox(-20, 10, 0, 100, 90, 0), HashMap((first, frame), (last, frame))));
    }

    [Fact]
    public void DistributedDetailsLeaveEqualMarginsAndGapsWithoutMovingAcrossTheOtherAxis() {
        Guid first = Guid.NewGuid();
        Guid last = Guid.NewGuid();
        BoundingBox region = new(0, 0, 0, 60, 90, 0);
        HashMap<Guid, BoundingBox> frames = HashMap((first, new BoundingBox(-7, 4, 0, 3, 24, 0)), (last, new BoundingBox(-7, 4, 0, 13, 44, 0)));

        Assert.Equal(Seq((first, new Vector3d(17, 0, 0)), (last, new Vector3d(37, 0, 0))), new FrameArrangement.Distribute([first, last], PaperAxis.Horizontal).Offsets(region, frames));
        Assert.Equal(Seq((first, new Vector3d(0, 6, 0)), (last, new Vector3d(0, 36, 0))), new FrameArrangement.Distribute([first, last], PaperAxis.Vertical).Offsets(region, frames));
    }

    [Theory]
    [InlineData(240d, 60d, 0d, 60d, 420d, 297d)]
    [InlineData(360d, 300d, 0d, 0d, 360d, 297d)]
    public void AKeepOutPastThePaperEdgeLeavesTheLargestUnobstructedStrip(double left, double top, double fromX, double fromY, double toX, double toY)
        => Assert.Equal(new BoundingBox(fromX, fromY, 0, toX, toY, 0),
            FrameArrangement.Clear(new BoundingBox(0, 0, 0, 420, 297, 0), new BoundingBox(left, -1, -1, 421, top, 1)));
}
