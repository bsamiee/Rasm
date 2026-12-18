using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Viewport.Pages;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Pages;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FrameArrangementTests {

    // --- [PLACEMENT]

    [Fact]
    public void ADeletedDetailLeavesItsCellVacantAndTheShortLastRowUsesTheWholeWidth() {
        Guid first = Guid.NewGuid();
        Guid last = Guid.NewGuid();
        FrameArrangement grid = new FrameArrangement.Grid([[Guid.NewGuid(), first], [last]], FrameAlignment.Start, FrameAlignment.Center);
        BoundingBox region = new(-20, 10, 0, 100, 90, 0);
        BoundingBox frame = new(3, 2, 0, 13, 8, 0);
        Seq<(Guid Id, Vector3d Offset)> shifts = grid.Offsets(region, HashMap((first, frame), (last, frame)));

        Assert.Equal(Seq(first, last), shifts.Map(static placed => placed.Id));
        Assert.Equal(new Point3d(40, 70, 0), new Point3d(frame.Min.X, frame.Center.Y, 0) + shifts[0].Offset);
        Assert.Equal(new Point3d(-20, 30, 0), new Point3d(frame.Min.X, frame.Center.Y, 0) + shifts[1].Offset);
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
                FrameArrangement arrangement = new FrameArrangement.Distribute(ids, vertical ? PaperAxis.Vertical : PaperAxis.Horizontal);
                Seq<(Guid Id, Vector3d Offset)> placed = arrangement.Offsets(field, frames);
                Assert.Equal(ids, placed.Map(static row => row.Id));
                Vector3d along = vertical ? Vector3d.YAxis : Vector3d.XAxis;
                Vector3d across = vertical ? Vector3d.XAxis : Vector3d.YAxis;
                Assert.All(placed, row => Assert.Equal(0d, row.Offset * across));
                IEnumerable<Point3d> starts = placed.Select(row => frames[row.Id].Min + row.Offset).Append(field.Max);
                IEnumerable<Point3d> ends = placed.Select(row => frames[row.Id].Max + row.Offset).Prepend(field.Min);
                Assert.All(starts.Zip(ends), pair => Assert.Equal(gap, (pair.First - pair.Second) * along));
            });

    // --- [KEEP_OUT]

    [Fact]
    public void AKeepOutCrossingThePaperEdgeLeavesTheLargestUnobstructedStrip()
        => Gen.Int[2, 100].Select(Gen.Int[2, 100]).Sample(static (width, height) => {
            BoundingBox sheet = new(-width, 0, 0, width, height, 0);
            BoundingBox obstacle = new(-1, -1, -1, width + 1, height + 1, 1);
            Assert.Equal(new BoundingBox(-width, 0, 0, -1, height, 0), FrameArrangement.Clear(sheet, obstacle));
        });
}
