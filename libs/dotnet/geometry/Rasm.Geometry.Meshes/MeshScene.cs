using System.Buffers;
using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Traversals;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

using UnitsNet;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshPlacement(MeshShape Shape) {
    private readonly (double X, double Y, double Z)? _origin;

    public Matrix4x4 Frame { get; init; } = Matrix4x4.Identity;
    public (double X, double Y, double Z) Origin {
        get => _origin ?? Shape.Origin;
        init => _origin = value;
    }

    public uint Identity { get; init; }

    [Description("Shelters the others alone, as the leaves of a tree do. No water runs over it")]
    public bool Shelters { get; init; }
}

public sealed unsafe class MeshScene : IDisposable {
    internal NativeResource Native { get; }

    public (double X, double Y, double Z) Origin { get; }

    private MeshScene(nint scene, (double X, double Y, double Z) origin) {
        Native = new(scene, static address => NativeMethods.mesh_scene_destroy((mesh_scene*)address));
        Origin = origin;
    }

    public void Dispose() => Native.Dispose();

    public static IO<MeshScene> Of(Seq<MeshPlacement> placements, Option<IProgress<double>> progress = default)
        => (from token in cancelToken
            from shapes in placements.MapM(static placed => placed.Shape.Held)
            let origin = placements.Head.Map(static placed => placed.Origin).IfNone(default((double X, double Y, double Z)))
            from scene in IO.lift(() => {
                mesh_placement[] stated = Rows(placements.Map((placed, index) => new mesh_placement {
                    shape = (mesh_shape*)shapes[index], identity = placed.Identity, shelters = placed.Shelters ? 1u : 0u,
                    frame = PinnedMesh.FrameOf(placed.Frame with { Translation = placed.Frame.Translation + From(origin, placed.Origin) }),
                }));
                nuint refused = 0;
                nuint* at = &refused;
                mesh_scene* made = null;
                mesh_scene** opened = &made;
                return NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => Checked(
                        NativeMethods.mesh_scene_create(First(stated), (nuint)stated.Length, cancelled, share, at, opened), nameof(MeshPlacement), (int)*at), token)
                    .Map(_ => new MeshScene((nint)(*opened), origin));
            })
            select scene).Bracket();

    public Vector3 Place(double x, double y, double z) => From(Origin, (x, y, z));

    private static Vector3 From((double X, double Y, double Z) origin, (double X, double Y, double Z) point)
        => new((float)(point.X - origin.X), (float)(point.Y - origin.Y), (float)(point.Z - origin.Z));

    // --- [SEARCHES]

    [Description("Nearest place to each point of the scene with its distance in meters, the largest number where none is within reach")]
    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<float> Distances)> Nearest(
        ReadOnlyMemory<Vector3> points, Length reach, Option<int> body = default, Option<int> except = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (scene, cancelled, share) => {
            (mesh_site[] sites, float[] distances) = (Rows<mesh_site>(points.Length), Rows<float>(points.Length));
            using MemoryHandle pinned = points.Pin();
            return Checked(NativeMethods.mesh_sites_find((mesh_scene*)scene, (Vector3*)pinned.Pointer, (nuint)points.Length, Chosen(body), Chosen(except), (float)reach.Meters, cancelled, share, First(sites), First(distances)), reach)
                .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<float>)distances));
        });

    [Description("Follows rain over every body, down each face and from one body to the next. The drainage of a scene before a change gives over what no changed body stands in the way of")]
    public IO<MeshDrainage> Drainage(MeshRain rain, Option<MeshDrainage> before = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (scene, cancelled, share) => {
            return before.Match(Some: earlier => earlier.Native.Retained(Followed), None: () => Followed(0));

            Fin<MeshDrainage> Followed(nint earlier) => Made(rain, static drainage => new MeshDrainage(drainage), made => {
                mesh_rain stated = rain.Parameters();
                return NativeMethods.mesh_drainage_create((mesh_scene*)scene, &stated, (mesh_drainage*)earlier, cancelled, share, (mesh_drainage**)made);
            });
        });

    [Description("Edges of one kind on a body. A crease is the least turn between faces that makes an arris or an inner corner, 30 degrees where omitted, and a gap the greatest distance between bodies that "
        + "touch, 2 millimeters where omitted")]
    public IO<MeshLines> Edges(int body, MeshEdgeKind kind, Option<Angle> crease = default, Option<Length> gap = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (scene, cancelled, share) => Made((body, kind), static lines => new MeshLines(lines), made => {
            mesh_edge_search stated = new() {
                body = (uint)body, kind = kind, crease = (float)crease.IfNone(static () => Angle.FromDegrees(30d)).Radians, gap = (float)gap.IfNone(static () => Length.FromMillimeters(2d)).Meters,
            };
            return NativeMethods.mesh_lines_find((mesh_scene*)scene, &stated, cancelled, share, (mesh_lines**)made);
        }));
}

public sealed unsafe class MeshLines : IDisposable {
    internal NativeResource Native { get; }

    internal MeshLines(nint lines) => Native = new NativeResource(lines, static address => NativeMethods.mesh_lines_destroy((mesh_lines*)address));

    public void Dispose() => Native.Dispose();

    [Description("Drawn curves and painted strokes, each a dab where it has one point. A closed one joins its last point to its first")]
    public static IO<MeshLines> Of(params Seq<(ReadOnlyMemory<mesh_line_point> Points, bool Closed)> strokes)
        => Loaded.Bind(_ => IO.lift(() => {
            using PinnedMemory pins = new();
            mesh_line[] stated = Rows(strokes.Map(stroke => new mesh_line { points = pins.Of(stroke.Points), count = (nuint)stroke.Points.Length, closed = stroke.Closed ? 1u : 0u }));
            return Made(nameof(mesh_line), static lines => new MeshLines(lines), made => NativeMethods.mesh_lines_create(First(stated), (nuint)stated.Length, (mesh_lines**)made));
        }));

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
