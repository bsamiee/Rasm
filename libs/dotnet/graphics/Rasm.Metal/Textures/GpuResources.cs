using System.ComponentModel;
using System.IO.Hashing;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record HeldTexture(IMTLTexture Texture, Option<UInt128> Version) : IGpuResource;

internal sealed record HeldBuffer(IMTLBuffer Buffer, Option<UInt128> Version) : IGpuResource;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GpuResources {
    extension(IMTLTexture texture) {
        [Description("This texture for a kernel or a picture, two- or three-dimensional and in any format the shader reads. It stays its caller's to keep")]
        public IGpuResource Resource(Option<UInt128> version = default) => new HeldTexture(texture, version);
    }

    extension(IMTLBuffer buffer) {
        [Description("This buffer for a kernel, which stays its caller's to keep")]
        public IGpuResource Resource(Option<UInt128> version = default) => new HeldBuffer(buffer, version);
    }

    extension(IGpuResource resource) {
        internal UInt128 Identity
            => resource.Version.IfNone(() => new XxHash128().Integer((long)(nint)(resource switch {
                HeldTexture held => held.Texture.Handle,
                HeldBuffer held => held.Buffer.Handle,
                TextureLease lease => lease.Texture.Handle,
                BufferLease lease => lease.Buffer.Handle,
                _ => default,
            })).GetCurrentHashAsUInt128());

        internal Fin<IMTLTexture> Texture(CommandResources resources)
            => resource switch {
                HeldTexture held => Fin.Succ(held.Texture),
                TextureLease lease => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(kept => resources.Hold(kept).Texture),
                _ => Fault.Of(ImagingReason.Unsupported, resource.GetType()),
            };

        internal Fin<IMTLBuffer> Buffer(CommandResources resources)
            => resource switch {
                HeldBuffer held => Fin.Succ(held.Buffer),
                BufferLease lease => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Length)).Map(kept => resources.Hold(kept).Buffer),
                _ => Fault.Of(ImagingReason.Unsupported, resource.GetType()),
            };
    }
}
