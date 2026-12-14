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
    private readonly Dictionary<(Type Kind, MPSImageEdgeMode Edge, PixelExtent? Window, bool Configured), MPSUnaryImageKernel> _kernels = [];

    internal Unit Encode<T>(CommandStream buffer, MPSImageEdgeMode edge, PixelExtent? window, Func<IMTLDevice, T> create, Action<T>? configured, MPSImage source, MPSImage destination, Seq<MTLRegion> regions, long taps) where T : MPSUnaryImageKernel {
        lock (_gate) {
            (Type, MPSImageEdgeMode, PixelExtent?, bool) key = (typeof(T), edge, window, configured is not null);
            T kernel = (T)(_kernels.GetValueOrDefault(key) ?? (_kernels[key] = create(device)));
            kernel.EdgeMode = edge;
            configured?.Invoke(kernel);
            return kernel.Encoded(buffer, source, destination, regions, taps);
        }
    }

    public void Dispose() {
        lock (_gate) {
            _kernels.Values.AsIterable().Iter(static kernel => kernel.Dispose());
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
            => use(() => new MPSImage(texture, texture.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.R16Float ? 1u : 4 * texture.ArrayLength));
    }

    extension(MPSUnaryImageKernel kernel) {
        internal Unit Encoded(CommandStream buffer, MPSImage source, MPSImage destination, Seq<MTLRegion> regions, long taps) {
            (MTLRegion clip, MPSOffset offset) = (kernel.ClipRect, kernel.Offset);
            try {
                return regions.Iter(region => {
                    (kernel.ClipRect, kernel.Offset) = regions.Count > 1
                        ? (region, new MPSOffset { X = offset.X + region.Origin.X, Y = offset.Y + region.Origin.Y, Z = offset.Z })
                        : (clip, offset);
                    buffer.Spent(region.Size.Width * region.Size.Height * taps);
                    kernel.EncodeToCommandBuffer(buffer, source, destination);
                });
            } finally {
                (kernel.ClipRect, kernel.Offset) = (clip, offset);
            }
        }
    }

    extension(MPSImage image) {
        internal IO<PixelExtent> Colored
            => IO.lift(Fault.Unless(image.PixelFormat is MTLPixelFormat.RGBA32Float, ImagingReason.Unsupported, image.PixelFormat).Bind(_ => PixelExtent.Validated((int)image.Width, (int)image.Height)));
    }

    extension(MPSTemporaryImage image) {
        internal Unit Free() => image.ReadCount > 0 ? ignore(image.ReadCount = 0) : unit;
    }

    extension(CommandScope scope) {

        // --- [SCRATCH]

        internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4)
            => scope.Temporary(extent, int.MaxValue, channels).Bind(static image => use(() => image, static held => IO.lift(held.Free)));

        internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step)
            => from next in scope.Scratch(extent)
               from encoded in step(prior, next)
               from freed in IO.lift(prior.Free)
               select next;

        // --- [ENCODING]

        internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L) where T : unmanaged
            => scope.Dispatch(ShaderCalls.Kernel(new PixelKernel<T>(values) { Taps = workUnits }), destination, inputs);

        internal IO<Unit> Dispatch(string entry, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L)
            => scope.Dispatch(new KernelDispatch(typeof(Images).Assembly, entry, Parameters.NoArguments) { WorkUnits = workUnits }, destination, inputs);

        internal IO<Unit> Encode<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination, PixelExtent? window = null, Action<T>? configured = null) where T : MPSUnaryImageKernel {
            long taps = window is null ? 1L : (long)window.Width * window.Height;
            return Tiled(destination, taps).Map(regions =>
                scope.Encoder.MpsKernels.Encode(scope.Buffer, edge, window, create, configured, source, destination, regions, taps));
        }

        internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, long taps)
            => Tiled(destination, taps).Map(regions => kernel.Encoded(scope.Buffer, source, destination, regions, taps));

        // --- [COPIES]

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => scope.Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

        internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
            => IO.lift(() => {
                using NSAutoreleasePool pool = new();
                using IMTLCommandBuffer root = scope.Buffer.RootCommandBuffer;
                return Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Copy))).Map(blit => {
                    using (blit) {
                        parts.Iter(part => blit.CopyFromTexture(
                            part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
                            destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0)));
                        blit.EndEncoding();
                    }

                    return unit;
                });
            });
    }

    private static IO<Seq<MTLRegion>> Tiled(MPSImage destination, long taps) => IO.lift(CommandStream.Regions(destination.Width, destination.Height, taps, new MTLSize(1, 1, 1)));
}
