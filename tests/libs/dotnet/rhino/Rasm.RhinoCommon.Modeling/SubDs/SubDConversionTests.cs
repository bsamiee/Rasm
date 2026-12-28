#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LimitPatchesTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task EachLimitPatchKeepsThePersistentIdOfTheFaceInItsPlane() {
        using Mesh mesh = new();
        mesh.Vertices.AddVertices(new BoundingBox(0, 0, 0, 5, 3, 8).GetCorners());
        mesh.Faces.AddFace(3, 2, 1, 0);
        mesh.Faces.AddFace(4, 5, 6, 7);
        using SubD caps = SubD.CreateFromMesh(mesh);
        Assert.NotNull(caps);
        using LimitShapes patches = await RhinoHost.RunAsync(RhinoHost.Bound(new LimitPatches(SubD.NurbsSurfaceType.Large).Run(ModelGrid.Model, caps)));
        Assert.Equal(caps.Faces.Select(static face => face.Id).Order(), patches.Patches.Select(static patch => patch.Face.Component).Order());
        Assert.All(patches.Patches, patch => {
            BoundingBox bounds = patch.Surface.GetBoundingBox(accurate: true);
            double elevation = caps.Faces.Find(patch.Face.Component).ControlNetCenterPoint.Z;
            Assert.Equal(elevation, bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(elevation, bounds.Max.Z, ModelGrid.Model.Absolute);
        });
    }
}
#endif
