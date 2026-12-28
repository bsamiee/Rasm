using BitFaster.Caching;
using Metal;
using MetalPerformanceShaders;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class HeldResource<T>(Func<Fin<T>> create) : IDisposable where T : IDisposable {
    private readonly Lock _gate = new();
    private Option<Fin<T>> _held;

    internal Fin<T> Value {
        get {
            lock (_gate)
                return _held.IfNone(() => {
                    Fin<T> opened = create();
                    opened.IfSucc(_ => _held = Some(opened));
                    return opened;
                });
        }
    }

    public void Dispose() {
        Option<Fin<T>> held;
        lock (_gate) {
            held = _held;
            _held = Some(Fin.Fail<T>(Error.New(new ObjectDisposedException(typeof(T).Name))));
        }

        held.Iter(static opened => opened.IfSucc(static resource => resource.Dispose()));
    }
}

internal sealed class MpsKernelCache(IMTLDevice device) : IDisposable {
    private readonly IScopedCache<(Type Kind, MPSImageEdgeMode Edge), MPSUnaryImageKernel> _kernels =
        PipelineCache.Scoped<(Type, MPSImageEdgeMode), MPSUnaryImageKernel>(32);

    internal Unit Encode<T>(CommandStream buffer, MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination) where T : MPSUnaryImageKernel {
        using Lifetime<MPSUnaryImageKernel> template = _kernels.ScopedGetOrAdd((typeof(T), edge), static (key, factory) => {
            MPSUnaryImageKernel made = factory.Create(factory.Device);
            made.EdgeMode = key.Edge;
            return new Scoped<MPSUnaryImageKernel>(made);
        }, (Create: create, Device: device));
        using MPSUnaryImageKernel kernel = (MPSUnaryImageKernel)template.Value.Copy(zone: null);
        return Encoded(kernel, buffer, new WorkKey(typeof(T).Name, 0), source, destination);
    }

    internal static Unit Encoded(MPSUnaryImageKernel kernel, CommandStream buffer, WorkKey work, MPSImage source, MPSImage destination) {
        Seq<MTLRegion> regions = buffer.Regions(work, destination.Width, destination.Height, new MTLSize(1, 1, 1));
        return regions.Count <= 1 || kernel is MPSImageTranspose or MPSImageScale or MPSImageReduceUnary
            ? Encode((nint)destination.Width, (nint)destination.Height) : Tiled();

        Unit Tiled() {
            (MTLRegion clip, MPSOffset offset) = (kernel.ClipRect, kernel.Offset);
            _ = source is MPSTemporaryImage image ? image.ReadCount += (nuint)(regions.Count - 1) : 0;
            try {
                return regions.Iter(region => {
                    kernel.ClipRect = region;
                    kernel.Offset = new MPSOffset { X = offset.X + region.Origin.X, Y = offset.Y + region.Origin.Y, Z = offset.Z };
                    _ = Encode(region.Size.Width, region.Size.Height);
                });
            } finally {
                (kernel.ClipRect, kernel.Offset) = (clip, offset);
            }
        }

        Unit Encode(nint width, nint height) {
            buffer.Spent(work, (double)width * height);
            kernel.EncodeToCommandBuffer(buffer, source, destination);
            return unit;
        }
    }

    public void Dispose() => _kernels.Clear();
}
