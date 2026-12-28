using System.Buffers;
using System.Numerics;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public partial struct mesh_frame {
    public static mesh_frame Of(Matrix4x4 frame) => new() {
        x = new(frame.M11, frame.M12, frame.M13), y = new(frame.M21, frame.M22, frame.M23), z = new(frame.M31, frame.M32, frame.M33), origin = frame.Translation,
    };
}

public sealed unsafe class PinnedMesh : IDisposable {
    private readonly MemoryHandle[] _pins;

    public MeshBody Mesh { get; }

    public mesh_body Body { get; }

    internal PinnedMesh(MeshBody mesh) {
        Mesh = mesh;
        _pins = [
            mesh.Positions.Pin(), mesh.Triangles.Pin(), mesh.Normals.Corners.Pin(), mesh.Coordinates.Corners.Pin(), mesh.Slots.Pin(), mesh.Parts.Pin(),
            new ReadOnlyMemory<mesh_frame>([mesh_frame.Of(mesh.Frame)]).Pin(),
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
