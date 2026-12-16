using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Clouds;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class CloudsTests {
    [Fact]
    public async Task RemovingRepeatedIndicesAfterAMergePreservesTheOtherReturnAtTheSameLocation() {
        using PointCloud first = new();
        using PointCloud second = new();
        Point3d shared = new(2, 3, 4);
        first.Add(shared, Vector3d.XAxis, Color.Red, 11d);
        first.Add(Point3d.Origin, Vector3d.YAxis, Color.Green, 12d);
        second.Add(shared, -Vector3d.XAxis, Color.Blue, 21d);
        second.Add(new Point3d(8, 0, 0), Vector3d.ZAxis, Color.White, 22d);
        Recipe<PointCloud> edit = new(new CloudEdit.Merge(second), new CloudEdit.Remove([3, 0, 3]));
        using PointCloud kept = await RhinoHost.RunAsync(edit.Run(ModelGrid.Model, first).Bind(static made => made.Only));
        Assert.Collection(kept,
            static item => Assert.Equal((Point3d.Origin, Vector3d.YAxis, Color.Green.ToArgb(), 12d),
                (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)),
            item => Assert.Equal((shared, -Vector3d.XAxis, Color.Blue.ToArgb(), 21d),
                (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)));
        Assert.Equal([11d, 12d], first.Select(static item => item.PointValue));
        Assert.Equal([21d, 22d], second.Select(static item => item.PointValue));
    }

    [Fact]
    public async Task ARejectedSubsampleLeavesTheBorrowedScanAndItsNormalsIntact() {
        using PointCloud cloud = new();
        cloud.Add(Point3d.Origin, Vector3d.XAxis);
        cloud.Add(new Point3d(2, 1, 4), Vector3d.YAxis);
        Recipe<PointCloud> edit = new(new CloudEdit.Remove([1]), new CloudEdit.Subsample(-1));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(edit.Run(ModelGrid.Model, cloud), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal([Vector3d.XAxis, Vector3d.YAxis], cloud.Select(static item => item.Normal));
    }

    [Fact]
    public async Task ACollinearNeighborhoodCannotProduceAnArbitraryNormal() {
        using PointCloud cloud = new([Point3d.Origin, new Point3d(1, 0, 0), new Point3d(2, 0, 0)]);
        _ = await Expect.FailReasonAsync(new CloudEdit.Normals(3).Run(ModelGrid.Model, cloud), RhinoReason.Declined);
        Assert.False(cloud.ContainsNormals);
    }
}
