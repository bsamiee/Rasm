using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometrySplitTests {
    [Fact]
    public void ReplacingAHalfTransfersOnlyTheCurrentReturnsToTheOwner() {
        using PointCloud original = new();
        using PointCloud replacement = new();
        using PointCloud below = new();
        using SplitShapes<PointCloud> halves = new(below) { CutAway = [original] };
        (halves with { CutAway = [replacement] }).Dispose();
        Assert.Equal((false, true, true), (original.Disposed, replacement.Disposed, below.Disposed));
    }

    [Fact]
    public Task CuttingAScanPartitionsEveryReturnWithItsChannelsEvenWhenThePlaneMisses()
        => Assert.AllAsync(Enumerable.Range(-3, 7), static shift => ModelGrid.Frame.SampleAsync(async plane => {
            using PointCloud scan = new();
            Seq<(bool Above, Point3d Point, Vector3d Normal, Color Color, double Value)> samples = toSeq(Enumerable.Range(0, 5)).Map(index => {
                double height = index - 1.5d + shift;
                double value = (double)index * index;
                return (height > 0d, plane.PointAt(index, 0d, height), int.IsEvenInteger(index) ? plane.ZAxis : -plane.ZAxis, Color.FromArgb(index, 87, 55), value);
            }).Strict();
            samples.Iter(row => scan.Add(row.Point, row.Normal, row.Color, row.Value));
            using SplitShapes<PointCloud> halves = await RhinoHost.RunAsync(new GeometrySplit.Trim(plane).Run<PointCloud>(ModelGrid.Model, scan));
            Assert.All(Seq((Cloud: Optional(halves.CutAway.SingleOrDefault()), Positive: true), (Cloud: Optional(halves.Values.SingleOrDefault()), Positive: false)), half => {
                Assert.Equal(samples.Exists(row => row.Above == half.Positive), half.Cloud.IsSome);
                half.Cloud.Iter(cloud => {
                    Assert.NotSame(scan, cloud);
                    Assert.Equal(samples.Filter(row => row.Above == half.Positive).Select(static row => (row.Point, row.Normal, row.Color.ToArgb(), row.Value)),
                        cloud.OrderBy(static item => item.PointValue).Select(static item => (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)));
                });
            });
        }, iter: 4));
}

public sealed class CloudEditTests {
    private static Seq<ComponentIndex> Picks(params Seq<int> points) => points.Map(static at => new ComponentIndex(ComponentIndexType.PointCloudPoint, at)).Strict();

    // --- [RETURNS]

    [Fact]
    public async Task RemovingReturnsMovesVisibilityWithoutCreatingOtherChannels() {
        using PointCloud scan = new([Point3d.Origin, new(1, 0, 0), new(2, 0, 0), new(3, 0, 0)]);
        scan[0].Hidden = true;
        scan[3].Hidden = true;
        using PointCloud kept = await RhinoHost.RunAsync(new GeometryEdit.Delete(Picks(0, 2)).Run<PointCloud>(ModelGrid.Model, scan));
        Assert.Equal([(1d, false), (3d, true)], kept.Select(static item => (item.X, item.Hidden)));
        Assert.Equal(1, kept.HiddenPointCount);
        Assert.False(kept.ContainsColors || kept.ContainsNormals || kept.ContainsPointValues);
    }

    [Fact]
    public async Task RepeatedPicksRemoveTheirReturnOnceAndDoNotRenumberTheOneThatIsAbsent() {
        using PointCloud first = new();
        using PointCloud second = new();
        Point3d shared = new(2, 3, 4);
        first.Add(shared, Vector3d.XAxis, Color.Red, 11d);
        first.Add(Point3d.Origin, Vector3d.YAxis, Color.Green, 12d);
        second.Add(shared, -Vector3d.XAxis, Color.Blue, 21d);
        second.Add(new Point3d(8, 0, 0), Vector3d.ZAxis, Color.White, 22d);
        EditSequence edit = new(new CloudEdit.Merge(second), new GeometryEdit.Delete(Picks(3, 0, 3)));
        using PointCloud kept = await RhinoHost.RunAsync(edit.Run<PointCloud>(ModelGrid.Model, first));
        Assert.Equal([(Point3d.Origin, Vector3d.YAxis, Color.Green.ToArgb(), 12d), (shared, -Vector3d.XAxis, Color.Blue.ToArgb(), 21d)],
            kept.Select(static item => (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)));
        Assert.Equal([11d, 12d], first.Select(static item => item.PointValue));
        Assert.Equal([21d, 22d], second.Select(static item => item.PointValue));
        Assert.Equal(Some(2), (await Expect.FailReasonAsync(new GeometryEdit.Delete(Picks(0, 0, 2)).Stepped(ModelGrid.Model).Run(first), RhinoReason.OutOfRange)).Index);
    }

    [Fact]
    public async Task ARejectedSubsampleLeavesTheBorrowedScanAndItsNormalsIntact() {
        using PointCloud cloud = new();
        cloud.Add(Point3d.Origin, Vector3d.XAxis);
        cloud.Add(new Point3d(2, 1, 4), Vector3d.YAxis);
        EditSequence edit = new(new GeometryEdit.Delete(Picks(1)), new CloudEdit.Subsample(-1));
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(edit.Run(ModelGrid.Model, cloud), RhinoReason.OutOfRange)).Index);
        Assert.Equal([Vector3d.XAxis, Vector3d.YAxis], cloud.Select(static item => item.Normal));
    }

    // --- [NORMALS]

    [Fact]
    public async Task NeighborsOnOneLineHaveNoNormalWhileThoseOfASquareHaveOne() {
        using PointCloud line = new([Point3d.Origin, new Point3d(1, 0, 0), new Point3d(2, 0, 0)]);
        using PointCloud square = new([new Point3d(-1, -1, 0), new(1, -1, 0), new(1, 1, 0), new(-1, 1, 0)]);
        _ = await Expect.FailReasonAsync(new CloudEdit.Normals(3).Run(ModelGrid.Model, line), RhinoReason.Declined);
        Assert.False(line.ContainsNormals);
        using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(4).Run<PointCloud>(ModelGrid.Model, square));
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
            using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(12).Run<PointCloud>(ModelGrid.Model, cloud));
            Assert.Equal(scan, oriented.Select(static item => item.Location));
            Assert.All(oriented, item => {
                Vector3d radial = item.Location - placement.Origin;
                Vector3d gradient = radial * placement.XAxis / 81d * placement.XAxis
                    + radial * placement.YAxis / 49d * placement.YAxis + radial * placement.ZAxis / 36d * placement.ZAxis;
                Assert.Equal(1d, item.Normal.Length, ModelGrid.Model.Absolute);
                Assert.True(item.Normal * gradient > double.Cos(double.Pi / 12d) * gradient.Length);
            });
        }, iter: 10);
}
