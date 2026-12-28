using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CloudCutTests {
    [Fact]
    public Task CuttingAScanPartitionsEveryReturnWithItsChannelsEvenWhenThePlaneMisses()
        => ModelGrid.Frame.Select(Gen.Int[-3, 3]).SampleAsync(static async (plane, shift) => {
            using PointCloud scan = new();
            Seq<(bool Above, Point3d Point, Vector3d Normal, Color Color, double Value)> samples = toSeq(Enumerable.Range(0, 5)).Map(index => {
                double height = index - 1.5d + shift;
                double value = (double)index * index;
                return (height > 0d, plane.PointAt(index, 0d, height), int.IsEvenInteger(index) ? plane.ZAxis : -plane.ZAxis, Color.FromArgb(index, 87, 55), value);
            }).Strict();
            samples.Iter(row => scan.Add(row.Point, row.Normal, row.Color, row.Value));
            using CloudHalves halves = await RhinoHost.RunAsync(new CloudCut(plane).Run(ModelGrid.Model, scan));
            Assert.All(Seq((Cloud: halves.Above, Positive: true), (Cloud: halves.Below, Positive: false)), half => {
                Assert.Equal(samples.Exists(row => row.Above == half.Positive), half.Cloud.IsSome);
                half.Cloud.Iter(cloud => {
                    Assert.NotSame(scan, cloud);
                    Assert.Equal(samples.Filter(row => row.Above == half.Positive).Select(static row => (row.Point, row.Normal, row.Color.ToArgb(), row.Value)),
                        cloud.OrderBy(static item => item.PointValue).Select(static item => (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)));
                });
            });
        }, iter: 28);
}

public sealed class CloudEditTests {

    // --- [RETURNS]

    [Fact]
    public async Task RemovingReturnsMovesVisibilityWithoutCreatingOtherChannels() {
        using PointCloud scan = new([Point3d.Origin, new(1, 0, 0), new(2, 0, 0), new(3, 0, 0)]);
        scan[0].Hidden = true;
        scan[3].Hidden = true;
        using PointCloud kept = await RhinoHost.RunAsync(new CloudEdit.Remove([0, 2]).Run(ModelGrid.Model, scan));
        Assert.Equal([(1d, false), (3d, true)], kept.Select(static item => (item.X, item.Hidden)));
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
        EditSequence<PointCloud> edit = new(new CloudEdit.Merge(second), new CloudEdit.Remove([3, 0, 3]));
        using PointCloud kept = await RhinoHost.RunAsync(edit.Run(ModelGrid.Model, first));
        Assert.Equal([(Point3d.Origin, Vector3d.YAxis, Color.Green.ToArgb(), 12d), (shared, -Vector3d.XAxis, Color.Blue.ToArgb(), 21d)],
            kept.Select(static item => (item.Location, item.Normal, item.Color.ToArgb(), item.PointValue)));
        Assert.Equal([11d, 12d], first.Select(static item => item.PointValue));
        Assert.Equal(Some(2), (await Expect.FailReasonAsync(new CloudEdit.Remove([0, 0, 2]).Stepped(ModelGrid.Model).Run(first), RhinoReason.OutOfRange)).Index);
    }

    // --- [NORMALS]

    [Fact]
    public async Task NeighborsOnOneLineHaveNoNormalWhileThoseOfASquareHaveOne() {
        using PointCloud line = new([Point3d.Origin, new Point3d(1, 0, 0), new Point3d(2, 0, 0)]);
        using PointCloud square = new([new Point3d(-1, -1, 0), new(1, -1, 0), new(1, 1, 0), new(-1, 1, 0)]);
        _ = await Expect.FailReasonAsync(new CloudEdit.Normals(3).Run(ModelGrid.Model, line), RhinoReason.Declined);
        using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(4).Run(ModelGrid.Model, square));
        Assert.All(oriented, static item => Assert.Equal(1d, double.Abs(item.Normal.Z), ModelGrid.Model.Angle));
    }

    [Fact]
    public Task NormalsOfAClosedScanPointOutwardUnderAnyPlacement()
        => ModelGrid.Frame.SampleAsync(static async placement => {
            const int Count = 600;
            using PointCloud cloud = new([.. Enumerable.Range(0, Count).Select(index => {
                double height = 1d - 2d * (index + 0.5) / Count;
                (double sin, double cos) = double.SinCos(index * Math.PI * (3d - Math.Sqrt(5d)));
                double radius = Math.Sqrt(1d - height * height);
                return placement.PointAt(9d * radius * cos, 7d * radius * sin, 6d * height);
            })]);
            using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(12).Run(ModelGrid.Model, cloud));
            Assert.All(oriented, item => {
                Vector3d radial = item.Location - placement.Origin;
                Vector3d gradient = radial * placement.XAxis / 81d * placement.XAxis
                    + radial * placement.YAxis / 49d * placement.YAxis + radial * placement.ZAxis / 36d * placement.ZAxis;
                Assert.Equal(1d, item.Normal.Length, ModelGrid.Model.Absolute);
                Assert.True(item.Normal * gradient > double.Cos(double.Pi / 12d) * gradient.Length);
            });
        }, iter: 10);
}
