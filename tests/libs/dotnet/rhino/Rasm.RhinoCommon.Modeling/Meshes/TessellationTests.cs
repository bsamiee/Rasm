using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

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
