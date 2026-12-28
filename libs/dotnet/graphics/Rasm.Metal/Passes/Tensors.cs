using Foundation;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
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
    }
}
