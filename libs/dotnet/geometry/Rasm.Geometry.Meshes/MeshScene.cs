using System.Buffers;
using System.Numerics;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MeshAxes(Vector3 U, Vector3 V, Vector3 Outward);

public sealed record MeshPlacement(MeshShape Shape) {
    public Matrix4x4 Frame { get; init; } = Matrix4x4.Identity;
    public (double X, double Y, double Z) Origin { get; init; } = Shape.Origin;
    public uint Identity { get; init; }
}

public sealed record MeshDrainage(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Splash);

public sealed unsafe class MeshScene : MeshHandle {
    private delegate mesh_status SitesCall(mesh_scene* scene, mesh_site* sites, nuint count);

    public (double X, double Y, double Z) Origin { get; }

    private MeshScene(nint scene, (double X, double Y, double Z) origin) : base(scene) => Origin = origin;

    private protected override void Destroy(nint value) => NativeMethods.mesh_scene_destroy((mesh_scene*)value);

    public static IO<MeshScene> Of(params Seq<MeshPlacement> placements)
        => (from token in cancelToken
            from shapes in placements.TraverseM(static placed => use(placed.Shape.Acquired, _ => IO.lift(placed.Shape.DangerousRelease))).As()
            let origin = placements.Head.Map(static placed => placed.Origin).IfNone(default((double X, double Y, double Z)))
            from scene in IO.lift(() => {
                mesh_placement[] stated = Rows<mesh_placement>(placements.Count);
                placements.Map((placed, index) => new mesh_placement {
                    shape = (mesh_shape*)shapes[index], identity = placed.Identity,
                    frame = placed.Frame.ToMeshFrame(placed.Frame.Translation + From(origin, placed.Origin)),
                }).AsSpan().CopyTo(stated);
                nuint refused = 0;
                nuint* at = &refused;
                mesh_scene* made = null;
                mesh_scene** opened = &made;
                return Cancelable(token, cancellation => Checked(
                        NativeMethods.mesh_scene_create(First(stated), (nuint)stated.Length, cancellation, at, opened), nameof(MeshPlacement), (int)*at))
                    .Map(_ => new MeshScene((nint)(*opened), origin));
            })
            select scene).Bracket();

    public Vector3 Place(double x, double y, double z) => From(Origin, (x, y, z));

    private static Vector3 From((double X, double Y, double Z) origin, (double X, double Y, double Z) point)
        => new((float)(point.X - origin.X), (float)(point.Y - origin.Y), (float)(point.Z - origin.Z));

    private Fin<Unit> Read(ReadOnlyMemory<mesh_site> sites, object subject, SitesCall call) {
        using MemoryHandle pinned = sites.Pin();
        mesh_site* first = (mesh_site*)pinned.Pointer;
        return Retained(scene => Checked(call((mesh_scene*)scene, first, (nuint)sites.Length), subject));
    }

