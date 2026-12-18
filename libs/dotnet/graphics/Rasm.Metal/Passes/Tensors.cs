using Foundation;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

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
                    CommandStream stream = scope.Stream.Settled();
                    stream.Spent(executable.Value.WorkUnits);
                    MPSGraphTensorData[] results = executable.Value.Compiled.Encode(stream, [.. inputs], [.. outputs], executionDescriptor: null);
                    stream.CommitAndContinue();
                    toSeq(results)
                        .Filter(result => !outputs.Exists(output => ReferenceEquals(output, result))).Iter(static result => result.Dispose());
                })
                select unit).Bracket();
    }

    private static IO<Seq<MPSGraphTensorData>> Data(Seq<MPSImage> images)
        => images.MapM(static image =>
            image.Texture.Wrap().Bind(static view => use(() => NSArray<MPSImage>.FromNSObjects(view))).Bind(static batch => use(() => new MPSGraphTensorData(batch))));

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
                periodic: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, Cycled),
                mirror: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, Mirrored));

        private MPSGraphTensor Gather(MPSGraphTensor image, PixelExtent extent, Margins margins, Func<int, int, int> wrap)
            => graph.Pick(graph.Pick(image, graph.Positions(margins.Left, extent.Width, margins.Right, wrap), 2),
                graph.Positions(margins.Top, extent.Height, margins.Bottom, wrap), 1);

        private MPSGraphTensor Positions(int before, int size, int after, Func<int, int, int> wrap)
            => graph.Values([.. Enumerable.Range(-before, before + size + after).Select(at => wrap(at, size))], MPSDataType.Int32);
    }

    private static int Cycled(int at, int period) => (at % period + period) % period;

    private static int Mirrored(int at, int size) {
        int turn = Cycled(at, 2 * size);
        return int.Min(turn, 2 * size - 1 - turn);
    }
}
