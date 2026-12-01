using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Encoding;
using Rasm.Metal.PerformanceShaders;

namespace Rasm.Metal.Graph;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TensorImage(PixelExtent Extent, int Channels) {
    internal int[] Shape => [1, Extent.Height, Extent.Width, Channels];

    internal bool Holds(MPSImage image) =>
        ((int)image.Width, (int)image.Height, (int)image.FeatureChannels, image.PixelFormat) == (Extent.Width, Extent.Height, Channels, Channels is 1 ? MTLPixelFormat.R32Float : MTLPixelFormat.RGBA32Float);
}

internal abstract record GraphOperation {
    internal abstract Seq<TensorImage> Feeds { get; }
    internal abstract Seq<TensorImage> Targets { get; }

    internal abstract Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds);
}

internal sealed class Executable(MPSGraphExecutable compiled, Seq<int> feeds, Seq<int> targets) : NSObject {
    internal MPSGraphExecutable Compiled { get; } = compiled;
    internal Seq<int> Feeds { get; } = feeds;
    internal Seq<int> Targets { get; } = targets;
}

internal sealed class OperationKey(GraphOperation operation) : NSObject {
    private readonly GraphOperation operation = operation;

    public override bool IsEqual(NSObject? anObject) => anObject is OperationKey other && other.operation == operation;

    public override nuint GetNativeHash() => (nuint)(uint)operation.GetHashCode();
}

internal sealed record Margins(int Left, int Top, int Right, int Bottom) {
    internal int[] Before => [0, Top, Left, 0];
    internal int[] After => [0, Bottom, Right, 0];
}

