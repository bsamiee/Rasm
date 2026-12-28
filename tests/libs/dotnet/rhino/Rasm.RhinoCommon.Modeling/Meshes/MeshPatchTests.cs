using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshManifoldTests {
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(4)]
    public async Task OnlyACoherentlyWoundTetrahedronHasASolidOrientation(int reversed) {
        using Mesh tetrahedron = new();
        tetrahedron.Vertices.AddVertices([Point3d.Origin, new Point3d(2, 0, 0), new Point3d(0, 3, 0), new Point3d(0, 0, 5)]);
        MeshFace[] faces = [new(0, 2, 1), new(0, 1, 3), new(1, 2, 3), new(2, 0, 3)];
        tetrahedron.Faces.AddFaces(faces.Select((face, index) => index < reversed ? new MeshFace(face.A, face.C, face.B) : face));
        MeshManifold expected = reversed switch {
            0 => new MeshManifold.Solid(Outward: true),
            4 => new MeshManifold.Solid(Outward: false),
            _ => new MeshManifold.Closed(),
        };
        Assert.Equal(expected, await RhinoHost.RunAsync(MeshManifold.Of(tetrahedron)));
    }
}
