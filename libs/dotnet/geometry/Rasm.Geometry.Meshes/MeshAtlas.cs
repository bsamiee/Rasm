using System.ComponentModel;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One texture tile of a shape as a raster, its rows from the top, to be measured as MeshPlaces.Texels")]
public sealed unsafe class MeshAtlas : IDisposable {
    private delegate mesh_status WindowCall<TRows>(mesh_atlas* atlas, mesh_window* window, uint* cancelled, double* share, TRows rows);

    private delegate mesh_status ChangesCall(
        mesh_atlas* atlas, nint before, nint after, uint* cancelled, double* share, mesh_window* rows, nuint capacity, nuint* count);

    internal NativeResource Native { get; }

    public mesh_raster Raster { get; }

    public float Pitch { get; }

    internal MeshAtlas(nint atlas, mesh_raster raster, float pitch) => (Native, Raster, Pitch) = (
        new NativeResource(atlas, static address => NativeMethods.mesh_atlas_destroy((mesh_atlas*)address)), raster, pitch);

    public void Dispose() => Native.Dispose();

    public mesh_window Whole => new() { width = Raster.width, height = Raster.height };

    private IO<TRows> Read<TRows>(Option<mesh_window> window, object subject, Func<int, TRows> rows, WindowCall<TRows> call)
        => from token in cancelToken
           from read in IO.lift(() => Native.Retained(atlas => NativeCall.Watched(token, progress: null, (cancelled, share) => {
               mesh_window part = window.IfNone(Whole);
               TRows filled = rows(checked((int)(part.width * part.height)));
               return Checked(call((mesh_atlas*)atlas, &part, cancelled, share, filled), subject).Map(_ => filled);
           })))
           select read;

    // --- [SITES]

    [Description("Site on one body of the shape under each texel, and its chart from 1, 0 where no chart lies. The top bit is set for a chart that lies mirrored over the shape. "
        + "Texels within reach past a border take the site the surface goes on at, with a coverage of -1")]
    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts)> Sites(int body, Option<mesh_window> window = default)
        => Read(window, nameof(Sites), static count => (Sites: Rows<mesh_site>(count), Charts: Rows<uint>(count)), (atlas, part, cancelled, share, rows) =>
                NativeMethods.mesh_atlas_sites_read(atlas, part, (uint)body, cancelled, share, First(rows.Sites), First(rows.Charts)))
            .Map(static rows => ((ReadOnlyMemory<mesh_site>)rows.Sites, (ReadOnlyMemory<uint>)rows.Charts));

    [Description("Texel that holds the surface where it goes on, a row for each texel within reach past a border, with a bit for each of its 8 neighbors that the texel there leads back to")]
    public IO<(ReadOnlyMemory<mesh_continuation> Continuations, ReadOnlyMemory<uint> Mutual)> Continuations(Option<mesh_window> window = default)
        => Read(window, nameof(Continuations), static count => (Next: Rows<mesh_continuation>(count), Mutual: Rows<uint>(count), Found: Rows<nuint>(1)), static (atlas, part, cancelled, share, rows) =>
                NativeMethods.mesh_atlas_continue(atlas, part, cancelled, share, First(rows.Next), First(rows.Mutual), (nuint)rows.Next.Length, First(rows.Found)))
            .Map(static rows => ((ReadOnlyMemory<mesh_continuation>)rows.Next.AsMemory(0, (int)rows.Found[0]), (ReadOnlyMemory<uint>)rows.Mutual.AsMemory(0, (int)rows.Found[0])));

    // --- [CHANGES]

    [Description("Windows to measure again in the second scene, as bodies that differ between the two change nothing beyond the error elsewhere")]
    public IO<ReadOnlyMemory<mesh_window>> Changes(MeshScene before, MeshScene after, int body, mesh_openness openness)
        => Changed(before.Native, after.Native, openness, (atlas, first, second, cancelled, share, rows, capacity, count) => {
            mesh_openness stated = openness;
            return NativeMethods.mesh_openness_changes_find(atlas, (mesh_scene*)first, (mesh_scene*)second, (uint)body, &stated, cancelled, share, rows, capacity, count);
        });

    [Description("Windows in which the water on a body differs between two drainages by more than a thousandth")]
    public IO<ReadOnlyMemory<mesh_window>> Changes(MeshDrainage before, MeshDrainage after, int body)
        => Changed(before.Native, after.Native, nameof(MeshDrainage), (atlas, first, second, cancelled, share, rows, capacity, count) =>
            NativeMethods.mesh_drainage_changes_find(atlas, (mesh_drainage*)first, (mesh_drainage*)second, (uint)body, cancelled, share, rows, capacity, count));

    private IO<ReadOnlyMemory<mesh_window>> Changed(NativeResource before, NativeResource after, object subject, ChangesCall call)
        => from token in cancelToken
           from found in IO.lift(() => Native.Retained(atlas => before.Retained(first => after.Retained(second => NativeCall.Watched(token, progress: null, (cancelled, share) =>
               Listed<mesh_window>((rows, capacity, count) => call((mesh_atlas*)atlas, first, second, cancelled, share, rows, capacity, count), subject))))))
           select found;
}
