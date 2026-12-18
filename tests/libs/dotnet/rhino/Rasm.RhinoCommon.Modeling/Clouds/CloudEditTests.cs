using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Clouds;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Clouds;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CloudEditTests {

    // --- [RETURNS]

    [Fact]
    public async Task RepeatedPicksDoNotRenumberAnInvalidReturn() {
        using PointCloud scan = new([Point3d.Origin]);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new CloudEdit.Remove([0, 0, 1]).Stepped(ModelGrid.Model).Run(scan), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task RemovingReturnsMovesVisibilityWithoutCreatingOtherChannels() {
        using PointCloud scan = new([Point3d.Origin, new(1, 0, 0), new(2, 0, 0), new(3, 0, 0)]);
        scan[0].Hidden = true;
        scan[3].Hidden = true;
        using PointCloud kept = await RhinoHost.RunAsync(new CloudEdit.Remove([0, 2]).Run(ModelGrid.Model, scan).Bind(static made => made.Only));
        Assert.Equal([(1d, false), (3d, true)], kept.Select(static item => (item.X, item.Hidden)));
        Assert.Equal(1, kept.HiddenPointCount);
        Assert.False(kept.ContainsColors || kept.ContainsNormals || kept.ContainsPointValues);
    }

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

    // --- [NORMALS]

    [Fact]
    public async Task ACollinearNeighborhoodCannotProduceAnArbitraryNormal() {
        using PointCloud cloud = new([Point3d.Origin, new Point3d(1, 0, 0), new Point3d(2, 0, 0)]);
        _ = await Expect.FailReasonAsync(new CloudEdit.Normals(3).Run(ModelGrid.Model, cloud), RhinoReason.Declined);
        Assert.False(cloud.ContainsNormals);
    }

    [Fact]
    public async Task APlanarNeighborhoodWithEqualSpreadsHasAUniqueNormalAxis() {
        using PointCloud square = new([new Point3d(-1, -1, 0), new(1, -1, 0), new(1, 1, 0), new(-1, 1, 0)]);
        using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(4).Run(ModelGrid.Model, square).Bind(static made => made.Only));
        Assert.Equal(4, oriented.Count);
        Assert.All(oriented, static item => Assert.Equal(1d, double.Abs(item.Normal.Z), ModelGrid.Model.Angle));
    }

    [Fact]
    public Task NormalsOfAClosedScanPointOutwardUnderAnyPlacement()
        => ModelGrid.Frame.SampleAsync(static async placement => {
            const int Count = 600;
            Point3d[] scan = [.. Enumerable.Range(0, Count).Select(index => {
                double height = 1d - 2d * (index + 0.5) / Count;
                (double sin, double cos) = double.SinCos(index * Math.PI * (3d - Math.Sqrt(5d)));
                double radius = Math.Sqrt(1d - height * height);
                return placement.PointAt(9d * radius * cos, 7d * radius * sin, 6d * height);
            })];
            using PointCloud cloud = new([.. scan]);
            using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(12).Run(ModelGrid.Model, cloud).Bind(static made => made.Only));
            Assert.Equal(scan.Length, oriented.Count);
            Assert.All(oriented, (item, index) => {
                Assert.Equal(scan[index], item.Location);
                Vector3d radial = item.Location - placement.Origin;
                Vector3d gradient = radial * placement.XAxis / 81d * placement.XAxis
                    + radial * placement.YAxis / 49d * placement.YAxis + radial * placement.ZAxis / 36d * placement.ZAxis;
                Assert.Equal(1d, item.Normal.Length, ModelGrid.Model.Absolute);
                Assert.True(item.Normal * gradient > double.Cos(double.Pi / 12d) * gradient.Length);
            });
        }, iter: 10);
}
