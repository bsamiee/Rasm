using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Materials.Forming;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
public sealed class MetalTexture(TextureLease lease) : SurfaceTexture(lease.Shape.Extent) {
    public TextureLease Lease => lease;

    public static MetalTexture Lent(IMTLTexture texture) => new(TextureLease.Lent(texture));

    public override Span2D<T> Texels<T>() => lease.Texels<T>();

    public override Option<SurfaceTexture> Retain() => lease.Retain().Map<SurfaceTexture>(static held => new MetalTexture(held));

    internal override Unit Detached() => ignore(lease.Detached());

    private protected override void Release() => lease.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
public static class MaterialRasterCommands {
    extension(MaterialRaster raster) {
        public IO<Unit> Encode(IMTLCommandBuffer commands, MaterialWindow window)
            => from library in IO.lift(Optional(raster.Library as MetalMaterials).ToFin(Fault.Of(MaterialReason.Unsupported, nameof(IMTLCommandBuffer))))
               from fits in IO.lift(library.Compatible(commands.Device))
               from recorded in raster.Recorded(commands.Handle, window, picture => ignore((picture as MetalTexture)?.Lease.UsedBy(new GpuCommands(commands))))
               select recorded;
    }
}
