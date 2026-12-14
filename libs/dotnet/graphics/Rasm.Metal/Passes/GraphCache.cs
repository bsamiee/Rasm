using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TensorImage(PixelExtent Extent, int Channels) {
    internal int[] Shape => [1, Extent.Height, Extent.Width, Channels];

    internal bool Holds(MPSImage image)
        => ((int)image.Width, (int)image.Height, (int)image.FeatureChannels, image.PixelFormat) == (Extent.Width, Extent.Height, Channels, Channels is 1 ? MTLPixelFormat.R32Float : MTLPixelFormat.RGBA32Float);
}

internal abstract record GraphPass {
    private const long OperationsPerTexel = 1L << 4;

    internal abstract Seq<TensorImage> Feeds { get; }
    internal abstract Seq<TensorImage> Targets { get; }

    internal long WorkUnits => OperationsPerTexel * (Feeds + Targets).Sum(static image => (long)image.Extent.Width * image.Extent.Height);

    internal abstract Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds);
}

internal sealed record Executable(MPSGraphExecutable Compiled, Seq<TensorImage> Feeds, Seq<int> FeedOrder, Seq<TensorImage> Targets, Seq<int> TargetOrder, long WorkUnits) : IDisposable {
    internal Fin<(Seq<MPSImage> Feeds, Seq<MPSImage> Targets)> Bound(Seq<MPSImage> feeds, Seq<MPSImage> targets)
        => (Ordered(Feeds, FeedOrder, feeds), Ordered(Targets, TargetOrder, targets)).Apply(static (read, written) => (read, written)).As();

    private static Fin<Seq<MPSImage>> Ordered(Seq<TensorImage> stated, Seq<int> order, Seq<MPSImage> images)
        => from counted in Fault.Unless(stated.Count == images.Count, MetalReason.Mismatch, (stated.Count, images.Count))
           from held in stated.Zip(images).Traverse(static entry => Fault.Unless(entry.First.Holds(entry.Second), MetalReason.Mismatch, (entry.First, entry.Second.PixelFormat, entry.Second.Width, entry.Second.Height))).As()
           select order.Map(at => images[at]).Strict();

    public void Dispose() => Compiled.Dispose();
}

internal sealed record Margins(int Left, int Top, int Right, int Bottom) {
    internal int[] Before => [0, Top, Left, 0];
    internal int[] After => [0, Bottom, Right, 0];
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GraphCache(IMTLDevice device) : IDisposable {
    private readonly MPSGraphDevice _target = MPSGraphDevice.Create(device);
    private readonly IScopedCache<GraphPass, Executable> _cache = new ConcurrentLruBuilder<GraphPass, Executable>().WithCapacity(64).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [CACHE]

    internal Fin<Lifetime<Executable>> Cached(GraphPass pass) => PipelineCache.Cached(_cache, pass, Compile);

    // --- [COMPILATION]

    private Fin<Executable> Compile(GraphPass pass) {
        using NSAutoreleasePool pool = new();
        using MPSGraph graph = MPSGraph.Create();
        (Seq<TensorImage> inputs, Seq<TensorImage> outputs) = (pass.Feeds.Strict(), pass.Targets.Strict());
        Seq<MPSGraphTensor> feeds = inputs.Map(feed => graph.Placeholder(feed.Shape, MPSDataType.Float32, name: null)).Strict();
        Seq<MPSGraphTensor> targets = pass.Build(graph, feeds).Strict();
        MPSGraphExecutable compiled = Compiled(graph, inputs, feeds, targets);
        return Try.lift(() => (Ordered(compiled.FeedTensors, feeds), Ordered(compiled.TargetTensors, targets))
            .Apply((feedOrder, targetOrder) => new Executable(compiled, inputs, feedOrder, outputs, targetOrder, pass.WorkUnits)).As()
            .ToFin(Fault.Of(MetalReason.Refused, pass))).Run().MapFail(error => {
                compiled.Dispose();
                return error;
            });
    }

    private MPSGraphExecutable Compiled(MPSGraph graph, Seq<TensorImage> inputs, Seq<MPSGraphTensor> feeds, Seq<MPSGraphTensor> targets) {
        Seq<MPSGraphShapedType> types = inputs.Map(static feed => new MPSGraphShapedType(feed.Shape, MPSDataType.Float32)).Strict();
        try {
            using NSDictionary<MPSGraphTensor, MPSGraphShapedType> shapes = NSDictionary<MPSGraphTensor, MPSGraphShapedType>.FromObjectsAndKeys([.. types], [.. feeds]);
            using MPSGraphCompilationDescriptor descriptor = new() { OptimizationLevel = MPSGraphOptimization.Level1, WaitForCompilationCompletion = true };
            return graph.Compile(_target, shapes, [.. targets], targetOperations: null, descriptor);
        } finally {
            types.Iter(static type => type.Dispose());
        }
    }

    internal static Option<Seq<int>> Ordered(MPSGraphTensor[]? compiled, Seq<MPSGraphTensor> stated)
        => compiled is { Length: var count } && count == stated.Count
            && stated.Map(static (tensor, index) => (tensor.Handle, index)).ToHashMap() is var indices && indices.Count == count
                ? toSeq(compiled).TraverseM(tensor => indices.Find(tensor.Handle)).As()
                    .Map(static order => order.Strict()).Filter(order => order.ToHashSet().Count == count)
                : None;

    // --- [RELEASE]

    public void Dispose() {
        _cache.Clear();
        _target.Dispose();
    }
}
