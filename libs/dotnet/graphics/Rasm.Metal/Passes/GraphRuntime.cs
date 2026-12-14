using System.Collections.Generic;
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

    internal long WorkUnits => OperationsPerTexel * (Feeds + Targets).Fold(0L, static (texels, image) => texels + ((long)image.Extent.Width * image.Extent.Height));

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
        using NSDictionary<MPSGraphTensor, MPSGraphShapedType> shapes = NSDictionary<MPSGraphTensor, MPSGraphShapedType>.FromObjectsAndKeys(
            [.. inputs.Map(static feed => new MPSGraphShapedType(feed.Shape, MPSDataType.Float32))], [.. feeds]);
        using MPSGraphCompilationDescriptor descriptor = new() { OptimizationLevel = MPSGraphOptimization.Level1, WaitForCompilationCompletion = true };
        MPSGraphExecutable compiled = graph.Compile(_target, shapes, [.. targets], targetOperations: null, descriptor);
        return Try.lift(() => (Ordered(compiled.FeedTensors, feeds), Ordered(compiled.TargetTensors, targets))
            .Apply((feedOrder, targetOrder) => new Executable(compiled, inputs, feedOrder, outputs, targetOrder, pass.WorkUnits)).As()
            .ToFin(Fault.Of(MetalReason.Refused, pass))).Run().MapFail(error => {
                compiled.Dispose();
                return error;
            });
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tensors {
    extension(CommandScope scope) {

        // --- [ENCODING]

        internal IO<Unit> Execute(GraphPass pass, Seq<MPSImage> feeds, Seq<MPSImage> targets)
            => (from executable in use(IO.lift(() => scope.Encoder.Graphs.Cached(pass)))
                from bound in IO.lift(() => executable.Value.Bound(feeds, targets))
                from inputs in Data(bound.Feeds)
                from outputs in Data(bound.Targets)
                from encoded in IO.lift(() => {
                    using NSAutoreleasePool pool = new();
                    scope.Buffer.Spent(executable.Value.WorkUnits);
                    toSeq(executable.Value.Compiled.Encode(scope.Buffer, [.. inputs], [.. outputs], executionDescriptor: null))
                        .Filter(result => !outputs.Exists(output => ReferenceEquals(output, result))).Iter(static result => result.Dispose());
                })
                select unit).Bracket();
    }

    private static IO<Seq<MPSGraphTensorData>> Data(Seq<MPSImage> images)
        => images.TraverseM(static image =>
            from batch in image.Texture.Wrap().Bind(static view => use(() => NSArray<MPSImage>.FromNSObjects(view)))
            from data in use(() => new MPSGraphTensorData(batch))
            select data).As();

    extension(MPSGraph graph) {

        // --- [VALUES]

        internal MPSGraphTensor Scalar(double value) => graph.Constant(value, MPSDataType.Float32);

        internal MPSGraphTensor Int(long value) => graph.Constant(value, MPSDataType.Int32);

        internal MPSGraphTensor Values<T>(ReadOnlySpan<T> values, MPSDataType type) where T : unmanaged {
            fixed (T* start = values) {
                using NSData data = NSData.FromBytes((nint)start, (nuint)(values.Length * sizeof(T)));
                return graph.Constant(data, [values.Length], type);
            }
        }

        // --- [ARITHMETIC]

        internal MPSGraphTensor Add(MPSGraphTensor a, MPSGraphTensor b) => graph.Addition(a, b, name: null);

        internal MPSGraphTensor Sub(MPSGraphTensor a, MPSGraphTensor b) => graph.Subtraction(a, b, name: null);

        internal MPSGraphTensor Mul(MPSGraphTensor a, MPSGraphTensor b) => graph.Multiplication(a, b, name: null);

        internal MPSGraphTensor Div(MPSGraphTensor a, MPSGraphTensor b) => graph.Division(a, b, name: null);

        internal MPSGraphTensor DivNoNaN(MPSGraphTensor a, MPSGraphTensor b) => graph.DivisionNoNaN(a, b, name: null);

        internal MPSGraphTensor Min(MPSGraphTensor a, MPSGraphTensor b) => graph.Minimum(a, b, name: null);

        internal MPSGraphTensor Max(MPSGraphTensor a, MPSGraphTensor b) => graph.Maximum(a, b, name: null);

        // --- [SHAPES]

        internal MPSGraphTensor Cut(MPSGraphTensor tensor, nuint axis, nint start, nint length) => graph.Slice(tensor, axis, start, length, name: null);

        internal MPSGraphTensor Shape(MPSGraphTensor tensor, int[] shape) => graph.Reshape(tensor, shape, name: null);

        internal MPSGraphTensor As(MPSGraphTensor tensor, MPSDataType type) => graph.Cast(tensor, type, name: null);

        internal MPSGraphTensor Join(MPSGraphTensor[] tensors, nint axis) => graph.ConcatTensors(tensors, axis, name: null);

        internal MPSGraphTensor Expand(MPSGraphTensor tensor, int[] shape) => graph.Broadcast(tensor, shape, name: null);

        internal MPSGraphTensor Swap(MPSGraphTensor tensor, nuint first, nuint second) => graph.Transpose(tensor, first, second, name: null);

        internal MPSGraphTensor Pick(MPSGraphTensor tensor, MPSGraphTensor indices, nuint axis = 0) => graph.Gather(tensor, indices, axis, 0, name: null);

        internal MPSGraphTensor If(MPSGraphTensor predicate, MPSGraphTensor yes, MPSGraphTensor no) => graph.Select(predicate, yes, no, name: null);

        internal MPSGraphTensor Sum(MPSGraphTensor tensor, nint axis) => graph.ReductionSum(tensor, axis, name: null);

        internal MPSGraphTensor Sum(MPSGraphTensor tensor, int[] axes) => graph.ReductionSum(tensor, axes, name: null);

        // --- [CHANNELS]

        internal MPSGraphTensor Channel(MPSGraphTensor image, int channel) => graph.Cut(image, 3, channel, 1);

        internal MPSGraphTensor Colors(MPSGraphTensor image) => graph.Cut(image, 3, 0, 3);

        internal MPSGraphTensor Plane(MPSGraphTensor image, int channel, int count) => graph.Shape(graph.Channel(image, channel), [count]);

        // --- [BORDERS]

        internal MPSGraphTensor Pad(MPSGraphTensor image, PixelExtent extent, Margins margins, WrapMode border)
            => border.Switch((Graph: graph, Image: image, Extent: extent, Margins: margins),
                black: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.Constant, state.Margins.Before, state.Margins.After, 0d, name: null),
                clamp: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.ClampToEdge, state.Margins.Before, state.Margins.After, 0d, name: null),
                periodic: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, size)),
                mirror: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, 2 * size) switch { var turn => int.Min(turn, (2 * size) - 1 - turn) }));

        private MPSGraphTensor Gather(MPSGraphTensor image, PixelExtent extent, Margins margins, Func<int, int, int> wrap)
            => graph.Pick(graph.Pick(image, graph.Positions(margins.Left, extent.Width, margins.Right, wrap), 2), graph.Positions(margins.Top, extent.Height, margins.Bottom, wrap), 1);

        private MPSGraphTensor Positions(int before, int size, int after, Func<int, int, int> wrap)
            => graph.Values([.. Enumerable.Range(-before, before + size + after).Select(at => wrap(at, size))], MPSDataType.Int32);
    }

    private static int Cycled(int at, int period) => ((at % period) + period) % period;
}
