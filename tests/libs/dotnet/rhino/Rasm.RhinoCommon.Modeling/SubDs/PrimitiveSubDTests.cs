using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveSubDTests {
    [Theory]
    [InlineData(SubDEndCapStyle.Unset, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData((SubDEndCapStyle)byte.MaxValue, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Unset, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, (SubDEdgeTag)byte.MaxValue, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, SubDComponentLocation.Unset)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, (SubDComponentLocation)byte.MaxValue)]
    public async Task UnspecifiedOrUnknownCapAndRadiusOptionsAreRefused(SubDEndCapStyle cap, SubDEdgeTag edges, SubDComponentLocation at) {
        PrimitiveSubD operation = new() { Cap = cap, CapEdges = edges, VertexLocation = at };
        _ = await Expect.FailReasonAsync(operation.Run(ModelGrid.Model, new Cylinder(new Circle(Plane.WorldXY, 4d), 7d)), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(SubDEndCapStyle.None)]
    [InlineData(SubDEndCapStyle.Triangles)]
    [InlineData(SubDEndCapStyle.Quads)]
    [InlineData(SubDEndCapStyle.Ngon)]
    public async Task AConeKeepsItsCreasedBaseOnTheCircleUnderEveryCap(SubDEndCapStyle cap) {
        using SubD cone = await RhinoHost.RunAsync(new PrimitiveSubD { Cap = cap }.Run(ModelGrid.Model, new Cone(Plane.WorldXY, 7d, 4d)));
        Assert.True(cone.IsValidWithLog(out string log), log);
        Assert.Equal(cap is not SubDEndCapStyle.None, cone.IsSolid);
        Seq<SubDVertex> rim = toSeq(cone.Vertices).Filter(static vertex => vertex.ControlNetPoint.Z > 6.9d && vertex.ControlNetPoint.DistanceTo(new Point3d(0, 0, 7)) > 1d);
        Assert.Equal(8, rim.Count);
        Assert.All(rim, static vertex => Assert.Equal(4d, vertex.SurfacePoint().DistanceTo(new Point3d(0, 0, 7)), ModelGrid.Model.Absolute));
        Assert.Equal(8, toSeq(cone.Edges).Filter(static edge => edge.Tag is SubDEdgeTag.Crease).Count);
    }

    [Fact]
    public async Task ATileKeepsItsArrisesAndTheRadiiOfBothItsFaces() {
        Revolution tile = new(new TruncatedCone(Plane.WorldXY, 400d, 100d, 80d)) { Angles = new(0d, double.Pi), Wall = new(0d, 14d) };
        using SubD subd = await RhinoHost.RunAsync(new PrimitiveSubD().Run(ModelGrid.Model, tile));
        Assert.True(subd.IsValidWithLog(out string log), log);
        Assert.True(subd.IsSolid);
        Assert.Equal(40, toSeq(subd.Edges).Filter(static edge => edge.Tag is SubDEdgeTag.Crease).Count);
        double wall = double.Hypot(20d, 400d) / 400d * 14d;
        Assert.All(subd.Vertices, vertex => {
            Point3d at = vertex.SurfacePoint();
            double inner = double.Lerp(100d, 80d, at.Z / 400d);
            double radius = double.Hypot(at.X, at.Y);
            Assert.InRange(double.Min(double.Abs(radius - inner), double.Abs(radius - inner - wall)), 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task ATorusPassesThroughItsRadiiAndHasNoCreaseAtTheSeam() {
        using SubD ring = await RhinoHost.RunAsync(new PrimitiveSubD().Run(ModelGrid.Model, new Torus(Plane.WorldXY, 9d, 2d)));
        Assert.True(ring.IsSolid);
        Assert.DoesNotContain(ring.Edges, static edge => edge.Tag is SubDEdgeTag.Crease);
        Assert.All(ring.Vertices, static vertex => {
            Point3d at = vertex.SurfacePoint();
            Assert.Equal(2d, double.Hypot(double.Hypot(at.X, at.Y) - 9d, at.Z), ModelGrid.Model.Absolute);
        });
    }
}
