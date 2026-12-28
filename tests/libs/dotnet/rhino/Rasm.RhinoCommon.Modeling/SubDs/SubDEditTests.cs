#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDEditTests {
    private static SubD Caps() {
        using Mesh mesh = new();
        mesh.Vertices.AddVertices(new BoundingBox(0, 0, 0, 5, 3, 8).GetCorners());
        mesh.Faces.AddFace(3, 2, 1, 0);
        mesh.Faces.AddFace(4, 5, 6, 7);
        return Assert.IsType<SubD>(SubD.CreateFromMesh(mesh));
    }

    // --- [SUBDIVISION]

    [Fact]
    public async Task LocalSubdivisionDividesOnlyTheFaceOfThePersistentIdItWasGiven() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 3, 3, 2), 3, 1, 1);
        using SubD source = Assert.IsType<SubD>(SubD.CreateFromMesh(cage));
        SubDFace target = source.Faces.First(static face => face.ControlNetCenterPoint.Z is 2d);
        Point3d[] centers = [.. source.Faces.Select(static face => face.ControlNetCenterPoint)];
        using SubDEditResult refined = await RhinoHost.RunAsync(new SubDEdit.Subdivide { Faces = [target.Id] }.Tracked(ModelGrid.Model, source));
        SubDVertex middle = Assert.Single(refined.Value.Vertices, vertex => centers.Any(center => center.DistanceTo(vertex.ControlNetPoint) <= ModelGrid.Model.Absolute));
        RhinoHost.PointsClose(target.ControlNetCenterPoint, middle.ControlNetPoint, ModelGrid.Model.Absolute);
        Assert.Contains(middle.ComponentIndex(), refined.Added);
    }

    [Fact]
    public async Task CopiesOfOneCageSubdividedOnSeveralThreadsMatchTheCopyMadeAlone() {
        using SubD shared = Assert.IsType<SubD>(
            SubD.CreateSubDBox(new Box(Plane.WorldXY, new Interval(0, 5), new Interval(0, 3), new Interval(0, 8)), SubDEdgeSharpness.CreaseValue, 16, 16, 16));
        SubDEdit.Subdivide divide = new();
        using SubD alone = await RhinoHost.RunAsync(divide.Run(ModelGrid.Model, shared));
        SubD[] together = await Fixtures.TogetherAsync([.. Enumerable.Repeat<Func<Task<SubD>>>(() => RhinoHost.RunAsync(divide.Run(ModelGrid.Model, shared)), 8)]);
        Assert.All(together, made => {
            using SubD copy = made;
            Assert.Equal(alone.Vertices.Select(static vertex => (vertex.Id, vertex.ControlNetPoint)), copy.Vertices.Select(static vertex => (vertex.Id, vertex.ControlNetPoint)));
        });
    }

    // --- [BRIDGING]

    [Fact]
    public async Task ABridgeJoinsCorrespondingCornersOfOppositeLoopsAndRefusesOneLoopTwice() {
        using SubD caps = Caps();
        SubDFace bottom = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 0d);
        SubDFace top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d);
        SubDChain lower = await RhinoHost.RunAsync(SubDChain.Boundary(caps, bottom.EdgeAt(Baseline(bottom)).Id));
        SubDChain upper = await RhinoHost.RunAsync(SubDChain.Boundary(caps, top.EdgeAt(Baseline(top)).Id));
        using SubD bridged = await RhinoHost.RunAsync(new SubDEdit.Bridge(lower, upper).Run(ModelGrid.Model, caps));
        SubDEdge[] connecting = [.. bridged.Edges.Where(static edge => edge.VertexFrom.ControlNetPoint.Z != edge.VertexTo.ControlNetPoint.Z)];
        Assert.Equal(4, connecting.Length);
        Assert.All(connecting, static edge => {
            Point3d from = edge.VertexFrom.ControlNetPoint;
            Point3d to = edge.VertexTo.ControlNetPoint;
            Assert.Equal((from.X, from.Y), (to.X, to.Y));
        });
        Assert.True(bridged.IsSolid);
        _ = await Expect.FailReasonAsync(new SubDEdit.Bridge(lower, lower).Run(ModelGrid.Model, caps), RhinoReason.Repeated);

        static int Baseline(SubDFace face)
            => Enumerable.Range(0, face.EdgeCount).Single(index =>
                face.EdgeAt(index) is { VertexFrom.ControlNetPoint.Y: 0d, VertexTo.ControlNetPoint.Y: 0d });
    }

