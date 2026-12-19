using BitFaster.Caching.Lru;
using Metal;
using MetalPerformanceShaders;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MpsKernelCache(IMTLDevice device) : IDisposable {
    private readonly Lock _gate = new();
    private readonly ClassicLru<(Type Kind, MPSImageEdgeMode Edge, object Parameters), MPSUnaryImageKernel> _kernels = new(32);

    internal Unit Encode<T, TParameters>(
        CommandStream buffer, MPSImageEdgeMode edge, TParameters parameters, Func<IMTLDevice, TParameters, T> create, MPSImage source, MPSImage destination,
        Seq<MTLRegion> regions, long taps) where T : MPSUnaryImageKernel where TParameters : notnull {
        lock (_gate) {
            MPSUnaryImageKernel kernel = _kernels.GetOrAdd((typeof(T), edge, parameters), static (key, factory) => {
                MPSUnaryImageKernel made = factory.Create(factory.Device, factory.Parameters);
                made.EdgeMode = key.Edge;
                return made;
            }, (Create: create, Device: device, Parameters: parameters));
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
