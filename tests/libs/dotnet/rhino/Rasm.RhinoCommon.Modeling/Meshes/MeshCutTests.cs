using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshCutTests {
    [Fact]
    public async Task TakingTheExtractedMeshReleasesOnlyTheRemainder() {
        using Mesh grid = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 6), new Interval(0, 4), 3, 1);
        MeshPieces pieces = await RhinoHost.RunAsync(new MeshCut.ExtractFaces([1, 1]).Run(ModelGrid.Model, grid));
        Mesh remainder = Assert.Single(pieces.Remaining.ToSeq());
        using Mesh taken = await RhinoHost.RunAsync(pieces.Only);
        Assert.True(remainder.Disposed);
        Assert.Equal(new Point3d(3, 2, 0), taken.Faces.GetFaceCenter(0));
        Assert.Single(taken.Faces);
        Assert.Equal(3, grid.Faces.Count);
    }

    [Fact]
    public async Task AConnectedMeshDoesNotBecomeItsOwnDisjointPartition() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 2, 1);
        using MeshPieces pieces = await RhinoHost.RunAsync(MeshCut.DisjointShells.Run(ModelGrid.Model, sheet));
        Assert.Empty(pieces.Values);
    }
}
