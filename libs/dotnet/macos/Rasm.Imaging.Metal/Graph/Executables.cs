using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Metal.Graph;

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

internal sealed record Executable(MPSGraphExecutable Compiled, Seq<int> Feeds, Seq<int> Targets);

internal sealed record Margins(int Left, int Top, int Right, int Bottom);

internal sealed record Padding(PixelExtent Input, PixelExtent Padded, Margins Margins, WrapMode Border) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Input, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Padded, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.Pad(feeds[0], Input, Margins, Border)];
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static class Executables {
    private static readonly AtomHashMap<(ulong Device, GraphOperation Operation), Fin<Executable>> Compiled = AtomHashMap<(ulong Device, GraphOperation Operation), Fin<Executable>>();

    // --- [ENCODING]

    extension(CommandScope scope) {
        internal IO<Unit> Execute(GraphOperation operation, Seq<MPSImage> feeds, Seq<MPSImage> targets) =>
            from _ in IO.lift((operation.Feeds.Zip(feeds) + operation.Targets.Zip(targets))
                .Traverse(static entry => Fault.Unless(entry.First.Holds(entry.Second), MetalReason.Mismatch, (entry.First, entry.Second.PixelFormat, entry.Second.Width, entry.Second.Height))).As())
            from executable in IO.lift(Compiled.FindOrAdd((scope.Device.RegistryId, operation), () => Compile(scope.Device, operation)))
            from encoded in IO.lift(() => Encode(scope.Buffer, executable, feeds, targets))
            select encoded;
    }

    private static Unit Encode(MPSCommandBuffer buffer, Executable executable, Seq<MPSImage> feeds, Seq<MPSImage> targets) {
        executable.Compiled.Encode(buffer, [.. executable.Feeds.Map(at => Data(feeds[at]))], [.. executable.Targets.Map(at => Data(targets[at]))], executionDescriptor: null);
        return unit;
    }

    private static MPSGraphTensorData Data(MPSImage image) => MPSGraphTensorData.Create(new MPSImage(image.Texture, image.FeatureChannels));

    // --- [COMPILATION]

    private static Fin<Executable> Compile(IMTLDevice device, GraphOperation operation) {
        MPSGraph graph = MPSGraph.Create();
        Seq<MPSGraphTensor> feeds = operation.Feeds.Map(feed => graph.Placeholder(feed.Shape, MPSDataType.Float32, name: null)).Strict();
        Seq<MPSGraphTensor> targets = operation.Build(graph, feeds).Strict();
        MPSGraphExecutable compiled = graph.Compile(
            MPSGraphDevice.Create(device),
            new NSDictionary<MPSGraphTensor, MPSGraphShapedType>([.. feeds], [.. operation.Feeds.Map(static feed => new MPSGraphShapedType(feed.Shape, MPSDataType.Float32))]),
            [.. targets],
            targetOperations: null,
            new MPSGraphCompilationDescriptor { OptimizationLevel = MPSGraphOptimization.Level0, WaitForCompilationCompletion = true });
        return (Ordered(compiled.FeedTensors, feeds), Ordered(compiled.TargetTensors, targets))
            .Apply((inputs, outputs) => new Executable(compiled, inputs, outputs)).As()
            .ToFin(Fault.Of(MetalReason.Refused, operation));
    }

    private static Option<Seq<int>> Ordered(MPSGraphTensor[]? ordered, Seq<MPSGraphTensor> stated) =>
        Optional(ordered).Map(tensors => toSeq(tensors).Bind(tensor => toSeq(stated.Index()).Filter(entry => entry.Item.Handle == tensor.Handle).Map(static entry => entry.Index)).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tensors {
    extension(MPSGraph graph) {

        // --- [VALUES]

        internal MPSGraphTensor Scalar(double value) => graph.Constant(value, MPSDataType.Float32);

        internal MPSGraphTensor Values<T>(ReadOnlySpan<T> values, MPSDataType type) where T : unmanaged =>
            graph.Constant(NSData.FromArray(MemoryMarshal.AsBytes(values).ToArray()), [values.Length], type);

        // --- [CHANNELS]

        internal MPSGraphTensor Channel(MPSGraphTensor image, int channel) => graph.Slice(image, 3, channel, 1, name: null);

        internal MPSGraphTensor Colors(MPSGraphTensor image) => graph.Slice(image, 3, 0, 3, name: null);

        internal MPSGraphTensor Plane(MPSGraphTensor image, int channel, int count) => graph.Reshape(graph.Channel(image, channel), [count], name: null);

        // --- [CONVOLUTION]

        internal MPSGraphTensor Convolved(MPSGraphTensor planes, MPSGraphTensor weights, int across, int down) =>
            graph.Convolution2D(
                planes, weights,
                new MPSGraphConvolution2DOpDescriptor {
                    StrideInX = 1, StrideInY = 1, DilationRateInX = 1, DilationRateInY = 1, Groups = 1, PaddingLeft = (nuint)across, PaddingRight = (nuint)across, PaddingTop = (nuint)down, PaddingBottom = (nuint)down,
                    PaddingStyle = MPSGraphPaddingStyle.Explicit, DataLayout = MPSGraphTensorNamedDataLayout.Nhwc, WeightsLayout = MPSGraphTensorNamedDataLayout.Hwio,
                },
                name: null);

        // --- [BORDERS]

        internal MPSGraphTensor Pad(MPSGraphTensor image, PixelExtent extent, Margins margins, WrapMode border) =>
            border.Switch((Graph: graph, Image: image, Extent: extent, Margins: margins),
                black: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.Constant, [0, state.Margins.Top, state.Margins.Left, 0], [0, state.Margins.Bottom, state.Margins.Right, 0], 0d, name: null),
                clamp: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => int.Clamp(at, 0, size - 1)),
                periodic: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, size)),
                mirror: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, static (at, size) => Cycled(at, 2 * size) switch { var turn => int.Min(turn, (2 * size) - 1 - turn) }));

        private MPSGraphTensor Gather(MPSGraphTensor image, PixelExtent extent, Margins margins, Func<int, int, int> wrap) =>
            graph.Gather(
                graph.Gather(image, graph.Positions(margins.Left, extent.Width, margins.Right, wrap), 2, 0, name: null),
                graph.Positions(margins.Top, extent.Height, margins.Bottom, wrap), 1, 0, name: null);

        private MPSGraphTensor Positions(int before, int size, int after, Func<int, int, int> wrap) =>
            graph.Values<int>([.. Enumerable.Range(-before, before + size + after).Select(at => wrap(at, size))], MPSDataType.Int32);
    }

    private static int Cycled(int at, int period) => ((at % period) + period) % period;
}