internal sealed record Padding(PixelExtent Input, PixelExtent Padded, Margins Margins, WrapMode Border) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Input, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Padded, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.Pad(feeds[0], Input, Margins, Border)];
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Executables(IMTLDevice device) : IDisposable {
    private readonly NSCache cache = new();
    private readonly Lock gate = new();

    // --- [CACHE]

    internal Fin<Executable> Cached(GraphOperation operation) {
        OperationKey? key = new(operation);
        try {
            lock (gate) {
                if (cache.ObjectForKey(key) is Executable held)
                    return held;
                Fin<Executable> compiled = Compile(operation);
                if (compiled is Fin<Executable>.Succ { Value: var made }) {
                    cache.SetObjectForKey(made, key);
                    key = null;
                }
                return compiled;
            }
        } finally {
            key?.Dispose();
        }
    }

    // --- [COMPILATION]

    private Fin<Executable> Compile(GraphOperation operation) {
        using MPSGraph graph = MPSGraph.Create();
        Seq<MPSGraphTensor> feeds = operation.Feeds.Map(feed => graph.Placeholder(feed.Shape, MPSDataType.Float32, name: null)).Strict();
        Seq<MPSGraphTensor> targets = operation.Build(graph, feeds).Strict();
        using MPSGraphDevice target = MPSGraphDevice.Create(device);
        using NSDictionary<MPSGraphTensor, MPSGraphShapedType> shapes = new([.. feeds], [.. operation.Feeds.Map(static feed => new MPSGraphShapedType(feed.Shape, MPSDataType.Float32))]);
        using MPSGraphCompilationDescriptor descriptor = new() { OptimizationLevel = MPSGraphOptimization.Level0, WaitForCompilationCompletion = true };
        MPSGraphExecutable compiled = graph.Compile(target, shapes, [.. targets], targetOperations: null, descriptor);
        return (Ordered(compiled.FeedTensors, feeds), Ordered(compiled.TargetTensors, targets))
            .Apply((inputs, outputs) => new Executable(compiled, inputs, outputs)).As()
            .ToFin(Fault.Of(MetalReason.Refused, operation));
    }

    private static Option<Seq<int>> Ordered(MPSGraphTensor[]? ordered, Seq<MPSGraphTensor> stated) =>
        Optional(ordered)
            .Filter(tensors => tensors.Length == stated.Count)
            .Bind(tensors => toSeq(tensors).Traverse(tensor => toSeq(stated.Index()).Filter(entry => entry.Item.Handle == tensor.Handle) switch {
                [var only] => Some(only.Index),
                _ => Option<int>.None,
            }).As())
            .Map(static order => order.Strict());

    // --- [RELEASE]

    public void Dispose() {
        lock (gate)
            cache.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tensors {
    extension(CommandScope scope) {

        // --- [ENCODING]

        internal IO<Unit> Execute(GraphOperation operation, Seq<MPSImage> feeds, Seq<MPSImage> targets) =>
            (from counted in IO.lift(Fault.Unless(
                 (operation.Feeds.Count, operation.Targets.Count) == (feeds.Count, targets.Count), MetalReason.Mismatch, (operation.Feeds.Count, feeds.Count, operation.Targets.Count, targets.Count)))
             from _ in IO.lift((operation.Feeds.Zip(feeds) + operation.Targets.Zip(targets))
                 .Traverse(static entry => Fault.Unless(entry.First.Holds(entry.Second), MetalReason.Mismatch, (entry.First, entry.Second.PixelFormat, entry.Second.Width, entry.Second.Height))).As())
             from executable in IO.lift(scope.Encoder.Executables.Cached(operation))
             from inputs in Data(executable.Feeds.Map(at => feeds[at]))
             from outputs in Data(executable.Targets.Map(at => targets[at]))
             from results in use(() => executable.Compiled.Encode(scope.Buffer, [.. inputs], [.. outputs], executionDescriptor: null), static results => toSeq(results).Iter(static result => result.Dispose()))
             select unit).Bracket();
    }

    private static IO<Seq<MPSGraphTensorData>> Data(Seq<MPSImage> images) =>
        images.TraverseM(static image =>
            from view in image.Texture.Wrap()
            from batch in use(() => NSArray<MPSImage>.FromNSObjects(view))
            from data in use(() => new MPSGraphTensorData(batch))
            select data).As();

    extension(MPSGraph graph) {

        // --- [VALUES]

        internal MPSGraphTensor Scalar(double value) => graph.Constant(value, MPSDataType.Float32);

        internal unsafe MPSGraphTensor Values<T>(ReadOnlySpan<T> values, MPSDataType type) where T : unmanaged {
            fixed (T* start = values) {
                using NSData data = NSData.FromBytes((nint)start, (nuint)(values.Length * sizeof(T)));
                return graph.Constant(data, [values.Length], type);
            }
        }

        // --- [CHANNELS]

        internal MPSGraphTensor Channel(MPSGraphTensor image, int channel) => graph.Slice(image, 3, channel, 1, name: null);

        internal MPSGraphTensor Colors(MPSGraphTensor image) => graph.Slice(image, 3, 0, 3, name: null);

        internal MPSGraphTensor Plane(MPSGraphTensor image, int channel, int count) => graph.Reshape(graph.Channel(image, channel), [count], name: null);

        // --- [BORDERS]

        internal MPSGraphTensor Pad(MPSGraphTensor image, PixelExtent extent, Margins margins, WrapMode border) =>
            border.Switch((Graph: graph, Image: image, Extent: extent, Margins: margins),
                black: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.Constant, state.Margins.Before, state.Margins.After, 0d, name: null),
                clamp: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.ClampToEdge, state.Margins.Before, state.Margins.After, 0d, name: null),
                periodic: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, size)),
                mirror: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, 2 * size) switch { var turn => int.Min(turn, (2 * size) - 1 - turn) }));

        private MPSGraphTensor Gather(MPSGraphTensor image, PixelExtent extent, Margins margins, Func<int, int, int> wrap) =>
            graph.Gather(
                graph.Gather(image, graph.Positions(margins.Left, extent.Width, margins.Right, wrap), 2, 0, name: null),
                graph.Positions(margins.Top, extent.Height, margins.Bottom, wrap), 1, 0, name: null);

        private MPSGraphTensor Positions(int before, int size, int after, Func<int, int, int> wrap) =>
            graph.Values([.. Enumerable.Range(-before, before + size + after).Select(at => wrap(at, size))], MPSDataType.Int32);
    }

    private static int Cycled(int at, int period) => ((at % period) + period) % period;
}
