using System.Drawing;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Encoding;

namespace Rasm.Metal.PerformanceShaders;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Images {
    extension(IMTLTexture texture) {
        internal IO<MPSImage> Wrap() => use(() => new MPSImage(texture, texture.PixelFormat is MTLPixelFormat.R32Float ? 1u : 4 * texture.ArrayLength));
    }

    extension(MPSImage image) {
        internal IO<PixelExtent> Colored =>
            IO.lift(Fault.Unless(image.PixelFormat is MTLPixelFormat.RGBA32Float, ImagingReason.Unsupported, image.PixelFormat).Bind(_ => PixelExtent.Validated((int)image.Width, (int)image.Height)));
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

        internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step) =>
            from next in scope.Scratch(extent)
            from encoded in step(prior, next)
            from freed in IO.lift(() => prior.Free())
            select next;

        // --- [ENCODING]

        internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long taps = 1L) where T : unmanaged =>
            scope.Dispatch(Calls.Kernel(new PixelKernel<T>(values) { Taps = taps }), destination, inputs);

        internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, long taps = 1L) =>
            from regions in IO.lift(CommandSegments.Regions(destination.Width, destination.Height, taps, new MTLSize(1, 1, 1)))
            from encoded in IO.lift(() => {
                MPSOffset offset = kernel.Offset;
                foreach (MTLRegion region in regions) {
                    ignore(scope.Buffer.Spent(region.Size.Width * region.Size.Height * taps));
                    if (regions.Count > 1)
                        (kernel.ClipRect, kernel.Offset) = (region, new MPSOffset { X = offset.X + region.Origin.X, Y = offset.Y + region.Origin.Y, Z = offset.Z });
                    kernel.EncodeToCommandBuffer(scope.Buffer, source, destination);
                }
                return unit;
            })
            select encoded;

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, Rectangle region, Point place) => scope.Copy(source, destination, region, place, 0);

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, Rectangle region, Point place, int slice) =>
            IO.lift(() => {
                using IMTLBlitCommandEncoder blit = scope.Buffer.BlitCommandEncoder;
                blit.CopyFromTexture(
                    source.Texture, 0, 0, new MTLOrigin(region.X, region.Y, 0), new MTLSize(region.Width, region.Height, 1), destination.Texture, (nuint)slice, 0, new MTLOrigin(place.X, place.Y, 0));
                blit.EndEncoding();
                return unit;
            });

        internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => scope.Copy(source, destination, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty);
    }
}
