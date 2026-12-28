using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Memory of models on one GPU, each part filled once and let go when many drawings in a row did without it")]
internal sealed class ModelBuffers(TexturePool pool) : IDisposable {
    private const long Idle = 1L << 6;

    private readonly Lock _gate = new();
    private readonly Dictionary<object, (BufferLease Lease, long Turn)> _held = [];
    private long _turn;

    internal static Fin<ModelBuffers> Of(MetalRenderer renderer) => renderer.Opened(typeof(ModelBuffers), _ => Fin.Succ(new ModelBuffers(renderer.Textures)));

    [Description("Begins a drawing")]
    internal ModelBuffers Turned() {
        lock (_gate) {
            _turn++;
            ignore(toSeq(_held.Where(row => row.Value.Turn < _turn - Idle)).Strict().Iter(row => {
                _ = _held.Remove(row.Key);
                row.Value.Lease.Dispose();
            }));
        }

        return this;
    }

    [Description("A lease of its own on the rows a key names, filled where they are not here yet")]
    internal Fin<BufferLease> Leased(object key, Func<TexturePool, Fin<BufferLease>> fill) {
        lock (_gate)
            return (_held.TryGetValue(key, out (BufferLease Lease, long Turn) found) ? found.Lease : fill(pool)).Bind(lease => {
                _held[key] = (lease, _turn);
                return lease.Retain().ToFin(Fault.Of(MetalReason.Missing, nameof(BufferLease)));
            });
    }

    public void Dispose() {
        lock (_gate) {
            ignore(toSeq(_held.Values).Iter(static row => row.Lease.Dispose()));
            _held.Clear();
        }
    }
}

[Description("The bodies of a model as the library reads them, with the memory their addresses name held until this is let go")]
internal sealed class ModelRows : IDisposable {
    private static readonly ConditionalWeakTable<ModelBody, StrongBox<Fin<Unit>>> s_valid = [];

    private readonly ModelBuffers _buffers;
    private readonly Dictionary<object, BufferLease> _held = [];

    private readonly Seq<(ModelBody Body, uint Object)> _numbered;

    internal viewport_body[] Bodies { get; private set; } = [];

    internal Seq<PlannedSource> Reached => toSeq(_held.Values).Map(static lease => new PlannedSource(new KernelRows.Held(lease, checked((int)lease.Length), sizeof(byte)))).Strict();

    private ModelRows(ModelBuffers buffers, Seq<(ModelBody Body, uint Object)> numbered) => (_buffers, _numbered) = (buffers.Turned(), numbered);

    internal static Fin<ModelRows> Of(MetalRenderer renderer, Model model)
        => ModelBuffers.Of(renderer).Bind(buffers => {
            ModelRows rows = new(buffers, model.Numbered);
            return rows._numbered.TraverseM(row => rows.Row(row.Body, row.Object, model.Placed(row.Body))).As().Map(bodies => {
                rows.Bodies = bodies.IsEmpty ? [default] : [.. bodies];
                return rows;
            }).MapFail(error => fun(rows.Dispose)().Return(error));
        });

    public void Dispose() => ignore(toSeq(_held.Values).Iter(static lease => lease.Dispose()));

    // --- [BODIES]

    private Fin<viewport_body> Row(ModelBody body, uint first, Matrix4x4 placed) {
        (MeshBody mesh, mesh_frame frame) = (body.Mesh, PinnedMesh.FrameOf(placed));
        (bool shaded, bool tinted, uint material) = (ByVertex(mesh.Normals, mesh), ByVertex(body.Colors, mesh), body.Materials.Head.IfNone(0u));
        return from valid in s_valid.GetOrAdd(body, static held => new(held.Validated().Map(static _ => unit))).Value
               from positions in Address(mesh.Positions)
               from triangles in Address(mesh.Triangles)
               from slots in Address(mesh.Slots)
               from parts in Address(mesh.Parts)
               from normals in shaded ? Address(mesh.Normals.Values) : Address(mesh.Normals, mesh.Normals.Values.IsEmpty, () => mesh.Normals.Corners)
               from colors in Address((body.Colors, tinted), body.Colors.Values.IsEmpty, () => Halves(tinted ? body.Colors.Values : body.Colors.Corners))
               from materials in Address((mesh.Slots, body.Materials), mesh.Slots.IsEmpty || body.Materials.IsEmpty, () => Slotted(mesh.Slots, body.Materials))
               select new viewport_body {
                   positions = positions, triangles = triangles, normals = normals, slots = slots, materials = materials, parts = parts, colors = colors,
                   x = frame.x, y = frame.y, z = frame.z, origin = frame.origin, @object = first, material = material, cut_material = body.CutMaterial.IfNone(material),
                   precedence = body.Precedence, fill = (viewport_fill)body.Fill, count = (uint)(mesh.Triangles.Length / 3),
                   by_vertex = (shaded ? viewport_vertex_flags.normals : viewport_vertex_flags.none) | (tinted ? viewport_vertex_flags.colors : viewport_vertex_flags.none),
               };
    }

    [Description("Values that go by the vertices of a mesh as they stand")]
    private static bool ByVertex<T>(CornerValues<T> values, MeshBody mesh) where T : unmanaged
        => !values.Values.IsEmpty && values.Values.Length == mesh.Positions.Length && values.Indices.Equals(mesh.Triangles);

