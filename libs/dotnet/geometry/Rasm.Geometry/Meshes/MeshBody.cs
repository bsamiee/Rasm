using System.Numerics;
using System.Runtime.InteropServices;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MeshAttribute<T>(ReadOnlyMemory<T> Values, ReadOnlyMemory<uint> Indices = default) where T : unmanaged {
    public ReadOnlyMemory<T> Corners {
        get {
            ReadOnlyMemory<T> values = Values;
            return values.IsEmpty || Indices.IsEmpty ? values : MemoryMarshal.ToEnumerable(Indices).Select(index => values.Span[(int)index]).ToArray();
        }
    }

    internal bool Follows(MeshBody body) => Values.IsEmpty || (Values.Length == body.Positions.Length && Indices.Span.SequenceEqual(body.Triangles.Span));

    internal Fin<Unit> Validated(int corners, string name) {
        (ReadOnlyMemory<uint> indices, int values) = (Indices, Values.Length);
        return values is 0 ? unit
            : Fault.Unless((indices.IsEmpty ? values : indices.Length) == corners, GeometryReason.Count, (name, values, indices.Length))
                .Bind(_ => MeshBody.Within(indices, values, name));
    }
}

public sealed record MeshBody(ReadOnlyMemory<Vector3> Positions, ReadOnlyMemory<uint> Triangles) {
    public (double X, double Y, double Z) Origin { get; init; }
    public Matrix4x4 Frame { get; init; } = Matrix4x4.Identity;
    public MeshAttribute<Vector3> Normals { get; init; }
    public MeshAttribute<Vector2> Coordinates { get; init; }
    public ReadOnlyMemory<uint> Slots { get; init; }
    public ReadOnlyMemory<uint> Parts { get; init; }

    // --- [RULES]

    public Fin<MeshBody> Validated()
        => (Fault.Unless(Triangles.Length % 3 is 0, GeometryReason.Count, (nameof(Triangles), Triangles.Length)),
            Within(Triangles, Positions.Length, nameof(Triangles)),
            Normals.Validated(Triangles.Length, nameof(Normals)),
            Coordinates.Validated(Triangles.Length, nameof(Coordinates)),
            Fault.Unless(Slots.IsEmpty || Slots.Length == Triangles.Length / 3, GeometryReason.Count, (nameof(Slots), Slots.Length)),
            Fault.Unless(Parts.IsEmpty || Parts.Length == Triangles.Length / 3, GeometryReason.Count, (nameof(Parts), Parts.Length)))
            .Apply((_, _, _, _, _, _) => this).As();

    internal static Fin<Unit> Within(ReadOnlyMemory<uint> indices, int count, string name)
        => Fault.Unless(indices.IsEmpty || (count > 0 && !indices.Span.ContainsAnyExceptInRange(0u, (uint)count - 1u)), GeometryReason.OutOfRange, (name, count));

    // --- [FORMS]

    public Fin<MeshBody> ByVertex() => Validated().Map(static body => body.Normals.Follows(body) && body.Coordinates.Follows(body) ? body : body.Split());

    private MeshBody Split() {
        (ReadOnlyMemory<Vector3> positions, ReadOnlyMemory<uint> triangles) = (Positions, Triangles);
        (ReadOnlyMemory<Vector3> normals, ReadOnlyMemory<Vector2> coordinates) = (Normals.Corners, Coordinates.Corners);
        (uint Position, Vector3 Normal, Vector2 Coordinate)[] corners = [.. Enumerable.Range(0, triangles.Length).Select(corner => (triangles.Span[corner],
            normals.IsEmpty ? default : normals.Span[corner], coordinates.IsEmpty ? default : coordinates.Span[corner]))];
        (uint Position, Vector3 Normal, Vector2 Coordinate)[] vertices = [.. corners.Distinct()];
        FrozenDictionary<(uint Position, Vector3 Normal, Vector2 Coordinate), uint> numbers = vertices.Index().ToFrozenDictionary(static row => row.Item, static row => (uint)row.Index);
        uint[] indices = [.. corners.Select(corner => numbers[corner])];
        return this with {
            Positions = vertices.Select(vertex => positions.Span[(int)vertex.Position]).ToArray(),
            Triangles = indices,
            Normals = normals.IsEmpty ? default : new(vertices.Select(static vertex => vertex.Normal).ToArray(), indices),
            Coordinates = coordinates.IsEmpty ? default : new(vertices.Select(static vertex => vertex.Coordinate).ToArray(), indices),
        };
    }

    public Fin<PinnedMesh> Pin() => Validated().Map(static body => new PinnedMesh(body));
}
