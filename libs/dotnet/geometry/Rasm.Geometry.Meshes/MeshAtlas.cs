using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Nearest line under each texel. Strokes hold the meters from the start of the line, the side, the width and the pressure")]
public sealed record MeshLinePlanes(ReadOnlyMemory<float> Distances, ReadOnlyMemory<float> Heights, ReadOnlyMemory<Vector4> Strokes, ReadOnlyMemory<uint> Lines);

[Description("One texture tile of a shape as a raster, its rows from the top. Planes cover a window of it, the whole where none is given, are measured only where they change, and stop at creases and seams. "
    + "A detail is the width in meters of the smallest thing whose effect counts, 0 to go by the values alone")]
public sealed unsafe class MeshAtlas : IDisposable {
    private delegate mesh_status WindowCall<TRows>(mesh_atlas* atlas, mesh_window* window, uint* cancelled, double* share, TRows rows);

    private readonly NativeResource _atlas;

    public mesh_raster Raster { get; }

    public float Pitch { get; }

    internal MeshAtlas(nint atlas, mesh_raster raster, float pitch) => (_atlas, Raster, Pitch) = (
        new NativeResource(atlas, static address => NativeMethods.mesh_atlas_destroy((mesh_atlas*)address)), raster, pitch);

    public void Dispose() => _atlas.Dispose();

    public mesh_window Whole => new() { width = Raster.width, height = Raster.height };

