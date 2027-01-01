using System.IO.Hashing;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Storage.Digests;

namespace Rasm.Metal.Textures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextureStorage {
    extension(IMTLTexture texture) {
        internal bool Supports(IMTLDevice device, MTLTextureUsage required, MTLTextureType type = MTLTextureType.k2D)
            => texture.Device.Handle == device.Handle && texture.TextureType == type && (!texture.FramebufferOnly || required is MTLTextureUsage.RenderTarget)
            && texture.StorageMode is MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private
            && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(required));

        internal bool Drawn => texture.FramebufferOnly || (texture.Usage & (MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderWrite)) is MTLTextureUsage.RenderTarget;

        internal bool Presentable => texture.PixelFormat is MTLPixelFormat.RGBA32Float or MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA8Unorm or MTLPixelFormat.BGRA8Unorm;

        internal bool Writable(IMTLDevice device, MTLTextureType type = MTLTextureType.k2D)
            => texture.Drawn ? texture.Supports(device, MTLTextureUsage.RenderTarget, type) : texture.Presentable && texture.Supports(device, MTLTextureUsage.ShaderWrite, type);

        internal Fin<PixelExtent> Dimensions => PixelExtent.Validated((int)texture.Width, (int)texture.Height);

        internal MTLSize DispatchSize => new((nint)texture.Width, (nint)texture.Height, (nint)nuint.Max(texture.Depth, texture.ArrayLength));

        internal IO<IMTLTexture> Viewed(MTLTextureType type, int slice, object? subject = null)
            => use(IO.lift(() => Optional(texture.CreateTextureView(texture.PixelFormat, type, new NSRange(0, 1), new NSRange(slice, 1)))
                .ToFin(Fault.Of(MetalReason.Refused, subject ?? (texture.PixelFormat, texture.ArrayLength, slice)))));

        private IMTLTexture Allocation => texture.ParentTexture?.Allocation ?? texture;
    }

    extension(IMTLResource resource) {
        internal bool SharesMemory(IMTLResource other) {
            IMTLTexture? read = (resource as IMTLTexture)?.Allocation;
            IMTLTexture? write = (other as IMTLTexture)?.Allocation;
            IMTLResource first = (IMTLResource?)read?.Buffer ?? read ?? resource;
            IMTLResource second = (IMTLResource?)write?.Buffer ?? write ?? other;
            return (first.Handle == second.Handle
                ? read is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                    || write is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                    || Overlaps(read.BufferOffset, read.BufferBytesPerRow * read.Height, write.BufferOffset, write.BufferBytesPerRow * write.Height)
                : first.Heap is { } heap && second.Heap?.Handle == heap.Handle
                    && (heap.Type is MTLHeapType.Placement
                        ? Overlaps(first.HeapOffset, first.AllocatedSize, second.HeapOffset, second.AllocatedSize)
                        : first.IsAliasable || second.IsAliasable))
                || (read?.IOSurface is { } surface && write?.IOSurface is { } target && surface.SurfaceId == target.SurfaceId && read.IOSurfacePlane == write.IOSurfacePlane);
        }
    }

    extension(IGpuResource resource) {
        internal UInt128 Identity
            => resource.Version.IfNone(() => new XxHash128().Integer((long)(nint)(resource switch {
                TextureLease lease => lease.Texture.Handle,
                BufferLease lease => lease.Buffer.Handle,
                _ => default,
            })).GetCurrentHashAsUInt128());

        internal Fin<IMTLTexture> Texture(CommandResources resources)
            => resource is TextureLease lease
                ? lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(kept => resources.Hold(kept).Texture)
                : Fault.Of(ImagingReason.Unsupported, resource.GetType());

        internal Fin<IMTLBuffer> Buffer(CommandResources resources)
            => resource is BufferLease lease
                ? lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Length)).Map(kept => resources.Hold(kept).Buffer)
                : Fault.Of(ImagingReason.Unsupported, resource.GetType());
    }

    private static bool Overlaps(nuint first, nuint firstLength, nuint second, nuint secondLength)
        => firstLength is 0 || secondLength is 0 || (first <= second ? second - first < firstLength : first - second < secondLength);

    extension(MPSImage image) {
        internal Fin<PixelExtent> Dimensions => PixelExtent.Validated((int)image.Width, (int)image.Height);
    }

    extension(MPSTemporaryImage image) {
        internal Unit Free() => image.ReadCount > 0 ? ignore(image.ReadCount = 0) : unit;
    }
}
