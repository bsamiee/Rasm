using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Analysis;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Analysis")]
public class TopologyGraphBenchmarks : OperationBenchmark<TopologyGraph> {
    private const double Extent = 100d;

    [Params(32, 64, 128, 256)]
    public int Divisions { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _ = Open(use(() => SceneSpec.CreateGridMesh(Divisions, Divisions, extent: Extent)), (mesh, cancellation) => {
            PrepareWork(TopologyGraph.Of(ModelGrid.Model, [mesh], dual: true), nameof(Build), Digest, cancellation);
        });

    [Benchmark]
    public TopologyGraph Build() => Measure();

    private ulong Digest(TopologyGraph topology) {
        Seq<Seq<int>> components = Run(topology.Components, Cancellation);
        double totalWeight = topology.Graph.Edges.Sum(topology.Weight);
        DigestValidator.Require(nameof(Build), topology.Graph.VertexCount == Divisions * Divisions
            && topology.Graph.EdgeCount == 2 * Divisions * (Divisions - 1)
            && components.Count is 1
            && components[0].Count == topology.Graph.VertexCount
            && double.Abs(totalWeight - 2d * Extent * (Divisions - 1)) <= ModelGrid.Model.Absolute);
        ulong[] edges = [
            (ulong)topology.Graph.VertexCount,
            (ulong)topology.Graph.EdgeCount,
            .. topology.Graph.Edges.Select(static edge => ((ulong)(uint)edge.Source << 32) | (uint)edge.Target).Order(),
        ];
        return DigestValidator.HashSpan(edges);
    }
}
