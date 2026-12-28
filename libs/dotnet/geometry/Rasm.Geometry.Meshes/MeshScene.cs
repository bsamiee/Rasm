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
    private delegate mesh_status SitesCall(mesh_scene* scene, mesh_site* sites, nuint count);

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

    private Fin<Unit> Read(ReadOnlyMemory<mesh_site> sites, object subject, SitesCall call) {
        using MemoryHandle pinned = sites.Pin();
        mesh_site* first = (mesh_site*)pinned.Pointer;
        return Native.Retained(scene => Checked(call((mesh_scene*)scene, first, (nuint)sites.Length), subject));
    }

    // --- [SITES]

    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<float> Distances)> Nearest(
        ReadOnlyMemory<Vector3> points, float reach, Option<int> body = default, Option<int> except = default)
        => IO.lift(() => {
            (mesh_site[] sites, float[] distances) = (Rows<mesh_site>(points.Length), Rows<float>(points.Length));
            using MemoryHandle pinned = points.Pin();
            Vector3* first = (Vector3*)pinned.Pointer;
            return Native.Retained(scene => Checked(NativeMethods.mesh_sites_find((mesh_scene*)scene, first, (nuint)points.Length, Index(body), Index(except), reach, First(sites), First(distances)), reach))
                .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<float>)distances));

            static uint Index(Option<int> stated) => stated.Match(Some: static index => (uint)index, None: static () => uint.MaxValue);
        });

    public IO<ReadOnlyMemory<Vector4>> Positions(ReadOnlyMemory<mesh_site> sites, mesh_space space = mesh_space.scene)
        => IO.lift(() => {
            Vector4[] rows = Rows<Vector4>(sites.Length);
            return Read(sites, space, (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, space, First(rows), null, null, null)).Map(_ => (ReadOnlyMemory<Vector4>)rows);
        });

    [Description("Normals with coverage in the fourth lane, and tangents along rising u with the sign of the bitangent there")]
    public IO<(ReadOnlyMemory<Vector4> Normals, ReadOnlyMemory<Vector4> Tangents)> Axes(ReadOnlyMemory<mesh_site> sites, mesh_space space = mesh_space.scene)
        => IO.lift(() => {
            (Vector4[] normals, Vector4[] tangents) = (Rows<Vector4>(sites.Length), Rows<Vector4>(sites.Length));
            return Read(sites, space, (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, space, null, First(normals), First(tangents), null))
                .Map(_ => ((ReadOnlyMemory<Vector4>)normals, (ReadOnlyMemory<Vector4>)tangents));
        });

    public IO<ReadOnlyMemory<uint>> Parts(ReadOnlyMemory<mesh_site> sites)
        => IO.lift(() => {
            uint[] rows = Rows<uint>(sites.Length);
            return Read(sites, nameof(Parts), (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, mesh_space.scene, null, null, null, First(rows)))
                .Map(_ => (ReadOnlyMemory<uint>)rows);
        });

    [Description("Gravity to the right and down the texture, the outward normal against up, and coverage")]
    public IO<ReadOnlyMemory<Vector4>> Facing(ReadOnlyMemory<mesh_site> sites, Vector3 up)
        => IO.lift(() => {
            Vector4[] rows = Rows<Vector4>(sites.Length);
            return Read(sites, up, (scene, first, count) => NativeMethods.mesh_sites_face(scene, first, count, up, First(rows))).Map(_ => (ReadOnlyMemory<Vector4>)rows);
        });

    // --- [MEASURES]

    public IO<Seq<(ReadOnlyMemory<Vector2> Bends, ReadOnlyMemory<Vector3> Directions)>> Curvature(ReadOnlyMemory<mesh_site> sites, Seq<float> radii, mesh_space space = mesh_space.raster)
        => IO.lift(() => {
            int count = sites.Length;
            (Vector2[] bends, Vector3[] directions, float[] stated) = (Rows<Vector2>(checked(count * radii.Count)), Rows<Vector3>(checked(count * radii.Count)), Rows<float>(radii.Count));
            radii.AsSpan().CopyTo(stated);
            return Read(sites, radii, (scene, first, rows) =>
                    NativeMethods.mesh_curvature_measure(scene, first, rows, First(stated), (nuint)stated.Length, space, First(bends), First(directions)))
                .Map(_ => radii.Map((_, index) =>
                    ((ReadOnlyMemory<Vector2>)bends.AsMemory(index * count, count), (ReadOnlyMemory<Vector3>)directions.AsMemory(index * count, count))).Strict());
        });

    public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(ReadOnlyMemory<mesh_site> sites, mesh_openness openness)
        => IO.lift(() => {
            (Vector4[] open, float[] received) = (Rows<Vector4>(sites.Length), Rows<float>(sites.Length));
            return Read(sites, openness, (scene, first, count) => {
                mesh_openness stated = openness;
                return NativeMethods.mesh_openness_measure(scene, first, count, &stated, First(open), First(received));
            }).Map(_ => ((ReadOnlyMemory<Vector4>)open, (ReadOnlyMemory<float>)received));
        });

    public IO<(ReadOnlyMemory<float> Depths, ReadOnlyMemory<mesh_site> Ends)> Thickness(ReadOnlyMemory<mesh_site> sites, mesh_thickness thickness)
        => IO.lift(() => {
            (float[] depths, mesh_site[] ends) = (Rows<float>(sites.Length), Rows<mesh_site>(sites.Length));
            return Read(sites, thickness, (scene, first, count) => {
                mesh_thickness stated = thickness;
                return NativeMethods.mesh_thickness_measure(scene, first, count, &stated, First(depths), First(ends));
            }).Map(_ => ((ReadOnlyMemory<float>)depths, (ReadOnlyMemory<mesh_site>)ends));
        });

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

    // --- [LINES]

    public IO<MeshLines> Edges(mesh_edge_search search, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from found in IO.lift(() => Native.Retained(scene => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
               mesh_edge_search stated = search;
               mesh_lines* made = null;
               mesh_lines** lines = &made;
               return Checked(NativeMethods.mesh_lines_find((mesh_scene*)scene, &stated, cancelled, share, lines), search).Map(_ => new MeshLines((nint)(*lines)));
           })))
           select found;

    public IO<ReadOnlyMemory<mesh_line_reading>> Nearest(MeshLines lines, ReadOnlyMemory<mesh_site> sites, float reach, Vector3 up)
        => IO.lift(() => {
            mesh_line_reading[] rows = Rows<mesh_line_reading>(sites.Length);
            return lines.Native.Retained(held => Read(sites, reach, (scene, first, count) =>
                NativeMethods.mesh_lines_measure((mesh_lines*)held, scene, first, count, reach, up, First(rows)))).Map(_ => (ReadOnlyMemory<mesh_line_reading>)rows);
        });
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

