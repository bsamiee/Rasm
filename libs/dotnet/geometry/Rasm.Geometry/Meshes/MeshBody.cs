using System.Buffers;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct CornerValues<T>(ReadOnlyMemory<T> Values, ReadOnlyMemory<uint> Indices = default) where T : unmanaged {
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
    public CornerValues<Vector3> Normals { get; init; }
    public CornerValues<Vector2> Coordinates { get; init; }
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

[Description("A mesh held in place as the record native code reads, for as long as this lives")]
public sealed unsafe class PinnedMesh : IDisposable {
    private readonly MemoryHandle[] _pins;

    public MeshBody Mesh { get; }

    public mesh_body Body { get; }

    internal PinnedMesh(MeshBody mesh) {
        Mesh = mesh;
        _pins = [
            mesh.Positions.Pin(), mesh.Triangles.Pin(), mesh.Normals.Corners.Pin(), mesh.Coordinates.Corners.Pin(), mesh.Slots.Pin(), mesh.Parts.Pin(),
            new ReadOnlyMemory<mesh_frame>([FrameOf(mesh.Frame)]).Pin(),
        ];
        Body = new() {
            positions = (Vector3*)_pins[0].Pointer,
            vertex_count = (nuint)mesh.Positions.Length,
            triangles = (uint*)_pins[1].Pointer,
            triangle_count = (nuint)(mesh.Triangles.Length / 3),
            normals = mesh.Normals.Values.IsEmpty ? null : (Vector3*)_pins[2].Pointer,
            coordinates = mesh.Coordinates.Values.IsEmpty ? null : (Vector2*)_pins[3].Pointer,
            slots = mesh.Slots.IsEmpty ? null : (uint*)_pins[4].Pointer,
            parts = mesh.Parts.IsEmpty ? null : (uint*)_pins[5].Pointer,
            frame = (mesh_frame*)_pins[6].Pointer,
        };
    }

    public static mesh_frame FrameOf(Matrix4x4 frame) => new() {
        x = new(frame.M11, frame.M12, frame.M13), y = new(frame.M21, frame.M22, frame.M23), z = new(frame.M31, frame.M32, frame.M33), origin = frame.Translation,
    };

    public void Dispose() {
        foreach (ref MemoryHandle pin in _pins.AsSpan()) pin.Dispose();
    }
}
