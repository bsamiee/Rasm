using System.Buffers;
using System.ComponentModel;
using System.Numerics;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Water for rain of unit depth on open ground. Runoff is the volume that crosses a meter of width to the right and down the texture, arriving the depth that lands, and splash the depth thrown there by "
    + "drops landing nearby")]
public sealed record MeshWater(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Splash);

[Description("Rain followed over every body of a scene, for any tile of any of them")]
public sealed unsafe class MeshDrainage : MeshHandle {
    internal MeshDrainage(nint drainage) : base(drainage) { }

    private protected override void Destroy(nint value) => NativeMethods.mesh_drainage_destroy((mesh_drainage*)value);

    public IO<MeshWater> Water(ReadOnlyMemory<mesh_site> sites)
        => IO.lift(() => {
            (Vector2[] runoff, float[] arriving, float[] splash) = (Rows<Vector2>(sites.Length), Rows<float>(sites.Length), Rows<float>(sites.Length));
            using MemoryHandle pinned = sites.Pin();
            mesh_site* first = (mesh_site*)pinned.Pointer;
            return Retained(held => Checked(
                    NativeMethods.mesh_drainage_measure((mesh_drainage*)held, first, (nuint)sites.Length, First(runoff), First(arriving), First(splash)), nameof(MeshWater)))
                .Map(_ => new MeshWater(runoff, arriving, splash));
        });
}
