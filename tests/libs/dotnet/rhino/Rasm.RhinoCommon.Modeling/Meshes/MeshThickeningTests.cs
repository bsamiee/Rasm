using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshThickeningTests {
    [Fact]
    public async Task AnObliqueOffsetEnclosesItsNormalHeightFacesOutAndNamesItsWalls() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshThickening.Offset offset = new(5d) { Direction = Some(new Vector3d(0, 0.6, 0.8)), Solid = true };
        using WalledMeshes result = await RhinoHost.RunAsync(offset.Run(ModelGrid.Model, sheet));
        Mesh prism = Assert.Single(result.Values);
        Assert.Equal(new MeshManifold.Solid(Outward: true), await RhinoHost.RunAsync(MeshManifold.Of(prism)));
        Assert.Equal(48d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(4, 6, 4), prism.GetBoundingBox(accurate: true).Max, ModelGrid.Model.Absolute);
        Assert.Equal(4, result.Walls.Count);
        Assert.Distinct(result.Walls);
        Assert.All(result.Walls, wall => Assert.Equal(2d, prism.Faces.GetFaceCenter(wall).Z, ModelGrid.Model.Absolute));
    }
}