    // --- [SITES]

    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<float> Distances)> Nearest(
        ReadOnlyMemory<Vector3> points, float reach, Option<int> body = default, Option<int> except = default)
        => IO.lift(() => {
            (mesh_site[] sites, float[] distances) = (Rows<mesh_site>(points.Length), Rows<float>(points.Length));
            using MemoryHandle pinned = points.Pin();
            Vector3* first = (Vector3*)pinned.Pointer;
            return Retained(scene => Checked(NativeMethods.mesh_sites_find((mesh_scene*)scene, first, (nuint)points.Length, Index(body), Index(except), reach, First(sites), First(distances)), reach))
                .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<float>)distances));

            static uint Index(Option<int> stated) => stated.Match(Some: static index => (uint)index, None: static () => uint.MaxValue);
        });

    public IO<ReadOnlyMemory<Vector4>> Positions(ReadOnlyMemory<mesh_site> sites, mesh_space space = mesh_space.scene)
        => IO.lift(() => {
            Vector4[] rows = Rows<Vector4>(sites.Length);
            return Read(sites, space, (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, space, First(rows), null, null)).Map(_ => (ReadOnlyMemory<Vector4>)rows);
        });

    public IO<ReadOnlyMemory<MeshAxes>> Axes(ReadOnlyMemory<mesh_site> sites, mesh_space space = mesh_space.scene)
        => IO.lift(() => {
            MeshAxes[] rows = Rows<MeshAxes>(sites.Length);
            return Read(sites, space, (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, space, null, First(rows), null)).Map(_ => (ReadOnlyMemory<MeshAxes>)rows);
        });

    public IO<ReadOnlyMemory<uint>> Parts(ReadOnlyMemory<mesh_site> sites)
        => IO.lift(() => {
            uint[] rows = Rows<uint>(sites.Length);
            return Read(sites, nameof(Parts), (scene, first, count) => NativeMethods.mesh_sites_read(scene, first, count, mesh_space.scene, null, null, First(rows)))
                .Map(_ => (ReadOnlyMemory<uint>)rows);
        });

    public IO<ReadOnlyMemory<Vector3>> Facing(ReadOnlyMemory<mesh_site> sites, Vector3 up)
        => IO.lift(() => {
            Vector3[] rows = Rows<Vector3>(sites.Length);
            return Read(sites, up, (scene, first, count) => NativeMethods.mesh_sites_face(scene, first, count, up, First(rows))).Map(_ => (ReadOnlyMemory<Vector3>)rows);
        });

    // --- [MEASURES]

    public IO<Seq<ReadOnlyMemory<Vector2>>> Curvature(ReadOnlyMemory<mesh_site> sites, params Seq<float> radii)
        => IO.lift(() => {
            Vector2[] rows = Rows<Vector2>(checked(sites.Length * radii.Count));
            float[] stated = Rows<float>(radii.Count);
            radii.AsSpan().CopyTo(stated);
            return Read(sites, radii, (scene, first, count) => NativeMethods.mesh_curvature_measure(scene, first, count, First(stated), (nuint)stated.Length, First(rows)))
                .Map(_ => radii.Map((_, index) => (ReadOnlyMemory<Vector2>)rows.AsMemory(index * sites.Length, sites.Length)).Strict());
        });

    public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(ReadOnlyMemory<mesh_site> sites, mesh_openness openness)
        => IO.lift(() => {
            (Vector4[] open, float[] received) = (Rows<Vector4>(sites.Length), Rows<float>(sites.Length));
            return Read(sites, openness, (scene, first, count) => {
                mesh_openness stated = openness;
                return NativeMethods.mesh_openness_measure(scene, first, count, &stated, First(open), First(received));
            }).Map(_ => ((ReadOnlyMemory<Vector4>)open, (ReadOnlyMemory<float>)received));
        });

    public IO<ReadOnlyMemory<float>> Thickness(ReadOnlyMemory<mesh_site> sites, mesh_thickness thickness)
        => IO.lift(() => {
            float[] rows = Rows<float>(sites.Length);
            return Read(sites, thickness, (scene, first, count) => {
                mesh_thickness stated = thickness;
                return NativeMethods.mesh_thickness_measure(scene, first, count, &stated, First(rows));
            }).Map(_ => (ReadOnlyMemory<float>)rows);
        });

    public IO<MeshDrainage> Drainage(int body, MeshAtlas atlas, mesh_rain rain)
        => from token in cancelToken
           from measured in IO.lift(() => {
               (Vector2[] runoff, float[] arriving, float[] splash) = (Rows<Vector2>(atlas.Texels), Rows<float>(atlas.Texels), Rows<float>(atlas.Texels));
               return Retained(scene => atlas.Retained(raster => Cancelable(token, cancellation => {
                   mesh_rain stated = rain;
                   return Checked(NativeMethods.mesh_drainage_measure(
                       (mesh_scene*)scene, (uint)body, (mesh_atlas*)raster, &stated, cancellation, First(runoff), First(arriving), First(splash)), rain);
               }))).Map(_ => new MeshDrainage(runoff, arriving, splash));
           })
           select measured;

    // --- [LINES]

    public IO<MeshLines> Edges(mesh_edge_search search)
        => from token in cancelToken
           from found in IO.lift(() => Retained(scene => Cancelable(token, cancellation => {
               mesh_edge_search stated = search;
               mesh_lines* made = null;
               mesh_lines** lines = &made;
               return Checked(NativeMethods.mesh_lines_find((mesh_scene*)scene, &stated, cancellation, lines), search).Map(_ => new MeshLines((nint)(*lines)));
           })))
           select found;

    public IO<ReadOnlyMemory<mesh_line_reading>> Nearest(MeshLines lines, ReadOnlyMemory<mesh_site> sites, float reach, Vector3 up)
        => IO.lift(() => {
            mesh_line_reading[] rows = Rows<mesh_line_reading>(sites.Length);
            return lines.Retained(held => Read(sites, reach, (scene, first, count) =>
                NativeMethods.mesh_lines_measure((mesh_lines*)held, scene, first, count, reach, up, First(rows)))).Map(_ => (ReadOnlyMemory<mesh_line_reading>)rows);
        });
}
