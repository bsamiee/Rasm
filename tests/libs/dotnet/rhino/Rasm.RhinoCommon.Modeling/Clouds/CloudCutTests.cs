using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Clouds;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Clouds;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CloudCutTests {
    [Fact]
    public void ReplacingAHalfTransfersOnlyTheCurrentReturnsToTheOwner() {
        using PointCloud original = new();
        using PointCloud replacement = new();
        using PointCloud below = new();
        using CloudHalves halves = new(original, below);
        (halves with { Above = replacement }).Dispose();
        Assert.False(original.Disposed);
        Assert.True(replacement.Disposed);
        Assert.True(below.Disposed);
    }

    [Theory]
    [InlineData(-3)]
    [InlineData(-2)]
    [InlineData(-1)]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public Task CuttingAScanPartitionsEveryReturnWithItsChannelsEvenWhenThePlaneMisses(int shift)
        => ModelGrid.Frame.SampleAsync(async plane => {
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
        }, iter: 4);
}
