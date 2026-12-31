using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometrySplitTests {

    // --- [EXTRACTION]

    [Fact]
    public async Task RepeatedFacesDoNotRenumberAnInvalidExtractionPick() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new GeometrySplit.ExtractFaces([0, 0, 1]).Run<Mesh>(ModelGrid.Model, sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task TakingTheExtractedMeshReleasesOnlyTheRemainder() {
        using Mesh grid = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 6), new Interval(0, 4), 3, 1);
        SplitShapes<Mesh> pieces = await RhinoHost.RunAsync(new GeometrySplit.ExtractFaces([1, 1]).Run<Mesh>(ModelGrid.Model, grid));
        Mesh remainder = Assert.Single(pieces.CutAway);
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
        GeometrySplit.BySelf cut = new() { Cutting = new MeshCutting { SplitAtCoplanar = coplanar, CreateNgons = ngons } };
        _ = await Expect.FailReasonAsync(cut.Run<Mesh>(ModelGrid.Model, sheet), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AConnectedMeshDoesNotBecomeItsOwnDisjointPartition() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 2, 1);
        using SplitShapes<Mesh> pieces = await RhinoHost.RunAsync(GeometrySplit.Disjoint.Run<Mesh>(ModelGrid.Model, sheet));
        Assert.Empty(pieces.Values);
        Assert.Equal(2, sheet.Faces.Count);
    }
}