[Description("Water for rain of unit depth on open ground. Runoff is the volume that crosses a meter of width to the right and down the texture, arriving the depth that lands, and splash the depth thrown there by "
    + "drops landing nearby")]
public sealed record MeshWater(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Splash);

[Description("Rain followed over every body of a scene, for any tile of any of them")]
public sealed unsafe class MeshDrainage : IDisposable {
    internal NativeResource Native { get; }

    internal MeshDrainage(nint drainage) => Native = new NativeResource(drainage, static address => NativeMethods.mesh_drainage_destroy((mesh_drainage*)address));

    public void Dispose() => Native.Dispose();

    public IO<MeshWater> Water(ReadOnlyMemory<mesh_site> sites)
        => IO.lift(() => {
            (Vector2[] runoff, float[] arriving, float[] splash) = (Rows<Vector2>(sites.Length), Rows<float>(sites.Length), Rows<float>(sites.Length));
            using MemoryHandle pinned = sites.Pin();
            mesh_site* first = (mesh_site*)pinned.Pointer;
            return Native.Retained(held => Checked(
                    NativeMethods.mesh_drainage_measure((mesh_drainage*)held, first, (nuint)sites.Length, First(runoff), First(arriving), First(splash)), nameof(MeshWater)))
                .Map(_ => new MeshWater(runoff, arriving, splash));
        });
}
