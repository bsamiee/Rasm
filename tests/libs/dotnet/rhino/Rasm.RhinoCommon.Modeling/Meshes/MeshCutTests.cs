using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshCutTests {

    // --- [EXTRACTION]

    [Fact]
    public async Task RepeatedFacesDoNotRenumberAnInvalidExtractionPick() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new MeshCut.ExtractFaces([0, 0, 1]).Run(ModelGrid.Model, sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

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

    // --- [PARTITIONS]

    [Theory]
    [InlineData((HostSetting)int.MaxValue, HostSetting.Kept)]
    [InlineData(HostSetting.Kept, (HostSetting)int.MaxValue)]
    public async Task UnknownSplitSettingsCannotSilentlyDisableAnOption(HostSetting coplanar, HostSetting ngons) {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshCut.BySelf cut = new() { Cutting = new MeshCutting { SplitAtCoplanar = coplanar, CreateNgons = ngons } };
        _ = await Expect.FailReasonAsync(cut.Run(ModelGrid.Model, sheet), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AConnectedMeshDoesNotBecomeItsOwnDisjointPartition() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 2, 1);
        using MeshPieces pieces = await RhinoHost.RunAsync(new MeshCut.Disjoint().Run(ModelGrid.Model, sheet));
        Assert.Empty(pieces.Values);
        Assert.Equal(2, sheet.Faces.Count);
    }

    // --- [THICKENING]

    [Fact]
    public async Task AnObliqueOffsetUsesOnlyTheNormalComponentForVolume() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshThickening.Offset offset = new(5d) { Direction = Some(new Vector3d(0, 0.6, 0.8)), Solid = true };
        using WalledMeshes result = await RhinoHost.RunAsync(offset.Run(ModelGrid.Model, sheet));
        Mesh prism = Assert.Single(result.Values);
        Assert.True(prism.IsClosed);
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
