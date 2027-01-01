using System.Buffers;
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
    private readonly record struct Corner(int Triangle, Vector3 Position, Vector3 Normal, Vector2 Coordinate) {
        internal Corner Toward(Corner other, float share) {
            Vector3 blend = Vector3.Lerp(Normal, other.Normal, share);
            Vector3 normal = blend == Vector3.Zero ? Normal : blend;
            return new(Triangle, Vector3.Lerp(Position, other.Position, share), normal == Vector3.Zero ? normal : Direction(normal), Vector2.Lerp(Coordinate, other.Coordinate, share));
        }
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

    public Fin<MeshBody> ByVertex() => Validated().Map(static body => body.Normals.Follows(body) && body.Coordinates.Follows(body) ? body : body.Split(static _ => 0f));

    private MeshBody Split(Func<int, float> side) {
        (ReadOnlyMemory<Vector3> positions, ReadOnlyMemory<uint> triangles) = (Positions, Triangles);
        (ReadOnlyMemory<Vector3> normals, ReadOnlyMemory<Vector2> coordinates) = (Normals.Corners, Coordinates.Corners);
        (uint Position, Vector3 Normal, Vector2 Coordinate, float Side)[] corners = [.. Enumerable.Range(0, triangles.Length).Select(corner => (triangles.Span[corner],
            normals.IsEmpty ? default : normals.Span[corner], coordinates.IsEmpty ? default : coordinates.Span[corner], side(corner)))];
        (uint Position, Vector3 Normal, Vector2 Coordinate, float Side)[] vertices = [.. corners.Distinct()];
        FrozenDictionary<(uint Position, Vector3 Normal, Vector2 Coordinate, float Side), uint> numbers = vertices.Index().ToFrozenDictionary(static row => row.Item, static row => (uint)row.Index);
        uint[] indices = [.. corners.Select(corner => numbers[corner])];
        return this with {
            Positions = vertices.Select(vertex => positions.Span[(int)vertex.Position]).ToArray(),
            Triangles = indices,
            Normals = normals.IsEmpty ? default : new(vertices.Select(static vertex => vertex.Normal).ToArray(), indices),
            Coordinates = coordinates.IsEmpty ? default : new(vertices.Select(static vertex => vertex.Coordinate).ToArray(), indices),
        };
    }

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
            Corner[] outline = [.. Enumerable.Range(0, 3).SelectMany(at => Side(3 * triangle + at, 3 * triangle + (at + 1) % 3))];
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
            return (here, next) switch {
                ( < 0f, > 0f) => [At(from), At(from).Toward(At(to), (float)(here / ((double)here - next)))],
                ( > 0f, < 0f) => [At(to).Toward(At(from), (float)(next / ((double)next - here)))],
                ( <= 0f, _) => [At(from)],
                _ => [],
            };
        }

        Corner At(int corner) => new(corner / 3, positions.Span[(int)triangles.Span[corner]], normals.IsEmpty ? default : normals.Span[corner], coordinates.IsEmpty ? default : coordinates.Span[corner]);

        ReadOnlyMemory<uint> Named(ReadOnlyMemory<uint> names) => names.IsEmpty ? default : kept.Where(static (_, at) => at % 3 is 0).Select(corner => names.Span[corner.Triangle]).ToArray();
    }

    public Fin<MeshBody> Framed() {
        float scale = Frame.GetDeterminant();
        bool invertible = Matrix4x4.Invert(Frame, out Matrix4x4 back) && float.IsFinite(scale);
        return from solved in Fault.Unless(invertible, GeometryReason.Singular, Frame)
               let positions = Frame.IsIdentity ? Positions : MemoryMarshal.ToEnumerable(Positions).Select(at => Vector3.Transform(at, Frame)).ToArray()
               from points in Fault.Unless(IsFinite(positions.Span), GeometryReason.OutOfRange, nameof(Positions))
               from places in Fault.Unless(IsFinite(Coordinates.Values.Span), GeometryReason.OutOfRange, nameof(Coordinates))
               let turned = Matrix4x4.Transpose(back)
               let normals = MemoryMarshal.ToEnumerable(Normals.Values).Select(normal => Direction(Vector3.TransformNormal(normal, turned))).ToArray()
               from faces in Fault.Unless(IsFinite(normals), GeometryReason.Degenerate, nameof(Normals))
               let triangles = Mirrored(Triangles)
               select this with {
                   Frame = Matrix4x4.Identity,
                   Positions = positions,
                   Triangles = triangles,
                   Normals = normals.Length is 0 ? default : new(normals, Winding(Normals.Indices, triangles)),
                   Coordinates = Coordinates.Values.IsEmpty ? default : Coordinates with { Indices = Winding(Coordinates.Indices, triangles) },
               };

        ReadOnlyMemory<uint> Winding(ReadOnlyMemory<uint> corners, ReadOnlyMemory<uint> triangles) => corners.Equals(Triangles) ? triangles : Mirrored(corners);

        ReadOnlyMemory<uint> Mirrored(ReadOnlyMemory<uint> corners)
            => scale > 0f ? corners : Enumerable.Range(0, Triangles.Length).Select(static at => (at % 3) switch { 1 => at + 1, 2 => at - 1, _ => at })
                .Select(corner => corners.IsEmpty ? (uint)corner : corners.Span[corner]).ToArray();
    }

    private static bool IsFinite<T>(ReadOnlySpan<T> values) where T : unmanaged => !MemoryMarshal.Cast<T, float>(values).ContainsAnyExceptInRange(float.MinValue, float.MaxValue);

    private static Vector3 Direction(Vector3 vector) => Vector3.Normalize(vector / float.Abs(float.MaxMagnitude(vector.X, float.MaxMagnitude(vector.Y, vector.Z))));

    public Fin<(MeshBody Mesh, ReadOnlyMemory<Vector4> Tangents)> Tangents()
        => from aligned in ByVertex()
           from present in Fault.Unless(!aligned.Triangles.IsEmpty && !aligned.Normals.Values.IsEmpty && !aligned.Coordinates.Values.IsEmpty,
               MeshReason.Missing, (aligned.Triangles.Length, aligned.Normals.Values.Length, aligned.Coordinates.Values.Length))
           from mesh in aligned.Framed()
           let oriented = mesh.Oriented()
           from usable in Fault.Unless(IsFinite(oriented.Tangents.Span), GeometryReason.Degenerate, nameof(Tangents))
           select oriented;

    private (MeshBody Mesh, ReadOnlyMemory<Vector4> Tangents) Oriented() {
        Vector4[] gradients = [.. Enumerable.Range(0, Triangles.Length / 3).Select(Gradient)];
        bool mirrored = MemoryMarshal.ToEnumerable(Triangles).Select((vertex, corner) => (Vertex: vertex, Hand: gradients[corner / 3].W)).Where(static row => row.Hand is not 0f).Distinct()
            .CountBy(static corner => corner.Vertex).Any(static vertex => vertex.Value > 1);
        MeshBody mesh = mirrored ? Split(corner => gradients[corner / 3].W) : this;
        Vector4[] sums = new Vector4[mesh.Positions.Length];
        foreach ((int corner, uint vertex) in MemoryMarshal.ToEnumerable(mesh.Triangles).Index())
            sums[vertex] += gradients[corner / 3];
        return (mesh, sums.Zip(MemoryMarshal.ToEnumerable(mesh.Normals.Values), static (sum, normal) => {
            Vector3 across = Vector3.Cross(Vector3.Cross(normal, sum.AsVector3()), normal);
            return new Vector4(Direction(across == Vector3.Zero ? Vector3.Cross(normal, float.Abs(normal.X) < float.Abs(normal.Y) ? Vector3.UnitX : Vector3.UnitY) : across), sum.W < 0f ? -1f : 1f);
        }).ToArray());
    }

    private Vector4 Gradient(int triangle) {
        ReadOnlySpan<uint> corners = Triangles.Span.Slice(3 * triangle, 3);
        ReadOnlySpan<Vector3> positions = Positions.Span;
        ReadOnlySpan<Vector2> coordinates = Coordinates.Values.Span;
        (int start, int next, int last) = ((int)corners[0], (int)corners[1], (int)corners[2]);
        (Vector2 near, Vector2 far) = (coordinates[next] - coordinates[start], coordinates[last] - coordinates[start]);
        double turn = (double)near.X * far.Y - (double)far.X * near.Y;
        float hand = double.IsFinite(turn) ? double.Sign(turn) : float.NaN;
        return hand is 0f ? Vector4.Zero : new(hand * ((positions[next] - positions[start]) * far.Y - (positions[last] - positions[start]) * near.Y), hand);
    }

    public Fin<PinnedMesh> Pin() => Validated().Map(static body => new PinnedMesh(body));
}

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
