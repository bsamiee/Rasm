using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshManifoldTests {
    [Fact]
    public Task OnlyACoherentlyWoundTetrahedronHasASolidOrientation()
        => Gen.OneOf(0, 1, 4).Select(Gen.Int[2, 8], Gen.Int[2, 8], Gen.Int[2, 8])
            .SampleAsync(static async (reversed, width, depth, height) => {
                using Mesh tetrahedron = new();
                tetrahedron.Vertices.AddVertices(new Point3d[] { Point3d.Origin, new(width, 0, 0), new(0, depth, 0), new(0, 0, height) });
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
