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

    public Rectangle Whole => new(Point.Empty, Size);

    internal Fin<int> Count(Rectangle window)
        => Fault.Unless(window is { Width: >= 0, Height: >= 0 } && Whole.Contains(window), MeshReason.Invalid, window)
            .Bind(_ => Fault.Ensure((long)window.Width * window.Height, static count => count <= System.Array.MaxLength, MeshReason.OutOfMemory))
            .Map(static count => (int)count);

    public IO<(ReadOnlyMemory<mesh_continuation> Continuations, ReadOnlyMemory<uint> Mutual)> Continuations(
        Option<Rectangle> window = default, bool mutual = false, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => {
            Rectangle part = window.IfNone(Whole);
            uint[] pairs = [];
            return Count(part).Bind(most => Listed<mesh_continuation>(nameof(Continuations), (rows, capacity, count) => {
                Rectangle stated = part;
                pairs = Rows<uint>((int)capacity, mutual);
                return NativeMethods.mesh_atlas_continue((mesh_atlas*)atlas, &stated, cancelled, share, rows, First(pairs), capacity, count);
            }, most)).Map(rows => (rows, (ReadOnlyMemory<uint>)pairs.AsMemory(0, mutual ? rows.Length : 0)));
        });

    public IO<ReadOnlyMemory<Rectangle>> Changes(MeshScene before, MeshScene after, uint beforeBody, uint afterBody, MeshOpenness openness, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<Rectangle>(openness, (rows, capacity, count) => {
            mesh_openness stated = openness.Parameters();
            return NativeMethods.mesh_openness_changes_find(
                (mesh_atlas*)atlas, (mesh_scene*)first, (mesh_scene*)second, beforeBody, afterBody, &stated, cancelled, share, rows, capacity, count);
        }))));

    public IO<ReadOnlyMemory<Rectangle>> Changes(MeshDrainage before, MeshDrainage after, uint beforeBody, uint afterBody, Option<IProgress<double>> progress = default)
        => Native.Walked(progress, (atlas, cancelled, share) => before.Native.Retained(first => after.Native.Retained(second => Listed<Rectangle>(nameof(MeshDrainage), (rows, capacity, count) =>
            NativeMethods.mesh_drainage_changes_find((mesh_atlas*)atlas, (mesh_drainage*)first, (mesh_drainage*)second, beforeBody, afterBody, cancelled, share, rows, capacity, count)))));

    public void Dispose() => Native.Dispose();
}
