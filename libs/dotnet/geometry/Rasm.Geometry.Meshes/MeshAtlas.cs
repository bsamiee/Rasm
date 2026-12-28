using System.ComponentModel;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One texture tile of a shape as a raster, its rows from the top, to be measured as MeshPlaces.Texels")]
public sealed unsafe class MeshAtlas : IDisposable {
    internal NativeResource Native { get; }

    public mesh_raster Raster { get; }

    public float Pitch { get; }

    internal MeshAtlas(nint atlas, mesh_raster raster, float pitch) {
        Native = new(atlas, static address => NativeMethods.mesh_atlas_destroy((mesh_atlas*)address));
        Raster = raster;
        Pitch = pitch;
    }

    public void Dispose() => Native.Dispose();

    public mesh_window Whole => new() { width = Raster.width, height = Raster.height };

    // --- [SITES]

    [Description("Site on one body of the shape under each texel, and its chart from 1, 0 where no chart lies. The top bit is set for a chart that lies mirrored over the shape. "
        + "Texels within reach past a border take the site the surface goes on at, with a coverage of -1")]
    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts)> Sites(int body, Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => {
            mesh_window part = window.IfNone(Whole);
            (mesh_site[] sites, uint[] charts) = (Rows<mesh_site>(part.Count), Rows<uint>(part.Count));
            return Checked(NativeMethods.mesh_atlas_sites_read((mesh_atlas*)atlas, &part, (uint)body, cancelled, share, First(sites), First(charts)), nameof(Sites))
                .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<uint>)charts));
        });

    [Description("Texel that holds the surface where it goes on, a row for each texel within reach past a border, with a bit for each of its 8 neighbors that the texel there leads back to")]
    public IO<(ReadOnlyMemory<mesh_continuation> Continuations, ReadOnlyMemory<uint> Mutual)> Continuations(
        Option<mesh_window> window = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => {
            mesh_window part = window.IfNone(Whole);
            (mesh_continuation[] next, uint[] mutual, nuint[] found) = (Rows<mesh_continuation>(part.Count), Rows<uint>(part.Count), Rows<nuint>(1));
            return Checked(NativeMethods.mesh_atlas_continue((mesh_atlas*)atlas, &part, cancelled, share, First(next), First(mutual), (nuint)next.Length, First(found)), nameof(Continuations))
                .Map(_ => ((ReadOnlyMemory<mesh_continuation>)next.AsMemory(0, (int)found[0]), (ReadOnlyMemory<uint>)mutual.AsMemory(0, (int)found[0])));
        });

    // --- [CHANGES]

    [Description("Windows to measure again in the second scene, as bodies that differ between the two change nothing beyond the error elsewhere")]
    public IO<ReadOnlyMemory<mesh_window>> Changes(MeshScene before, MeshScene after, int body, mesh_openness openness, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<mesh_window>(openness, (rows, capacity, count) => {
            mesh_openness stated = openness;
            return NativeMethods.mesh_openness_changes_find(
                (mesh_atlas*)atlas, (mesh_scene*)first, (mesh_scene*)second, (uint)body, &stated, cancelled, share, rows, capacity, count);
        }))));

    [Description("Windows in which the water on a body differs between two drainages by more than a thousandth")]
    public IO<ReadOnlyMemory<mesh_window>> Changes(MeshDrainage before, MeshDrainage after, int body, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<mesh_window>(nameof(MeshDrainage), (rows, capacity, count) =>
            NativeMethods.mesh_drainage_changes_find((mesh_atlas*)atlas, (mesh_drainage*)first, (mesh_drainage*)second, (uint)body, cancelled, share, rows, capacity, count)))));
}
