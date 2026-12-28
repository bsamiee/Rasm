using System.Numerics;
using Rasm.Geometry.Meshes;
using Xunit;

namespace Rasm.Geometry.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshBodyTests {
    [Fact]
    public void AFoldWithANormalPerCornerGetsOneIndexForEveryAttributeAndKeepsEachCorner() {
        Vector3[] positions = [Vector3.Zero, Vector3.UnitY, Vector3.UnitX, Vector3.UnitZ];
        uint[] triangles = [0u, 2u, 1u, 0u, 1u, 3u];
        Vector3[] normals = [Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitZ, Vector3.UnitX, Vector3.UnitX, Vector3.UnitX];
        MeshBody fold = new(positions, triangles) { Normals = new(normals), Coordinates = new(new Vector2[4], triangles) };

        MeshBody split = fold.ByVertex().ThrowIfFail();

        Assert.Equal((6, 6, 6), (split.Positions.Length, split.Normals.Values.Length, split.Coordinates.Values.Length));
        Assert.Equal(split.Triangles.ToArray(), split.Normals.Indices.ToArray());
        Assert.Equal(split.Triangles.ToArray(), split.Coordinates.Indices.ToArray());
        Assert.Equal(normals, split.Normals.Corners.ToArray());
        Assert.Equal(triangles.Select(vertex => positions[vertex]), split.Triangles.ToArray().Select(vertex => split.Positions.Span[(int)vertex]));
        Assert.Same(split, split.ByVertex().ThrowIfFail());
    }
}
