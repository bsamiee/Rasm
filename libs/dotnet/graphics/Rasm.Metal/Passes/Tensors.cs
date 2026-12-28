using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tensors {
    extension(CommandScope scope) {
        internal IO<Unit> Execute(GraphPass pass, Seq<MPSImage> feeds, Seq<MPSImage> targets)
            => from executable in IO.lift(() => scope.Renderer.Graphs.Cached(pass).Map(scope.Stream.Resources.Hold))
               let work = new WorkKey(pass.GetType().Name, (UInt128)unchecked((uint)pass.GetHashCode()))
               from afforded in IO.lift(() => scope.Stream.Fits(work, executable.Value.Texels))
               from bound in IO.lift(() => executable.Value.Bound(feeds, targets))
               from encoded in IO.lift(() => {
                   using NSAutoreleasePool pool = new();
                   CommandStream stream = scope.Stream.Settled();
                   stream.Spent(work, executable.Value.Texels);
                   CommandResources resources = stream.Resources;
                   MPSGraphTensorData[] inputs = [.. bound.Feeds.Map(image =>
                       resources.Hold(MPSGraphTensorData.Create(resources.Hold(new MPSImage(image.Texture, image.FeatureChannels)))))];
                   MPSGraphTensorData[] results = executable.Value.Compiled.Encode(stream, inputs, resultsArray: null, executionDescriptor: null);
                   IMTLCommandBuffer tail = stream.RootCommandBuffer;
                   toSeq(results).Iter(result => ignore(resources.Hold(result)));
                   bound.Targets.AsIterable().Iter((target, index) => resources.Hold(results[index].MPSNDArray).ExportData(tail, [target], default));
                   stream.CommitAndContinue();
               })
               select encoded;
    }

    extension(MPSGraphTensor) {
        public static MPSGraphTensor operator +(MPSGraphTensor x, MPSGraphTensor y) => x.Operation.Graph.Addition(x, y, name: null);
        public static MPSGraphTensor operator -(MPSGraphTensor x, MPSGraphTensor y) => x.Operation.Graph.Subtraction(x, y, name: null);
        public static MPSGraphTensor operator *(MPSGraphTensor x, MPSGraphTensor y) => x.Operation.Graph.Multiplication(x, y, name: null);
        public static MPSGraphTensor operator /(MPSGraphTensor x, MPSGraphTensor y) => x.Operation.Graph.Division(x, y, name: null);
    }

    extension(MPSGraph graph) {

        // --- [CONSTANTS]

        internal MPSGraphTensor Scalar(double value) => graph.Constant(value, MPSDataType.Float32);

        internal MPSGraphTensor Int(long value) => graph.Constant(value, MPSDataType.Int32);

        internal MPSGraphTensor Values<T>(ReadOnlySpan<T> values, MPSDataType type) where T : unmanaged {
            fixed (T* start = values) {
                using NSData data = NSData.FromBytes((nint)start, (nuint)(values.Length * sizeof(T)));
                return graph.Constant(data, [values.Length], type);
            }
        }

        // --- [SELECTION]

        internal MPSGraphTensor Pick(MPSGraphTensor tensor, MPSGraphTensor indices, nuint axis = 0) => graph.Gather(tensor, indices, axis, 0, name: null);

        internal MPSGraphTensor Channel(MPSGraphTensor image, int channel) => graph.Slice(image, 3, channel, 1, name: null);

        internal MPSGraphTensor Colors(MPSGraphTensor image) => graph.Slice(image, 3, 0, 3, name: null);

        internal MPSGraphTensor Plane(MPSGraphTensor image, int channel, int count) => graph.Reshape(graph.Channel(image, channel), [count], name: null);

        // --- [BORDERS]

        internal MPSGraphTensor Pad(MPSGraphTensor image, PixelExtent extent, Margins margins, WrapMode border)
            => border.Switch((Graph: graph, Image: image, Extent: extent, Margins: margins),
                black: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.Constant, state.Margins.Before, state.Margins.After, 0d, name: null),
                clamp: static state => state.Graph.Pad(state.Image, MPSGraphPaddingMode.ClampToEdge, state.Margins.Before, state.Margins.After, 0d, name: null),
                periodic: static state => state.Graph.Gather(state.Image, state.Extent, state.Margins, Cycled),
                mirror: static state => state.Margins.Left <= state.Extent.Width && state.Margins.Right <= state.Extent.Width
                    && state.Margins.Top <= state.Extent.Height && state.Margins.Bottom <= state.Extent.Height
                        ? state.Graph.Pad(state.Image, MPSGraphPaddingMode.Symmetric, state.Margins.Before, state.Margins.After, 0d, name: null)
                        : state.Graph.Gather(state.Image, state.Extent, state.Margins, Mirrored));

        private MPSGraphTensor Gather(MPSGraphTensor image, PixelExtent extent, Margins margins, Func<int, int, int> wrap)
            => graph.Pick(graph.Pick(image, graph.Positions(margins.Left, extent.Width, margins.Right, wrap), 2),
                graph.Positions(margins.Top, extent.Height, margins.Bottom, wrap), 1);

        private MPSGraphTensor Positions(int before, int size, int after, Func<int, int, int> wrap)
            => graph.Values([.. Enumerable.Range(-before, before + size + after).Select(at => wrap(at, size))], MPSDataType.Int32);
    }

    private static int Cycled(int at, int period) => (at % period) switch { < 0 and var offset => offset + period, var offset => offset };

    private static int Mirrored(int at, int size) {
        int turn = Cycled(at, 2 * size);
        return int.Min(turn, 2 * size - 1 - turn);
    }
}
