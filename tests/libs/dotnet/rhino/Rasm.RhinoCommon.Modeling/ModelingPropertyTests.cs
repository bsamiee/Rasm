using CsCheck;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Clouds;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class ModelingPropertyTests {
    [Fact]
    public Task CuttingAScanPartitionsEveryReturnWithItsIntensityAndNormalEvenWhenThePlaneMisses()
        => ModelGrid.Frame.Select(Gen.Int[-3, 3]).SampleAsync(static async (plane, shift) => {
            using PointCloud scan = new();
            Seq<(int Return, double Height)> samples = toSeq(Enumerable.Range(0, 5))
                .Map(index => (Return: index, Height: index - 1.5d + shift)).Strict();
            samples.Iter(row => scan.Add(plane.PointAt(row.Return, 0d, row.Height), row.Height > 0d ? plane.ZAxis : -plane.ZAxis,
                System.Drawing.Color.Gray, row.Return * row.Return));
            using CloudHalves halves = await RhinoHost.RunAsync(new CloudCut(plane).Run(ModelGrid.Model, scan));
            Assert.All(Seq((Cloud: halves.Above, Positive: true), (Cloud: halves.Below, Positive: false)), half => {
                Seq<(int Return, double Height)> expected = samples.Filter(row => (row.Height > 0d) == half.Positive);
                Assert.Equal(!expected.IsEmpty, half.Cloud.IsSome);
                half.Cloud.Iter(cloud => {
                    Assert.NotSame(scan, cloud);
                    Assert.Equal(expected.Count, cloud.Count);
                    Assert.All(expected, row => {
                        PointCloudItem hit = Assert.Single(cloud, item => item.Location.DistanceTo(plane.PointAt(row.Return, 0d, row.Height)) <= ModelGrid.Model.Absolute);
                        Assert.Equal((double)(row.Return * row.Return), hit.PointValue);
                        Assert.Equal(1, hit.Normal.IsParallelTo(half.Positive ? plane.ZAxis : -plane.ZAxis, ModelGrid.Model.Angle));
                    });
                });
            });
        }, iter: 24);

    [Fact]
    public void DistanceIsZeroOnTheBoundaryAloneWhateverBoundsTheInterior()
        => ModelGrid.Frame.Select(Gen.OneOf(0d, 0.1, 0.5, 1d, 2d, 1000d), Gen.Bool).Sample(static (placement, multiple, inside) => {
            double offset = (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            using Brep solid = new Box(placement, new Interval(-8, 8), new Interval(-6, 6), new Interval(-4, 4)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-8, -6, -4, 8, 6, 4), 1, 1, 1);
            using Curve outline = new Rectangle3d(placement, new Interval(-8, 8), new Interval(-6, 6)).ToNurbsCurve();
            Point3d local = new(8d + offset, 1d, 0d);
            double tolerance = Math.Max(RhinoMath.ZeroTolerance, 0.01 * Math.Abs(offset));
            Assert.Equal(offset, Interior.Solid.Validated(solid).ThrowIfFail().Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y, local.Z)).ThrowIfFail(), tolerance);
            Assert.Equal(offset, Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, local).ThrowIfFail(), tolerance);
            Assert.Equal(offset, Interior.Planar.Validated(outline, placement).ThrowIfFail()
                .Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y)).ThrowIfFail(), tolerance);
        });

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task EachUnionedRegionNamesExactlyTheOperandsItCovers(bool planar)
        => ModelGrid.Frame.Select(Gen.Int[2, 4]).SampleAsync(async (placement, count) => {
            Seq<Interval> spans = toSeq(Enumerable.Range(0, 2 * count))
                .Map(static index => index % 2 * 100 + index / 2 * 3)
                .Map(static start => new Interval(start, start + 4))
                .Strict();
            Interval depth = new(0d, 5d);
            using Shapes<Brep> operands = new(spans.Map(span => {
                using PlaneSurface patch = new(placement, span, depth);
                return planar ? patch.ToBrep() : new Box(placement, span, depth, new Interval(0d, 2d)).ToBrep();
            }).Strict());
            using Shapes<Brep> regions = await RhinoHost.RunAsync(
                new SolidBoolean(SetOperation.Union) { Planar = planar ? Some(placement) : None }
                    .Run(ModelGrid.Model, new Operands<Brep>(operands.Values.Take(count), operands.Values.Skip(count))));
            Assert.Equal(2, regions.Values.Count);
            Assert.Equal(2, regions.Sources.Count);
            Assert.All(Seq(0, 1), side => {
                double length = 3d * count + 1d;
                Point3d center = placement.PointAt(100d * side + length / 2d, depth.Mid, planar ? 0d : 1d);
                int index = Assert.Single(Enumerable.Range(0, 2), i => regions.Values[i].GetBoundingBox(accurate: true).Center.DistanceTo(center) <= ModelGrid.Model.Absolute);
                Brep region = regions.Values[index];
                Assert.Equal(length * depth.Length * (planar ? 1d : 2d), planar ? region.GetArea() : region.GetVolume(), ModelGrid.Model.Absolute);
                Assert.Equal(Enumerable.Range(0, count).Select(step => 2 * step + side), regions.Sources[index].Order());
            });
        }, iter: 10);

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
            using PointCloud cloud = new();
            cloud.AddRange(scan);
            using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(12).Run(ModelGrid.Model, cloud).Bind(static made => made.Only));
            Assert.Equal(scan.Length, oriented.Count);
            Assert.All(oriented, (item, index) => {
                Assert.Equal(scan[index], item.Location);
                Vector3d radial = item.Location - placement.Origin;
                Vector3d gradient = (radial * placement.XAxis / 81d) * placement.XAxis
                    + (radial * placement.YAxis / 49d) * placement.YAxis + (radial * placement.ZAxis / 36d) * placement.ZAxis;
                Assert.Equal(1d, item.Normal.Length, ModelGrid.Model.Absolute);
                Assert.True(item.Normal * gradient > double.Cos(double.Pi / 12d) * gradient.Length);
            });
        }, iter: 10);

}
