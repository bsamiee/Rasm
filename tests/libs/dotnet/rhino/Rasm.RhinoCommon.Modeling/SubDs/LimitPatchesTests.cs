#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using CsCheck;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LimitPatchesTests {
#if !WINDOWS
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task EachLimitPatchKeepsThePersistentIdOfTheFaceInItsPlane()
        => Gen.Int[2, 16].SampleAsync(static async height => {
            using Mesh mesh = new();
            mesh.Vertices.AddVertices(new BoundingBox(0, 0, 0, 5, 3, height).GetCorners());
            mesh.Faces.AddFace(3, 2, 1, 0);
            mesh.Faces.AddFace(4, 5, 6, 7);
            using SubD caps = SubD.CreateFromMesh(mesh);
            Assert.NotNull(caps);
            LimitPatches conversion = new(SubD.NurbsSurfaceType.Large);
            using LimitShapes patches = await RhinoHost.RunAsync(RhinoHost.Bound(conversion.Run(ModelGrid.Model, caps)));
            Assert.Equal(caps.Faces.Select(static face => face.Id).Order(), patches.At.Select(static address => address.Face).Order());
            Assert.Equal(patches.At.Count, patches.Values.Count);
            Assert.All(patches.Values, (patch, index) => {
                uint owner = patches.At[index].Face;
                double elevation = caps.Faces.Find(owner).ControlNetCenterPoint.Z;
                BoundingBox bounds = patch.GetBoundingBox(accurate: true);
                Assert.Equal(elevation, bounds.Min.Z, ModelGrid.Model.Absolute);
                Assert.Equal(elevation, bounds.Max.Z, ModelGrid.Model.Absolute);
            });
        }, iter: 12, threads: 1);
#endif
}
