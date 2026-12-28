using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemeshTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task QuadRemeshOfTwoDisconnectedBlocksRetainsBothPlanarRegions() {
        using Mesh first = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        using Mesh second = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(10, 13), new Interval(0, 2), 1, 1);
        using Shapes<Mesh> made = await RhinoHost.RunAsync(new Remesh.Quads(new QuadRemeshParameters { TargetEdgeLength = 0.5d, DetectHardEdges = true })
            .Run(ModelGrid.Model, [first, second]));
        Mesh remeshed = Assert.Single(made.Values);
        Assert.Equal(Seq(0, 1), Assert.Single(made.Sources));
        Assert.True(remeshed.IsValidWithLog(out string log), log);
        Assert.True(remeshed.Faces.Count > first.Faces.Count + second.Faces.Count);
        Assert.Equal(remeshed.Faces.Count, remeshed.Faces.QuadCount);
        Assert.Equal(2, remeshed.TopologyVertices.Count - remeshed.TopologyEdges.Count + remeshed.Faces.Count);
        using AreaMassProperties? area = AreaMassProperties.Compute(remeshed);
        Assert.Equal(18d, Assert.IsType<AreaMassProperties>(area).Area, 0.125d * (14d + 10d));
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Min.X, -0.5d, 0.5d);
        Assert.InRange(remeshed.GetBoundingBox(accurate: true).Max.X, 12.5d, 13.5d);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Min.Z);
        Assert.Equal(0d, remeshed.GetBoundingBox(accurate: true).Max.Z);
    }
}
