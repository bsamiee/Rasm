using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Clouds;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Clouds;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CloudCutTests {
    [Fact]
    public Task CuttingAScanPartitionsEveryReturnWithItsChannelsEvenWhenThePlaneMisses()
        => ModelGrid.Frame.Select(Gen.Int[-3, 3]).SampleAsync(static async (plane, shift) => {
            using PointCloud scan = new();
            Seq<(int Return, double Height, Color Color)> samples = toSeq(Enumerable.Range(0, 5))
                .Map(index => (Return: index, Height: index - 1.5d + shift, Color: Color.FromArgb(index, 87, 55))).Strict();
            samples.Iter(row => scan.Add(plane.PointAt(row.Return, 0d, row.Height), row.Height > 0d ? plane.ZAxis : -plane.ZAxis,
                row.Color, row.Return * row.Return));
            using CloudHalves halves = await RhinoHost.RunAsync(new CloudCut(plane).Run(ModelGrid.Model, scan));
            Assert.All(Seq((Cloud: halves.Above, Positive: true), (Cloud: halves.Below, Positive: false)), half => {
                Seq<(int Return, double Height, Color Color)> expected = samples.Filter(row => (row.Height > 0d) == half.Positive);
                Assert.Equal(!expected.IsEmpty, half.Cloud.IsSome);
                half.Cloud.Iter(cloud => {
                    Assert.NotSame(scan, cloud);
                    Assert.Equal(expected.Count, cloud.Count);
                    Assert.All(expected, row => {
                        PointCloudItem hit = Assert.Single(cloud, item => item.Location.DistanceTo(plane.PointAt(row.Return, 0d, row.Height)) <= ModelGrid.Model.Absolute);
                        Assert.Equal(row.Color.ToArgb(), hit.Color.ToArgb());
                        Assert.Equal((double)(row.Return * row.Return), hit.PointValue);
                        Assert.Equal(1, hit.Normal.IsParallelTo(half.Positive ? plane.ZAxis : -plane.ZAxis, ModelGrid.Model.Angle));
                    });
                });
            });
        }, iter: 24);
}
