using System.Drawing;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MeshAtlas : IDisposable {
    internal NativeResource Native { get; }

    public Size Size { get; }

    public UnitsNet.Length Pitch { get; }

    internal MeshAtlas(nint atlas, Size size, UnitsNet.Length pitch) {
        Native = new(atlas, static address => NativeMethods.mesh_atlas_destroy((mesh_atlas*)address));
        Size = size;
        Pitch = pitch;
    }

    public void Dispose() => Native.Dispose();

    public Rectangle Whole => new(Point.Empty, Size);

    // --- [BORDERS]

    public IO<(ReadOnlyMemory<mesh_continuation> Continuations, ReadOnlyMemory<uint> Mutual)> Continuations(
        Option<Rectangle> window = default, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => {
            Rectangle part = window.IfNone(Whole);
            (mesh_continuation[] next, uint[] mutual, nuint[] found) = (Rows<mesh_continuation>(part.Count), Rows<uint>(part.Count), Rows<nuint>(1));
            return Checked(NativeMethods.mesh_atlas_continue((mesh_atlas*)atlas, &part, cancelled, share, First(next), First(mutual), (nuint)next.Length, First(found)), nameof(Continuations))
                .Map(_ => ((ReadOnlyMemory<mesh_continuation>)next.AsMemory(0, (int)found[0]), (ReadOnlyMemory<uint>)mutual.AsMemory(0, (int)found[0])));
        });

    // --- [CHANGES]

    public IO<ReadOnlyMemory<Rectangle>> Changes(MeshScene before, MeshScene after, int body, MeshOpenness openness, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<Rectangle>(openness, (rows, capacity, count) => {
            mesh_openness stated = openness.Parameters();
            return NativeMethods.mesh_openness_changes_find(
                (mesh_atlas*)atlas, (mesh_scene*)first, (mesh_scene*)second, (uint)body, &stated, cancelled, share, rows, capacity, count);
        }))));

    public IO<ReadOnlyMemory<Rectangle>> Changes(MeshDrainage before, MeshDrainage after, int body, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<Rectangle>(nameof(MeshDrainage), (rows, capacity, count) =>
            NativeMethods.mesh_drainage_changes_find((mesh_atlas*)atlas, (mesh_drainage*)first, (mesh_drainage*)second, (uint)body, cancelled, share, rows, capacity, count)))));
}
