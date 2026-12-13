using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MpsKernelCache(IMTLDevice device) : IDisposable {
    private readonly Lock _gate = new();
    private readonly Dictionary<(Type Kind, MPSImageEdgeMode Edge), MPSKernel> _kernels = [];

    internal T Get<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create) where T : MPSKernel {
        lock (_gate) {
            if (_kernels.TryGetValue((typeof(T), edge), out MPSKernel? held))
                return (T)held;
            T made = create(device);
            if (made is MPSUnaryImageKernel unary)
                unary.EdgeMode = edge;
            _kernels[(typeof(T), edge)] = made;
            return made;
        }
    }

    internal Unit Encode(MPSUnaryImageKernel kernel, MPSCommandBuffer buffer, MPSImage source, MPSImage destination, Seq<MTLRegion> regions, long taps, Action<long> spend) {
        lock (_gate) {
            MTLRegion priorClip = kernel.ClipRect;
            MPSOffset priorOffset = kernel.Offset;
            try {
                foreach (MTLRegion region in regions) {
                    spend(region.Size.Width * region.Size.Height * taps);
                    if (regions.Count > 1)
                        (kernel.ClipRect, kernel.Offset) = (region, new MPSOffset { X = priorOffset.X + region.Origin.X, Y = priorOffset.Y + region.Origin.Y, Z = priorOffset.Z });
                    kernel.EncodeToCommandBuffer(buffer, source, destination);
                }
            } finally {
                if (regions.Count > 1)
                    (kernel.ClipRect, kernel.Offset) = (priorClip, priorOffset);
            }
        }

        return unit;
    }

    public void Dispose() {
        lock (_gate) {
            foreach (MPSKernel kernel in _kernels.Values)
                kernel.Dispose();
            _kernels.Clear();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Images {
    extension(IMTLTexture texture) {
        internal bool Supports(IMTLDevice device, MTLTextureUsage required, MTLTextureType type = MTLTextureType.k2D)
            => texture.Device.Handle == device.Handle && texture.TextureType == type && !texture.FramebufferOnly
            && texture.StorageMode is MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private
            && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(required));

        private IMTLTexture Allocation => texture.ParentTexture?.Allocation ?? texture;

        internal bool SharesStorage(IMTLTexture other) {
            IMTLTexture read = texture.Allocation;
            IMTLTexture write = other.Allocation;
            return read.Handle == write.Handle
                || (read.Buffer is { } buffer && write.Buffer?.Handle == buffer.Handle)
                || (read.IOSurface is { } surface && write.IOSurface?.SurfaceId == surface.SurfaceId && read.IOSurfacePlane == write.IOSurfacePlane)
                || (read.Heap is { } heap && write.Heap?.Handle == heap.Handle && (heap.Type is MTLHeapType.Placement || read.IsAliasable || write.IsAliasable));
        }

        internal IO<MPSImage> Wrap()
            => IO.lift(() => new MPSImage(texture, texture.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.R16Float ? 1u : 4 * texture.ArrayLength)).Owned(static image => image.Dispose());
    }

    extension<TImage>(IO<TImage> acquired) where TImage : MPSImage {
        internal IO<TImage> Owned(Action<TImage> release)
            => use(acquired.Map(image => new Lifetime<TImage>(new ReferenceCount<TImage>(image), () => release(image)))).Map(static held => held.Value);
    }

    extension(MPSImage image) {
        internal IO<PixelExtent> Colored
            => IO.lift(Fault.Unless(image.PixelFormat is MTLPixelFormat.RGBA32Float, ImagingReason.Unsupported, image.PixelFormat).Bind(_ => PixelExtent.Validated((int)image.Width, (int)image.Height)));
    }

    extension(MPSTemporaryImage image) {
        internal Unit Free() {
            if (image.ReadCount > 0)
                image.ReadCount = 0;
            return unit;
        }
    }

    extension(CommandScope scope) {

        // --- [SCRATCH]

        internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4) => scope.Temporary(extent, int.MaxValue, channels);

        internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step)
            => from next in scope.Scratch(extent)
            from encoded in step(prior, next)
            from freed in IO.lift(prior.Free)
            select next;

        // --- [ENCODING]

        internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L) where T : unmanaged
            => scope.Dispatch(ShaderCalls.Kernel(new PixelKernel<T>(values) { Taps = workUnits }), destination, inputs);

        internal IO<Unit> Dispatch(string entry, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L)
            => scope.Dispatch(new KernelDispatch(typeof(Images).Assembly, entry, Parameters.Empty) { WorkUnits = workUnits }, destination, inputs);

        internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, long workUnits = 1L)
            => from regions in IO.lift(CommandStream.Regions(destination.Width, destination.Height, workUnits, new MTLSize(1, 1, 1)))
            from encoded in IO.lift(() => scope.Encoder.MpsKernels.Encode(kernel, scope.Buffer, source, destination, regions, workUnits, spent => ignore(scope.Buffer.Spent(spent))))
            select encoded;

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, Rectangle region, Point place) => scope.Copy(source, destination, region, place, 0);

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, Rectangle region, Point place, int slice)
            => IO.lift(() => {
                using NSAutoreleasePool pool = new();
                using IMTLCommandBuffer root = scope.Buffer.RootCommandBuffer;
                return Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Copy))).Map(blit => {
                    using (blit) {
                        blit.CopyFromTexture(
                            source.Texture, 0, 0, new MTLOrigin(region.X, region.Y, 0), new MTLSize(region.Width, region.Height, 1), destination.Texture, (nuint)slice, 0, new MTLOrigin(place.X, place.Y, 0));
                        blit.EndEncoding();
                    }

                    return unit;
                });
            });

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => scope.Copy(source, destination, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty);
    }
}
