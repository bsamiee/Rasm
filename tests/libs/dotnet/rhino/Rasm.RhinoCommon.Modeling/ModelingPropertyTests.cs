using CsCheck;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Clouds;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class ModelingPropertyTests {
    [Fact]
    public void DistanceIsZeroOnTheBoundaryAloneWhateverBoundsTheInterior()
        => s_placement.Select(Gen.OneOf(0d, 0.1, 0.5, 1d, 2d, 1000d), Gen.Bool).Sample(static (placement, multiple, inside) => {
            double offset = (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            using Brep solid = new Box(placement, new Interval(-8, 8), new Interval(-6, 6), new Interval(-4, 4)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-8, -6, -4, 8, 6, 4), 1, 1, 1);
            using Curve outline = new Rectangle3d(placement, new Interval(-8, 8), new Interval(-6, 6)).ToNurbsCurve();
            Point3d local = new(8d + offset, 1d, 0d);
            double planar = Math.Max(Math.Abs(local.X) - 8d, Math.Abs(local.Y) - 6d);
            double spatial = Math.Max(planar, Math.Abs(local.Z) - 4d);
            double tolerance = Math.Max(RhinoMath.ZeroTolerance, 0.01 * Math.Abs(offset));
            Assert.Equal(spatial, Interior.Solid.Validated(solid).ThrowIfFail().Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y, local.Z)).ThrowIfFail(), tolerance);
            Assert.Equal(spatial, Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, local).ThrowIfFail(), tolerance);
            Assert.Equal(planar, Interior.Planar.Validated(outline, placement).ThrowIfFail()
                .Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y)).ThrowIfFail(), tolerance);
        });

    [Fact]
    public Task EachUnionedRegionNamesExactlyTheOperandsItCovers()
        => s_placement.Select(Gen.Int[2, 4]).SampleAsync(static async (placement, count) => {
            Transform place = Transform.PlaneToPlane(Plane.WorldXY, placement);
            Seq<Interval> spans = toSeq(Enumerable.Range(0, 2 * count))
                .Map(static index => new Interval(index % 2 * 100 + index / 2 * 3, index % 2 * 100 + index / 2 * 3 + 4))
                .Strict();
            Seq<Brep> sheets = spans.Map(static span => Sheet(span, new Interval(0d, 5d))).Strict();
            Seq<Brep> boxes = spans.Map(static span => new Box(Plane.WorldXY, span, new Interval(0d, 5d), new Interval(0d, 2d)).ToBrep()).Strict();
            try {
                Assert.All(sheets + boxes, operand => Assert.True(operand.Transform(place)));
                using Shapes<Brep> flat = await RhinoHost.RunAsync(
                    new SolidBoolean(SetOperation.Union) { Planar = placement }.Run(ModelGrid.Model, new Operands<Brep>(sheets.Take(count), sheets.Skip(count))));
                using Shapes<Brep> solid = await RhinoHost.RunAsync(
                    new SolidBoolean(SetOperation.Union).Run(ModelGrid.Model, new Operands<Brep>(boxes.Take(count), boxes.Skip(count))));
                Assert.All(Seq(flat, solid), regions => Assert.Equal(
                    Seq(toSeq(Enumerable.Range(0, count)).Map(static step => 2 * step), toSeq(Enumerable.Range(0, count)).Map(static step => 2 * step + 1)),
                    toSeq(regions.Sources.Map(static owners => toSeq(owners.Order())).OrderBy(static owners => owners[0]))));
            } finally {
                (sheets + boxes).Iter(static operand => operand.Dispose());
            }
        }, iter: 10);

    [Fact]
    public Task NormalsOfAClosedScanPointOutwardUnderAnyPlacement()
        => s_placement.SampleAsync(static async placement => {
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
                Assert.True(item.Normal * (item.Location - placement.Origin) > 0d);
            });
        }, iter: 10);

    private static readonly Gen<Plane> s_placement = ModelGrid.Offset.Select(ModelGrid.Turn, static (offset, turn) => {
        Transform pose = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
        return new Plane(pose * Point3d.Origin, pose * Vector3d.XAxis, pose * Vector3d.YAxis);
    });



    private static Brep Sheet(Interval x, Interval y) {
        using PlaneSurface surface = new(Plane.WorldXY, x, y);
        return surface.ToBrep();
    }
}