    private static ReadOnlyMemory<Half> Halves(ReadOnlyMemory<Vector4> colors) {
        ReadOnlySpan<float> channels = MemoryMarshal.Cast<Vector4, float>(colors.Span);
        Half[] stored = new Half[channels.Length];
        TensorPrimitives.ConvertToHalf(channels, stored);
        return stored;
    }

    private static ReadOnlyMemory<uint> Slotted(ReadOnlyMemory<uint> slots, Seq<uint> materials)
        => toSeq(Range(0, (int)TensorPrimitives.Max(slots.Span) + 1)).Map(slot => materials[int.Min(slot, materials.Count - 1)]).ToArray();

    // --- [ADDRESSES]

    private Fin<ulong> Address<T>(ReadOnlyMemory<T> rows) where T : unmanaged => Address(rows, rows.IsEmpty, () => rows);

    [Description("Address of the rows a key names, 0 for none")]
    private Fin<ulong> Address<T>(object key, bool empty, Func<ReadOnlyMemory<T>> rows) where T : unmanaged
        => empty ? 0ul : Held(key, pool => pool.Leased(rows().Span)).Map(static lease => lease.Buffer.GpuAddress);

    private Fin<BufferLease> Held(object key, Func<TexturePool, Fin<BufferLease>> fill)
        => _held.TryGetValue(key, out BufferLease? held) ? held : _buffers.Leased(key, fill).Map(lease => _held[key] = lease);

    // --- [EDGES]

    [Description("Where the edges, the sides and the marks of a body start in one buffer, behind their counts")]
    private readonly record struct EdgeRoom(int Triangles, int Lines) {
        internal int Edges => 3 * Triangles + Lines / 2;
        internal nuint Sides => Start + (nuint)Edges * (nuint)Unsafe.SizeOf<viewport_edge>();
        internal nuint Marks => Sides + 3 * (nuint)Triangles * sizeof(uint);
        internal nuint Length => Marks + (Lines > 0 ? (nuint)Edges * sizeof(uint) : 0);

        internal static nuint Start => 16;
    }

    [Description("The edges of each body, with how many of those that can draw a line, of its triangles and of its vertices all of them have")]
    internal Fin<(viewport_topology[] Rows, (uint Edges, uint Triangles, uint Vertices) Total)> Topology()
        => _numbered.FoldM((Rows: Seq<viewport_topology>(), Total: (Edges: 0u, Triangles: 0u, Vertices: 0u)), (held, row) =>
            from edges in Held(EdgeKey(row.Body), pool => Found(pool, row.Body))
            from values in Address(row.Body.Values)
            let room = new EdgeRoom(row.Body.Mesh.Triangles.Length / 3, row.Body.Lines.Length)
            let drawn = Counted(edges).drawn
            let start = edges.Buffer.GpuAddress
            select (held.Rows.Add(new viewport_topology {
                edges = start + EdgeRoom.Start, sides = room.Triangles > 0 ? start + room.Sides : 0ul, marks = room.Lines > 0 ? start + room.Marks : 0ul, attributes = values,
                first_edge = held.Total.Edges, first_triangle = held.Total.Triangles, first_vertex = held.Total.Vertices, drawn_edges = drawn,
            }), (held.Total.Edges + drawn, held.Total.Triangles + (uint)room.Triangles, held.Total.Vertices + (uint)row.Body.Mesh.Positions.Length))).As()
            .Map(static held => (held.Rows.ToArray(), held.Total));

    private static object EdgeKey(ModelBody body) => (body.Mesh.Positions, body.Mesh.Triangles, body.Mesh.Normals, body.Mesh.Slots, body.Mesh.Parts, body.Lines);

    private static unsafe viewport_edge_counts Counted(BufferLease edges) => *(viewport_edge_counts*)edges.Buffer.Contents;

    private static unsafe Fin<BufferLease> Found(TexturePool pool, ModelBody body) {
        MeshBody mesh = body.Mesh;
        EdgeRoom room = new(mesh.Triangles.Length / 3, body.Lines.Length);
        bool shared = ByVertex(mesh.Normals, mesh);
        return pool.Leased(room.Length, MTLResourceOptions.StorageModeShared | MTLResourceOptions.HazardTrackingModeTracked).Bind(lease => {
            using PinnedMemory pins = new();
            byte* start = (byte*)lease.Buffer.Contents;
            viewport_mesh stated = new() {
                positions = Rows(pins, mesh.Positions), triangles = Rows(pins, mesh.Triangles), lines = Rows(pins, body.Lines),
                normals = Rows(pins, shared ? mesh.Normals.Values : mesh.Normals.Corners), slots = Rows(pins, mesh.Slots), parts = Rows(pins, mesh.Parts),
                vertex_count = (uint)mesh.Positions.Length, triangle_count = (uint)room.Triangles, line_count = (uint)(room.Lines / 2), by_vertex = shared ? viewport_vertex_flags.normals : viewport_vertex_flags.none,
            };
            viewport_edge_counts counts = NativeMethods.viewport_edges_write(
                &stated, (viewport_edge*)(start + EdgeRoom.Start), (uint*)(start + room.Sides), room.Lines > 0 ? (uint*)(start + room.Marks) : null);
            *(viewport_edge_counts*)start = counts;
            return Fault.Unless(counts.written > 0u || room.Edges is 0, MetalReason.OutOfMemory, nameof(viewport_edge)).Map(_ => lease).MapFail(error => fun(lease.Dispose)().Return(error));
        });

        static T* Rows<T>(PinnedMemory pins, ReadOnlyMemory<T> rows) where T : unmanaged => rows.IsEmpty ? null : pins.Of(rows);
    }
}