    private IO<TRows> Read<TRows>(
        Option<mesh_window> window, object subject, Func<int, TRows> rows, WindowCall<TRows> call, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from read in IO.lift(() => _atlas.Retained(atlas => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
               mesh_window part = window.IfNone(Whole);
               TRows filled = rows(checked((int)(part.width * part.height)));
               return Checked(call((mesh_atlas*)atlas, &part, cancelled, share, filled), subject).Map(_ => filled);
           })))
           select read;

    // --- [SITES]

    [Description("Site on one body of the shape under each texel, and its chart from 1, 0 where no chart lies. Texels within reach past a border take the site the surface goes on at, with a coverage of -1")]
    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts)> Sites(int body, Option<mesh_window> window = default)
        => Read(window, nameof(Sites), static count => (Sites: Rows<mesh_site>(count), Charts: Rows<uint>(count)), (atlas, part, _, _, rows) =>
                NativeMethods.mesh_atlas_sites_read(atlas, part, (uint)body, First(rows.Sites), First(rows.Charts)))
            .Map(static rows => ((ReadOnlyMemory<mesh_site>)rows.Sites, (ReadOnlyMemory<uint>)rows.Charts));

    [Description("Texel that holds the surface where it goes on, a row for each texel within reach past a border, with a bit for each of its 8 neighbors that the texel there leads back to")]
    public IO<(ReadOnlyMemory<mesh_continuation> Continuations, ReadOnlyMemory<uint> Mutual)> Continuations(Option<mesh_window> window = default)
        => Read(window, nameof(Continuations), static count => (Next: Rows<mesh_continuation>(count), Mutual: Rows<uint>(count), Found: Rows<nuint>(1)), static (atlas, part, _, _, rows) =>
                NativeMethods.mesh_atlas_continue(atlas, part, First(rows.Next), First(rows.Mutual), (nuint)rows.Next.Length, First(rows.Found)))
            .Map(static rows => ((ReadOnlyMemory<mesh_continuation>)rows.Next.AsMemory(0, (int)rows.Found[0]), (ReadOnlyMemory<uint>)rows.Mutual.AsMemory(0, (int)rows.Found[0])));

    // --- [SHAPE]

    [Description("Largest and smallest curvature within each radius, one plane for each. The error is a share of the curvature of a ball of that radius")]
    public IO<Seq<ReadOnlyMemory<Vector2>>> Curvature(
        Seq<float> radii, float error = 0.02f, float detail = 0f, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => IO.lift(() => {
            float[] stated = Rows<float>(radii.Count);
            radii.AsSpan().CopyTo(stated);
            return stated;
        }).Bind(stated => Read(window, radii, count => Rows<Vector2>(checked(count * stated.Length)), (atlas, part, cancelled, share, rows) =>
                NativeMethods.mesh_atlas_curvature_measure(atlas, part, First(stated), (nuint)stated.Length, error, detail, cancelled, share, First(rows)), progress)
            .Map(rows => toSeq(Range(0, stated.Length)).Map(index => (ReadOnlyMemory<Vector2>)rows.AsMemory(index * (rows.Length / stated.Length), rows.Length / stated.Length)).Strict()));

    public IO<ReadOnlyMemory<float>> Thickness(mesh_thickness thickness, float detail = 0f, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Read(window, thickness, Rows<float>, (atlas, part, cancelled, share, rows) => {
            mesh_thickness stated = thickness;
            return NativeMethods.mesh_atlas_thickness_measure(atlas, part, &stated, detail, cancelled, share, First(rows));
        }, progress).Map(static rows => (ReadOnlyMemory<float>)rows);

    // --- [SURROUNDINGS]

    public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(
        MeshScene scene, int body, mesh_openness openness, float detail = 0f, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Read(window, openness, static count => (Open: Rows<Vector4>(count), Received: Rows<float>(count)), (atlas, part, cancelled, share, rows) => scene.Native.Retained(held => {
            mesh_openness stated = openness;
            return NativeMethods.mesh_atlas_openness_measure(
                atlas, (mesh_scene*)held, (uint)body, part, &stated, detail, cancelled, share, First(rows.Open), First(rows.Received));
        }), progress).Map(static rows => ((ReadOnlyMemory<Vector4>)rows.Open, (ReadOnlyMemory<float>)rows.Received));

    public IO<MeshLinePlanes> Lines(
        MeshScene scene, int body, MeshLines lines, float reach, Vector3 up, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Read(window, reach, static count => (Distances: Rows<float>(count), Heights: Rows<float>(count), Strokes: Rows<Vector4>(count), Lines: Rows<uint>(count)),
            (atlas, part, cancelled, share, rows) => scene.Native.Retained(held => lines.Native.Retained(drawn => {
                mesh_line_planes planes = new() { distances = First(rows.Distances), heights = First(rows.Heights), strokes = First(rows.Strokes), lines = First(rows.Lines) };
                return NativeMethods.mesh_atlas_lines_measure(atlas, (mesh_scene*)held, (uint)body, part, (mesh_lines*)drawn, reach, up, cancelled, share, &planes);
            })), progress).Map(static rows => new MeshLinePlanes(rows.Distances, rows.Heights, rows.Strokes, rows.Lines));

    [Description("Water on one body under each texel. The error is the greatest one of the splash, as a depth")]
    public IO<MeshWater> Water(
        MeshDrainage drainage, int body, float error = 0.005f, float detail = 0f, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Read(window, nameof(Water), static count => (Runoff: Rows<Vector2>(count), Arriving: Rows<float>(count), Splash: Rows<float>(count)), (atlas, part, cancelled, share, rows) => drainage.Native.Retained(held => NativeMethods.mesh_atlas_drainage_measure(
                atlas, (mesh_drainage*)held, (uint)body, part, error, detail, cancelled, share, First(rows.Runoff), First(rows.Arriving), First(rows.Splash))), progress)
            .Map(static rows => new MeshWater(rows.Runoff, rows.Arriving, rows.Splash));

    // --- [CHANGES]

    [Description("Windows to measure again in the second scene, as bodies that differ between the two change nothing beyond the error elsewhere")]
    public Fin<ReadOnlyMemory<mesh_window>> Changes(MeshScene before, MeshScene after, int body, mesh_openness openness)
        => _atlas.Retained(atlas => before.Native.Retained(first => after.Native.Retained(second => Listed<mesh_window>((rows, capacity, count) => {
            mesh_openness stated = openness;
            return NativeMethods.mesh_openness_changes_find((mesh_atlas*)atlas, (mesh_scene*)first, (mesh_scene*)second, (uint)body, &stated, rows, capacity, count);
        }, openness))));

    [Description("Windows in which the water on a body differs between two drainages by more than a thousandth")]
    public Fin<ReadOnlyMemory<mesh_window>> Changes(MeshDrainage before, MeshDrainage after, int body)
        => _atlas.Retained(atlas => before.Native.Retained(first => after.Native.Retained(second => Listed<mesh_window>((rows, capacity, count) =>
            NativeMethods.mesh_drainage_changes_find((mesh_atlas*)atlas, (mesh_drainage*)first, (mesh_drainage*)second, (uint)body, rows, capacity, count), nameof(MeshDrainage)))));
}
