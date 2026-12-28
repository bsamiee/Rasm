using System.Buffers;
using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshPlacement(MeshShape Shape) {
    public Matrix4x4 Frame { get; init; } = Matrix4x4.Identity;
    public (double X, double Y, double Z) Origin { get; init; } = Shape.Origin;
    public uint Identity { get; init; }

    [Description("Shelters the others alone, as the leaves of a tree do. No water runs over it")]
    public bool Shelters { get; init; }
}

public sealed unsafe class MeshScene : IDisposable {
    internal NativeResource Native { get; }

    public (double X, double Y, double Z) Origin { get; }

    private MeshScene(nint scene, (double X, double Y, double Z) origin)
        => (Native, Origin) = (new NativeResource(scene, static address => NativeMethods.mesh_scene_destroy((mesh_scene*)address)), origin);

    public void Dispose() => Native.Dispose();

    public static IO<MeshScene> Of(Seq<MeshPlacement> placements, Option<IProgress<double>> progress = default)
        => (from token in cancelToken
            from shapes in placements.TraverseM(static placed => placed.Shape.Held).As()
            let origin = placements.Head.Map(static placed => placed.Origin).IfNone(default((double X, double Y, double Z)))
            from scene in IO.lift(() => {
                mesh_placement[] stated = Rows<mesh_placement>(placements.Count);
                placements.Map((placed, index) => new mesh_placement {
                    shape = (mesh_shape*)shapes[index], identity = placed.Identity, shelters = placed.Shelters ? 1u : 0u,
                    frame = PinnedMesh.FrameOf(placed.Frame with { Translation = placed.Frame.Translation + From(origin, placed.Origin) }),
                }).AsSpan().CopyTo(stated);
                nuint refused = 0;
                nuint* at = &refused;
                mesh_scene* made = null;
                mesh_scene** opened = &made;
                return NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => Checked(
                        NativeMethods.mesh_scene_create(First(stated), (nuint)stated.Length, cancelled, share, at, opened), nameof(MeshPlacement), (int)*at))
                    .Map(_ => new MeshScene((nint)(*opened), origin));
            })
            select scene).Bracket();

    public Vector3 Place(double x, double y, double z) => From(Origin, (x, y, z));

    private static Vector3 From((double X, double Y, double Z) origin, (double X, double Y, double Z) point)
        => new((float)(point.X - origin.X), (float)(point.Y - origin.Y), (float)(point.Z - origin.Z));

    // --- [SEARCHES]

    [Description("Nearest place to each point of the scene with its distance in meters, the largest number where none is within reach")]
    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<float> Distances)> Nearest(
        ReadOnlyMemory<Vector3> points, float reach, Option<int> body = default, Option<int> except = default, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from found in IO.lift(() => {
               (mesh_site[] sites, float[] distances) = (Rows<mesh_site>(points.Length), Rows<float>(points.Length));
               using MemoryHandle pinned = points.Pin();
               Vector3* first = (Vector3*)pinned.Pointer;
               return Native.Retained(scene => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => Checked(NativeMethods.mesh_sites_find(
                       (mesh_scene*)scene, first, (nuint)points.Length, Index(body), Index(except), reach, cancelled, share, First(sites), First(distances)), reach)))
                   .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<float>)distances));

               static uint Index(Option<int> stated) => stated.Match(Some: static index => (uint)index, None: static () => uint.MaxValue);
           })
           select found;

    [Description("Follows rain over every body, down each face and from one body to the next. The drainage of a scene before a change gives over what no changed body stands in the way of")]
    public IO<MeshDrainage> Drainage(mesh_rain rain, Option<MeshDrainage> before = default, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from followed in IO.lift(() => Native.Retained(scene => {
               return before.Match(Some: earlier => earlier.Native.Retained(Followed), None: () => Followed(0));

               Fin<MeshDrainage> Followed(nint earlier)
                   => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
                       mesh_rain stated = rain;
                       mesh_drainage* made = null;
                       mesh_drainage** drainage = &made;
                       return Checked(NativeMethods.mesh_drainage_create((mesh_scene*)scene, &stated, (mesh_drainage*)earlier, cancelled, share, drainage), rain)
                           .Map(_ => new MeshDrainage((nint)(*drainage)));
                   });
           }))
           select followed;

    public IO<MeshLines> Edges(mesh_edge_search search, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from found in IO.lift(() => Native.Retained(scene => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
               mesh_edge_search stated = search;
               mesh_lines* made = null;
               mesh_lines** lines = &made;
               return Checked(NativeMethods.mesh_lines_find((mesh_scene*)scene, &stated, cancelled, share, lines), search).Map(_ => new MeshLines((nint)(*lines)));
           })))
           select found;
}

public sealed unsafe class MeshLines : IDisposable {
    internal NativeResource Native { get; }

    internal MeshLines(nint lines) => Native = new NativeResource(lines, static address => NativeMethods.mesh_lines_destroy((mesh_lines*)address));

    public void Dispose() => Native.Dispose();

    [Description("Drawn curves and painted strokes, each a dab where it has one point. A closed one joins its last point to its first")]
    public static IO<MeshLines> Of(params Seq<(ReadOnlyMemory<mesh_line_point> Points, bool Closed)> strokes)
        => IO.lift(() => {
            using PinnedMemory pins = new();
            mesh_line[] stated = [.. strokes.Map(stroke => new mesh_line {
                points = pins.Of(stroke.Points), count = (nuint)stroke.Points.Length, closed = stroke.Closed ? 1u : 0u,
            })];
            mesh_lines* made = null;
            mesh_lines** lines = &made;
            return Checked(NativeMethods.mesh_lines_create(pins.Of<mesh_line>(stated), (nuint)stated.Length, lines), nameof(mesh_line)).Map(_ => new MeshLines((nint)(*lines)));
        }).MapFail(Absent);

    public ReadOnlyMemory<mesh_segment> Segments
        => Native.Retained(static lines => {
            mesh_segment* first = null;
            nuint count = NativeMethods.mesh_lines_segments_read((mesh_lines*)lines, &first);
            return (ReadOnlyMemory<mesh_segment>)new ReadOnlySpan<mesh_segment>(first, checked((int)count)).ToArray();
        });
}

[Description("Rain followed over every body of a scene, for any places on any of them")]
public sealed unsafe class MeshDrainage : IDisposable {
    internal NativeResource Native { get; }

    internal MeshDrainage(nint drainage) => Native = new NativeResource(drainage, static address => NativeMethods.mesh_drainage_destroy((mesh_drainage*)address));

    public void Dispose() => Native.Dispose();
}
