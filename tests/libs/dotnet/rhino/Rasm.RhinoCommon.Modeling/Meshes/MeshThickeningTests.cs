using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshThickeningTests {
    [Fact]
    public async Task AnObliqueOffsetUsesOnlyTheNormalComponentForVolume() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshThickening.Offset offset = new(5d) { Direction = Some(new Vector3d(0, 0.6, 0.8)), Solid = true };
        using WalledMeshes result = await RhinoHost.RunAsync(offset.Run(ModelGrid.Model, sheet));
        Mesh prism = Assert.Single(result.Values);
        Assert.True(prism.IsClosed);
        Assert.Equal(1, prism.SolidOrientation());
        Assert.Equal(48d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(4, 6, 4), prism.GetBoundingBox(accurate: true).Max, ModelGrid.Model.Absolute);
        Assert.Equal(4, result.Walls.Count);
        Assert.Distinct(result.Walls);
        Assert.All(result.Walls, wall => Assert.Equal(2d, prism.Faces.GetFaceCenter(wall).Z, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task ExtrudingOneQuadMovesItsFaceAndReportsTheNewSideWalls() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        using WalledMeshes walled = await RhinoHost.RunAsync(new MeshThickening.Extruded([new(ComponentIndexType.MeshFace, 0)], Transform.Translation(0, 0, 5)) {
            KeepOriginalFaces = true,
            FaceDirection = MeshExtruderFaceDirectionMode.OrientClosedFrontOut,
        }.Run(ModelGrid.Model, sheet));
        Mesh prism = Assert.Single(walled.Values);
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsClosed);
        Assert.Equal(60d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        Assert.Equal(4, walled.Walls.Count);
        Assert.Distinct(walled.Walls);
        Assert.All(walled.Walls, wall => Assert.Equal(2.5d, prism.Faces.GetFaceCenter(wall).Z, ModelGrid.Model.Absolute));
        Assert.Contains(walled.Moved, component => component.ComponentIndexType is ComponentIndexType.MeshFace
            && Math.Abs(prism.Faces.GetFaceCenter(component.Index).Z - 5d) <= ModelGrid.Model.Absolute);
        Assert.Equal(0d, sheet.GetBoundingBox(accurate: true).Max.Z);
    }
}
