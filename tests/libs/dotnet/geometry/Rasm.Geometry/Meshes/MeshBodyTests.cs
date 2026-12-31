using System.Collections.Generic;
using System.Numerics;
using Rasm.Geometry.Meshes;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshBodyTests {
    private static readonly MeshBody s_mirrored = new(new[] { Vector3.Zero, Vector3.UnitX, Vector3.UnitY, -Vector3.UnitX }, new uint[] { 0, 1, 2, 0, 2, 3 }) {
        Normals = new(Enumerable.Repeat(Vector3.UnitZ, 6).ToArray()), Coordinates = new(new[] { Vector2.UnitY, Vector2.Zero, Vector2.UnitX }, new uint[] { 1, 2, 0, 1, 0, 2 }),
        Slots = new([7, 9]), Parts = new([3, 5]),
    };

    private static IEnumerable<T> Cornered<T>(MeshBody mesh, ReadOnlyMemory<T> values) => mesh.Triangles.ToArray().Select(vertex => values.Span[(int)vertex]);

    // --- [TANGENTS]

    [Fact]
    public void FacesWithMirroredCoordinatesTakeTangentsOfTheirOwnAcrossTheSeam() {
        (MeshBody mesh, ReadOnlyMemory<Vector4> tangents) = s_mirrored.Tangents().ThrowIfFail();

        Assert.Equal((6, 6, 6), (mesh.Positions.Length, mesh.Normals.Values.Length, tangents.Length));
        Assert.Equal<Vector3>([Vector3.Zero, Vector3.UnitX, Vector3.UnitY, Vector3.Zero, Vector3.UnitY, -Vector3.UnitX], Cornered(mesh, mesh.Positions));
        Assert.Equal<Vector3>(Enumerable.Repeat(Vector3.UnitZ, 6), Cornered(mesh, mesh.Normals.Values));
        Assert.Equal<Vector2>([Vector2.Zero, Vector2.UnitX, Vector2.UnitY, Vector2.Zero, Vector2.UnitY, Vector2.UnitX], Cornered(mesh, mesh.Coordinates.Values));
        Assert.Equal<Vector4>([.. Enumerable.Repeat(new Vector4(1f, 0f, 0f, 1f), 3), .. Enumerable.Repeat(new Vector4(-1f, 0f, 0f, -1f), 3)], Cornered(mesh, tangents));
        Assert.Equal<uint>([7, 9], mesh.Slots.ToArray());
        Assert.Equal<uint>([3, 5], mesh.Parts.ToArray());
    }

    [Fact]
    public void ATangentStaysAcrossANormalThatRunsAlongItsGradient() {
        Vector3 normal = Vector3.Normalize(new(1f, 1f, 0f));
        MeshBody face = new(new[] { Vector3.Zero, new(1f, 1f, 0f), Vector3.UnitZ }, new uint[] { 0, 1, 2 }) {
            Normals = new(new[] { new Vector3(1f, 1f, 0f) }, new uint[] { 0, 0, 0 }), Coordinates = new(new[] { Vector2.Zero, Vector2.UnitX, Vector2.UnitY }),
        };

        Assert.All(face.Tangents().ThrowIfFail().Tangents.ToArray(), tangent => Expect.Close([1f, 0f], [tangent.AsVector3().Length(), Vector3.Dot(tangent.AsVector3(), normal)], 1e-6f));
    }

    [Fact]
    public void TangentsNeedCoordinatesWithinTheirList() {
        _ = Expect.FailedReason((s_mirrored with { Coordinates = default }).Tangents(), MeshReason.Missing);
        _ = Expect.FailedReason((s_mirrored with { Coordinates = s_mirrored.Coordinates with { Indices = new([1, 2, 0, 1, 0, 3]) } }).Tangents(), GeometryReason.OutOfRange);
    }

    // --- [FRAMES]

    [Fact]
    public void AMirroringFrameTurnsFacesAndNormalsOutwardAgain() {
        MeshBody framed = (s_mirrored with { Frame = Matrix4x4.CreateScale(-2f, 1f, 1f), Normals = new(new[] { new Vector3(1e-30f, 0f, 0f) }, new uint[6]) }).Framed().ThrowIfFail();

        Assert.Equal<uint>([0, 2, 1, 0, 3, 2], framed.Triangles.ToArray());
        Assert.Equal<Vector3>([Vector3.Zero, new(-2f, 0f, 0f), Vector3.UnitY, new(2f, 0f, 0f)], framed.Positions.ToArray());
        Assert.Equal((-Vector3.UnitX, Matrix4x4.Identity), (Assert.Single(framed.Normals.Values.ToArray()), framed.Frame));
    }

    [Fact]
    public void AFlatFrameAndANormalWithoutADirectionAreRefused() {
        _ = Expect.FailedReason((s_mirrored with { Frame = Matrix4x4.CreateScale(1f, 1f, 0f) }).Framed(), GeometryReason.Singular);
        _ = Expect.FailedReason((s_mirrored with { Normals = new(new Vector3[6]) }).Framed(), GeometryReason.Degenerate);
    }
}
