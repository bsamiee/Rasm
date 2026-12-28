using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemeshTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task QuadsOverTwoSeparateSheetsStayTwoSheets() {
        using Mesh first = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        using Mesh second = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(10, 13), new Interval(0, 2), 1, 1);
        using Shapes<Mesh> made = await RhinoHost.RunAsync(new Remesh.Quads(new QuadRemeshParameters { TargetEdgeLength = 0.5d, DetectHardEdges = true })
            .Run(ModelGrid.Model, [first, second]));
        Mesh remeshed = Assert.Single(made.Values);
        Assert.Equal(Seq(0, 1), Assert.Single(made.Sources));
        Assert.Equal(2, remeshed.DisjointMeshCount);
        Assert.Equal(remeshed.Faces.Count, remeshed.Faces.QuadCount);
        using AreaMassProperties? area = AreaMassProperties.Compute(remeshed);
        Assert.Equal(18d, Assert.IsType<AreaMassProperties>(area).Area, 0.125d * (14d + 10d));
    }
}

public sealed class TessellationTests {
    [Fact]
    public async Task ASolidMeshedInOnePieceJoinsAThickenedSheet() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 8, 4);
        using Brep quoin = Brep.CreateFromBox(new BoundingBox(7, -1, -1, 9, 5, 3));
        using WalledMeshes wall = await RhinoHost.RunAsync(new MeshThickening.Offset(2d) { Solid = true, Direction = Some(Vector3d.ZAxis) }.Run(ModelGrid.Model, sheet));
        using Mesh block = await RhinoHost.RunAsync(new Tessellation.Meshed { Join = true }.Single(ModelGrid.Model, quoin));
        Assert.True(block.IsClosed);
        using MeshBooleanShapes joined = await RhinoHost.RunAsync(
            new MeshBoolean(SetOperation.Union).Run(ModelGrid.Model, new Operands<Mesh>([Assert.Single(wall.Values), block])));
        Mesh whole = Assert.Single(joined.Values);
        Assert.True(whole.IsClosed);
        Assert.Equal(56d + 48d, Math.Abs(whole.Volume()), 104d * ModelGrid.Model.Absolute);
    }
}
