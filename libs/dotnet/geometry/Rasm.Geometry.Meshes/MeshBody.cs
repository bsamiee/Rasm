using System.Buffers;
using System.Numerics;
using System.Runtime.InteropServices;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MeshAttribute<T>(ReadOnlyMemory<T> Values, ReadOnlyMemory<uint> Indices = default) where T : unmanaged {
    internal bool Fits(int rows)
        => Values.IsEmpty || (Indices.IsEmpty ? Values.Length == rows : Indices.Length == rows && !Indices.Span.ContainsAnyExceptInRange(0u, (uint)Values.Length - 1u));

    internal ReadOnlyMemory<T> Rows() {
        ReadOnlyMemory<T> values = Values;
        return values.IsEmpty || Indices.IsEmpty ? values : MemoryMarshal.ToEnumerable(Indices).Select(index => values.Span[(int)index]).ToArray();
    }
}

public sealed record MeshBody(ReadOnlyMemory<Vector3> Positions, ReadOnlyMemory<uint> Triangles) {
    public (double X, double Y, double Z) Origin { get; init; }
    public Matrix4x4 Frame { get; init; } = Matrix4x4.Identity;
    public MeshAttribute<Vector3> Normals { get; init; }
    public MeshAttribute<Vector2> Coordinates { get; init; }
    public ReadOnlyMemory<uint> Slots { get; init; }
    public ReadOnlyMemory<uint> Parts { get; init; }

    public Fin<PinnedMesh> Pin()
        => Fault.Unless(Triangles.Length % 3 is 0
                && (Triangles.IsEmpty || !Positions.IsEmpty && !Triangles.Span.ContainsAnyExceptInRange(0u, (uint)Positions.Length - 1u))
                && Normals.Fits(Triangles.Length) && Coordinates.Fits(Triangles.Length)
                && Slots.Length is var slots && (slots is 0 || slots == Triangles.Length / 3) && Parts.Length is var parts && (parts is 0 || parts == Triangles.Length / 3),
            MeshReason.Invalid, (Positions.Length, Triangles.Length, Normals.Values.Length, Coordinates.Values.Length, Slots.Length, Parts.Length)).Map(_ => new PinnedMesh(this));
}

public sealed unsafe class PinnedMesh : IDisposable {
    private readonly MemoryHandle[] _pins;

    public MeshBody Mesh { get; }

    public mesh_body Body { get; }

    internal PinnedMesh(MeshBody mesh) {
        Mesh = mesh;
        _pins = [
            mesh.Positions.Pin(), mesh.Triangles.Pin(), mesh.Normals.Rows().Pin(), mesh.Coordinates.Rows().Pin(), mesh.Slots.Pin(), mesh.Parts.Pin(),
            new ReadOnlyMemory<mesh_frame>([mesh.Frame.ToMeshFrame(mesh.Frame.Translation)]).Pin(),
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

    public void Dispose() {
        foreach (ref MemoryHandle pin in _pins.AsSpan()) pin.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MeshFrames {
    extension(Matrix4x4 frame) {
        internal mesh_frame ToMeshFrame(Vector3 origin) => new() {
            x = new(frame.M11, frame.M12, frame.M13), y = new(frame.M21, frame.M22, frame.M23), z = new(frame.M31, frame.M32, frame.M33), origin = origin,
        };
    }
}
