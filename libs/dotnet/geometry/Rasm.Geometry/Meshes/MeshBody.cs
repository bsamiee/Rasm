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
    private sealed record Corner(int Triangle, Vector3 Position, Vector3 Normal, Vector2 Coordinate) {
        internal Corner Toward(Corner other, float share)
            => new(Triangle, Vector3.Lerp(Position, other.Position, share), Vector3.Lerp(Normal, other.Normal, share), Vector2.Lerp(Coordinate, other.Coordinate, share));
    }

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

    [Description("The part behind a plane, which is stated in the coordinates of the positions. It is open where the plane cuts it, the mesh itself where the plane passes it by, and none where all of it lies in front")]
    public Option<MeshBody> Behind(Plane plane) {
        float[] heights = [.. MemoryMarshal.ToEnumerable(Positions).Select(point => Plane.DotCoordinate(plane, point))];
        return (heights.Any(static height => height <= 0f), heights.Any(static height => height > 0f)) switch {
            (false, _) => None,
            (true, false) => this,
            (true, true) => Cut(heights),
        };
    }

    private Option<MeshBody> Cut(float[] heights) {
        (ReadOnlyMemory<Vector3> positions, ReadOnlyMemory<uint> triangles) = (Positions, Triangles);
        (ReadOnlyMemory<Vector3> normals, ReadOnlyMemory<Vector2> coordinates) = (Normals.Corners, Coordinates.Corners);
        Corner[] kept = [.. Enumerable.Range(0, triangles.Length / 3).SelectMany(triangle => {
            Corner[] outline = [.. Enumerable.Range(0, 3).SelectMany(at => Side((3 * triangle) + at, (3 * triangle) + ((at + 1) % 3)))];
            return Enumerable.Range(1, int.Max(outline.Length - 2, 0)).SelectMany(at => new[] { outline[0], outline[at], outline[at + 1] });
        })];
        return kept.Length is 0 ? None : this with {
            Positions = kept.Select(static corner => corner.Position).ToArray(),
            Triangles = Enumerable.Range(0, kept.Length).Select(static at => (uint)at).ToArray(),
            Normals = normals.IsEmpty ? default : new(kept.Select(static corner => corner.Normal).ToArray()),
            Coordinates = coordinates.IsEmpty ? default : new(kept.Select(static corner => corner.Coordinate).ToArray()),
            Slots = Named(Slots),
            Parts = Named(Parts),
        };

        Corner[] Side(int from, int to) {
            (float here, float next) = (heights[triangles.Span[from]], heights[triangles.Span[to]]);
            Corner corner = At(from);
            return (here <= 0f, next <= 0f) switch {
                (true, true) => [corner],
                (false, false) => [],
                (true, false) => [corner, corner.Toward(At(to), here / (here - next))],
                (false, true) => [corner.Toward(At(to), here / (here - next))],
            };
        }

        Corner At(int corner) => new(corner / 3, positions.Span[(int)triangles.Span[corner]], normals.IsEmpty ? default : normals.Span[corner], coordinates.IsEmpty ? default : coordinates.Span[corner]);

        ReadOnlyMemory<uint> Named(ReadOnlyMemory<uint> names) => names.IsEmpty ? default : kept.Where(static (_, at) => at % 3 is 0).Select(corner => names.Span[corner.Triangle]).ToArray();
    }

    [Description("The same mesh with its frame worked into its positions, its normals and the order of its corners")]
    public MeshBody Framed() {
        Matrix4x4 frame = Frame;
        Matrix4x4 turned = Matrix4x4.Invert(frame, out Matrix4x4 back) ? Matrix4x4.Transpose(back) : frame;
        ReadOnlyMemory<uint> triangles = Mirrored(Triangles);
        return frame.IsIdentity ? this : this with {
            Frame = Matrix4x4.Identity,
            Positions = MemoryMarshal.ToEnumerable(Positions).Select(at => Vector3.Transform(at, frame)).ToArray(),
            Triangles = triangles,
            Normals = new(MemoryMarshal.ToEnumerable(Normals.Values).Select(normal => Vector3.Normalize(Vector3.TransformNormal(normal, turned))).ToArray(), Mirrored(Normals.Indices)),
            Coordinates = Coordinates with { Indices = Mirrored(Coordinates.Indices) },
        };

        ReadOnlyMemory<uint> Mirrored(ReadOnlyMemory<uint> corners)
            => frame.GetDeterminant() >= 0f ? corners : Enumerable.Range(0, Triangles.Length).Chunk(3).SelectMany(static corner => new[] { corner[0], corner[2], corner[1] })
                .Select(corner => corners.IsEmpty ? (uint)corner : corners.Span[corner]).ToArray();
    }

    [Description("Direction of rising u at each vertex of a mesh by vertex, with the side rising v lies on as its sign")]
    public ReadOnlyMemory<Vector4> Tangents() {
        (Vector3 Across, Vector3 Up)[] sums = new (Vector3 Across, Vector3 Up)[Positions.Length];
        (ReadOnlyMemory<Vector3> positions, ReadOnlyMemory<Vector2> coordinates) = (Positions, Coordinates.Values);
        foreach (uint[] corners in MemoryMarshal.ToEnumerable(Triangles).Chunk(3)) {
            (int start, int next, int last) = ((int)corners[0], (int)corners[1], (int)corners[2]);
            (Vector3 first, Vector3 second) = (positions.Span[next] - positions.Span[start], positions.Span[last] - positions.Span[start]);
            (Vector2 near, Vector2 far) = (coordinates.Span[next] - coordinates.Span[start], coordinates.Span[last] - coordinates.Span[start]);
            float turn = float.Sign((near.X * far.Y) - (far.X * near.Y));
            foreach (uint corner in corners)
                sums[corner] = (sums[corner].Across + (turn * ((first * far.Y) - (second * near.Y))), sums[corner].Up + (turn * ((second * near.X) - (first * far.X))));
        }

        return sums.Zip(MemoryMarshal.ToEnumerable(Normals.Values), static (sum, normal) => {
            Vector3 across = sum.Across - (normal * Vector3.Dot(normal, sum.Across));
            Vector3 tangent = Vector3.Normalize(across.LengthSquared() > 0f ? across : Vector3.Cross(normal, float.Abs(normal.X) < 0.9f ? Vector3.UnitX : Vector3.UnitY));
            return new Vector4(tangent, Vector3.Dot(Vector3.Cross(normal, tangent), sum.Up) < 0f ? -1f : 1f);
        }).ToArray();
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
