using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshPatchTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnOpenRingIsIndexedWithinItsOwnSetOfOutlinesOrHoles(bool hole) {
        using PolylineCurve outline = new([new Point3d(0, 0, 0), new Point3d(6, 0, 0), new Point3d(6, 4, 0), new Point3d(0, 4, 0), new Point3d(0, 0, 0)]);
        using PolylineCurve closed = new([new Point3d(1, 1, 0), new Point3d(2, 1, 0), new Point3d(2, 2, 0), new Point3d(1, 1, 0)]);
        using PolylineCurve open = new([new Point3d(3, 1, 0), new Point3d(4, 1, 0), new Point3d(4, 2, 0)]);
        MeshPatch.Filled patch = new() { Holes = hole ? [closed, open] : [] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, hole ? [outline] : [outline, open]), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
    }
}

public sealed class MeshManifoldTests {
    [Fact]
    public Task OnlyACoherentlyWoundTetrahedronHasASolidOrientation()
        => Gen.OneOf(0, 1, 4).Select(Gen.Int[2, 8], Gen.Int[2, 8], Gen.Int[2, 8])
            .SampleAsync(static async (reversed, width, depth, height) => {
                using Mesh tetrahedron = new();
                tetrahedron.Vertices.AddVertices([Point3d.Origin, new(width, 0, 0), new(0, depth, 0), new(0, 0, height)]);
                MeshFace[] faces = [new(0, 2, 1), new(0, 1, 3), new(1, 2, 3), new(2, 0, 3)];
                tetrahedron.Faces.AddFaces(faces.Select((face, index) => index < reversed ? new MeshFace(face.A, face.C, face.B) : face));
                MeshManifold expected = reversed switch {
                    0 => new MeshManifold.Solid(Outward: true),
                    4 => new MeshManifold.Solid(Outward: false),
                    _ => new MeshManifold.Closed(),
                };
                Assert.Equal(expected, await RhinoHost.RunAsync(MeshManifold.Of(tetrahedron)));
            }, iter: 24);
}