#if !WINDOWS

    // --- [NATIVE]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnOffCenterFanReplacesOnlyThePickedCapWithFourTriangles() {
        using SubD caps = Caps();
        uint top = caps.Faces.Single(static face => face.ControlNetCenterPoint.Z is 8d).Id;
        Point3d center = new(1, 2, 8);
        using SubD split = await RhinoHost.RunAsync(RhinoHost.Bound(new SubDEdit.FanFace(top) { Center = Some(center) }.Run(ModelGrid.Model, caps)));
        RhinoHost.PointsClose(new Point3d(2.5, 1.5, 0), Assert.Single(split.Faces, static face => face.EdgeCount is 4).ControlNetCenterPoint, ModelGrid.Model.Absolute);
        SubDVertex hub = Assert.Single(split.Vertices, vertex => vertex.ControlNetPoint.DistanceTo(center) <= ModelGrid.Model.Absolute);
        Assert.Equal(4, split.Faces.Count(static face => face.EdgeCount is 3));
        Assert.Equal(4, split.Edges.Count(edge => edge.VertexFrom.Id == hub.Id || edge.VertexTo.Id == hub.Id));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SmoothingEveryEdgeMovesEachCornerInwardAndLeavesTheOriginalSharp() {
        using SubD source = Assert.IsType<SubD>(
            SubD.CreateSubDBox(new Box(Plane.WorldXY, new Interval(0, 5), new Interval(0, 3), new Interval(0, 8)), SubDEdgeSharpness.CreaseValue, 1, 1, 1));
        using SubD rounded = await RhinoHost.RunAsync(RhinoHost.Bound(new SubDEdit.Tag([], SubDEdgeTag.Smooth).Run(ModelGrid.Model, source)));
        double tolerance = ModelGrid.Model.Absolute;
        BoundingBox inside = new(tolerance, tolerance, tolerance, 5d - tolerance, 3d - tolerance, 8d - tolerance);
        Assert.All(rounded.Vertices, vertex => Assert.True(inside.Contains(vertex.SurfacePoint())));
        Assert.All(source.Edges, static edge => Assert.True(edge.IsCrease));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReflectionKeepsTheControlNetHalfFacingThePlaneNormal(int direction) {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-1, 0, 0, 2, 1, 1), 3, 1, 1);
        using SubD source = SubD.CreateFromMesh(mesh);
        SubDEdit.Symmetric reflection = new(new SubDSymmetry { Mirror = Some(new Plane(Point3d.Origin, direction * Vector3d.XAxis)) });
        using SubD reflected = await RhinoHost.RunAsync(RhinoHost.Bound(reflection.Run(ModelGrid.Model, source)));
        int reach = direction > 0 ? 2 : 1;
        Point3d[] expected = [.. from x in Enumerable.Range(-reach, 2 * reach + 1)
                              from y in Enumerable.Range(0, 2)
                              from z in Enumerable.Range(0, 2)
                              select new Point3d(x, y, z)];
        Point3d[] actual = [.. reflected.Vertices.Select(static vertex => vertex.ControlNetPoint)];
        Assert.Equal(expected.Length, actual.Length);
        Assert.All(expected, point => Assert.Contains(actual, found => point.DistanceTo(found) <= ModelGrid.Model.Absolute));
    }
#endif
}
