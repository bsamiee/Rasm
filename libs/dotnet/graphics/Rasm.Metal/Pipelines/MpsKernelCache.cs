using BitFaster.Caching.Lru;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MpsKernelCache(IMTLDevice device) : IDisposable {
    private readonly Lock _gate = new();
    private readonly ClassicLru<(Type Kind, MPSImageEdgeMode Edge, PixelExtent? Window), MPSUnaryImageKernel> _kernels = new(32);

    internal Unit Encode<T>(
        CommandStream buffer, MPSImageEdgeMode edge, PixelExtent? window, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination, Seq<MTLRegion> regions, long taps)
        where T : MPSUnaryImageKernel {
        lock (_gate) {
            MPSUnaryImageKernel kernel = _kernels.GetOrAdd((typeof(T), edge, window), static (key, factory) => {
                MPSUnaryImageKernel made = factory.Create(factory.Device);
                made.EdgeMode = key.Edge;
                return made;
            }, (Create: create, Device: device));
            return Encoded(kernel, buffer, source, destination, regions, taps);
        }
    }

    internal static Unit Encoded(MPSUnaryImageKernel kernel, CommandStream buffer, MPSImage source, MPSImage destination, Seq<MTLRegion> regions, long taps) {
        (MTLRegion clip, MPSOffset offset) = (kernel.ClipRect, kernel.Offset);
        bool tiled = regions.Count > 1;
        try {
            return regions.Iter(region => {
                (kernel.ClipRect, kernel.Offset) = tiled
                    ? (region, new MPSOffset { X = offset.X + region.Origin.X, Y = offset.Y + region.Origin.Y, Z = offset.Z })
                    : (clip, offset);
                buffer.Spent(region.Size.Width * region.Size.Height * taps);
                kernel.EncodeToCommandBuffer(buffer, source, destination);
            });
        } finally {
            (kernel.ClipRect, kernel.Offset) = (clip, offset);
        }
    }

    public void Dispose() {
        lock (_gate)
            _kernels.Clear();
    }
}
