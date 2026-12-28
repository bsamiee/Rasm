using System.IO.Hashing;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Storage.Digests;

namespace Rasm.Metal.Textures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextureStorage {
    extension(IMTLTexture texture) {
        internal bool Supports(IMTLDevice device, MTLTextureUsage required, MTLTextureType type = MTLTextureType.k2D)
            => texture.Supports(device.Handle, required, type);

        internal bool Supports(NativeHandle device, MTLTextureUsage required, MTLTextureType type = MTLTextureType.k2D)
            => texture.Device.Handle == device && texture.TextureType == type && (!texture.FramebufferOnly || required is MTLTextureUsage.RenderTarget)
            && texture.StorageMode is MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private
            && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(required));

        internal bool Drawn => texture.Usage.HasFlag(MTLTextureUsage.RenderTarget) && !texture.Usage.HasFlag(MTLTextureUsage.ShaderWrite);

        internal MTLSize DispatchSize => new((nint)texture.Width, (nint)texture.Height, (nint)nuint.Max(texture.Depth, texture.ArrayLength));

        private IMTLTexture Allocation => texture.ParentTexture?.Allocation ?? texture;

        internal bool SharesStorage(IMTLTexture other) {
            IMTLTexture read = texture.Allocation;
            IMTLTexture write = other.Allocation;
            IMTLBuffer? readBuffer = read.Buffer;
            IMTLBuffer? writeBuffer = write.Buffer;
            return read.Handle == write.Handle
                || (readBuffer is { } buffer && writeBuffer?.Handle == buffer.Handle
                    ? read is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                        || write is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                        || Overlaps(read.BufferOffset, read.BufferBytesPerRow * read.Height, write.BufferOffset, write.BufferBytesPerRow * write.Height)
                    : HeapOverlaps((IMTLResource?)readBuffer ?? read, (IMTLResource?)writeBuffer ?? write))
                || (read.IOSurface is { } surface && write.IOSurface?.SurfaceId == surface.SurfaceId && read.IOSurfacePlane == write.IOSurfacePlane);
        }
    }

    extension(IMTLResource resource) {
        internal bool SharesMemory(IMTLResource other)
            => (resource, other) switch {
                (IMTLTexture read, IMTLTexture write) => read.SharesStorage(write),
                _ => resource.Handle == other.Handle || HeapOverlaps(resource, other),
            };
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

    private static bool HeapOverlaps(IMTLResource read, IMTLResource write)
        => read.Heap is { } heap && write.Heap?.Handle == heap.Handle
            && (heap.Type is MTLHeapType.Placement
                ? Overlaps(read.HeapOffset, read.AllocatedSize, write.HeapOffset, write.AllocatedSize)
                : read.IsAliasable || write.IsAliasable);

    private static bool Overlaps(nuint first, nuint firstLength, nuint second, nuint secondLength)
        => firstLength is 0 || secondLength is 0 || (first <= second ? second - first < firstLength : first - second < secondLength);

    extension(MPSImage image) {
        internal Fin<PixelExtent> Dimensions => PixelExtent.Validated((int)image.Width, (int)image.Height);

        internal IO<PixelExtent> Colored
            => IO.lift(Fault.Unless(image.PixelFormat is MTLPixelFormat.RGBA32Float, ImagingReason.Unsupported, image.PixelFormat)
                .Bind(_ => image.Dimensions));
    }

    extension(MPSTemporaryImage image) {
        internal Unit Free() => image.ReadCount > 0 ? ignore(image.ReadCount = 0) : unit;
    }
}
