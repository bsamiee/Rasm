using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.Skia.Layout;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Display.Pages;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameArrangementTests {
    [Fact]
    public void ADeletedDetailLeavesItsCellVacantAndTheShortLastRowUsesTheWholeWidth() {
        Guid first = Guid.NewGuid();
        Guid last = Guid.NewGuid();
        FrameArrangement grid = new FrameArrangement.Grid([[Guid.NewGuid(), first], [last]], FrameAlignment.Start, FrameAlignment.Center);
        BoundingBox frame = new(3, 2, 0, 13, 8, 0);

        Assert.Equal(Seq((first, new Vector3d(37, 65, 0)), (last, new Vector3d(-23, 25, 0))),
            grid.Offsets(new BoundingBox(-20, 10, 0, 100, 90, 0), HashMap((first, frame), (last, frame))).ThrowIfFail());
    }

    [Fact]
    public void DistributedDetailsLeaveEqualMarginsAndGapsWithoutMovingAcrossTheOtherAxis()
        => Gen.Int[1, 40].Select(Gen.Int[1, 40], static (width, height) => (Width: width, Height: height)).Array[2, 12]
            .Select(Gen.Int[-100, 100], Gen.Int[1, 50], Gen.Bool).Sample(static (sizes, origin, gap, vertical) => {
                int clearance = (sizes.Length + 1) * gap;
                BoundingBox field = new(origin, -origin, 0, origin + sizes.Sum(static size => size.Width) + clearance,
                    -origin + sizes.Sum(static size => size.Height) + clearance, 0);
                Seq<Guid> ids = toSeq(Enumerable.Range(1, sizes.Length).Reverse().Select(static index => new Guid(index, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)));
                HashMap<Guid, BoundingBox> frames = toHashMap(ids.Zip(sizes, static (id, size) => (id, new BoundingBox(-7, 4, 0, size.Width - 7, size.Height + 4, 0))));
                FrameArrangement arrangement = new FrameArrangement.Distribute(ids, vertical ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal);
                Seq<(Guid Id, Vector3d Offset)> placed = arrangement.Offsets(field, frames).ThrowIfFail();
                Assert.Equal(ids, placed.Map(static row => row.Id));
                Vector3d along = vertical ? Vector3d.YAxis : Vector3d.XAxis;
                Vector3d across = vertical ? Vector3d.XAxis : Vector3d.YAxis;
                Assert.All(placed, row => Assert.Equal(0d, row.Offset * across));
                IEnumerable<Point3d> starts = placed.Select(row => frames[row.Id].Min + row.Offset).Append(field.Max);
                IEnumerable<Point3d> ends = placed.Select(row => frames[row.Id].Max + row.Offset).Prepend(field.Min);
                Assert.All(starts.Zip(ends), pair => Assert.Equal(gap, (pair.First - pair.Second) * along));
            });

    [Theory]
    [InlineData(240d, 60d, 0d, 60d, 420d, 297d)]
    [InlineData(360d, 300d, 0d, 0d, 360d, 297d)]
    public void AKeepOutPastThePaperEdgeLeavesTheLargestUnobstructedStrip(double left, double top, double fromX, double fromY, double toX, double toY)
        => Assert.Equal(new BoundingBox(fromX, fromY, 0, toX, toY, 0),
            FrameArrangement.Clear(new BoundingBox(0, 0, 0, 420, 297, 0), new BoundingBox(left, -1, -1, 421, top, 1)));
}
