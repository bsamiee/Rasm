using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Viewport.Pages;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport;

public sealed class FrameArrangementTests {
    [Fact]
    public void DistributedDetailsLeaveEqualMarginsAndGapsWithoutMovingAcrossTheOtherAxis()
        => Gen.Int[1, 40].Array[2, 12].Select(Gen.Int[-100, 100], Gen.Int[1, 50], Gen.Bool).Sample(static (widths, origin, gap, vertical) => {
            int span = widths.Sum() + (widths.Length + 1) * gap;
            BoundingBox field = new(origin, origin, 0, origin + span, origin + span, 0);
            Seq<Guid> ids = toSeq(Enumerable.Range(1, widths.Length).Select(static index => new Guid(index, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)));
            HashMap<Guid, BoundingBox> frames = toHashMap(ids.Zip(widths, static (id, width) => (id, new BoundingBox(-7, 4, 0, width - 7, width + 4, 0))));
            FrameArrangement arrangement = new FrameArrangement.Distribute(ids, vertical ? PaperAxis.Vertical : PaperAxis.Horizontal);
            Seq<(Guid Id, Vector3d Offset)> placed = arrangement.Offsets(field, frames);
            Assert.Equal(ids, placed.Map(static row => row.Id));
            Vector3d along = vertical ? Vector3d.YAxis : Vector3d.XAxis;
            Vector3d across = vertical ? Vector3d.XAxis : Vector3d.YAxis;
            Assert.All(placed, row => Assert.Equal(0d, row.Offset * across));
            IEnumerable<Point3d> starts = placed.Select(row => frames[row.Id].Min + row.Offset).Append(field.Max);
            IEnumerable<Point3d> ends = placed.Select(row => frames[row.Id].Max + row.Offset).Prepend(field.Min);
            Assert.All(starts.Zip(ends), pair => Assert.Equal((double)gap, (pair.First - pair.Second) * along));
        });
}
