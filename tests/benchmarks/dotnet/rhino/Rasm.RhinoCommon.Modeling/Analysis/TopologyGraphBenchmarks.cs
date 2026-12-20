using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Analysis;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Analysis")]
public class TopologyGraphBenchmarks {
    private const double Extent = 100d;

    private RhinoBenchHost.Scope? _scope;
    private IO<TopologyGraph>? _build;
    private IO<Unit>? _verify;

    [Params(32, 64, 128, 256)]
    public int Divisions { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(use(() => DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent)), (mesh, cancellation) => {
            _build = TopologyGraph.Of(ModelGrid.Model, mesh, dual: true);
            ulong expected = Digest(RhinoBenchHost.Run(_build, cancellation));
            _verify = _build.Bind(topology => IO.lift(() => DigestValidator.RequireEqual(nameof(Build), expected, Digest(topology))));
        }, Cancellation).Scope;

    [Benchmark]
    public TopologyGraph Build() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_build));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private ulong Digest(TopologyGraph topology) {
        Seq<Seq<int>> components = topology.Components;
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
        return DigestValidator.RequireNonZeroDigest(nameof(Build), DigestValidator.HashSpan(edges));
    }
}
