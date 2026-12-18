using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TopologyMode {
    Primal = 0,
    Dual = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Analysis")]
public class TopologyGraphBenchmarks : IDisposable {
    private const double Extent = 100d;

    private Mesh? _mesh;
    private IO<TopologyGraph>? _build;
    private int _expectedVertices;
    private int _expectedEdges;
    private double _expectedWeight;
    private ulong _expected;

    [Params(32, 64, 128, 256)]
    public int Divisions { get; init; }

    [ParamsAllValues]
    public TopologyMode Mode { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mesh mesh = DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent);
        _mesh = mesh;
        try {
            (_expectedVertices, _expectedEdges, _expectedWeight) = Mode switch {
                TopologyMode.Primal => ((Divisions + 1) * (Divisions + 1), 2 * Divisions * (Divisions + 1), 2d * Extent * (Divisions + 1)),
                TopologyMode.Dual => (Divisions * Divisions, 2 * Divisions * (Divisions - 1), 2d * Extent * (Divisions - 1)),
            };
            _build = TopologyGraph.Of(ModelingFixtures.Tolerances, mesh, dual: Mode is TopologyMode.Dual);
            _expected = Digest();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public TopologyGraph Build() => RhinoBenchHost.Run(DigestValidator.Required(_build));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Build), _expected, Digest());
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using Mesh? mesh = disposing ? Interlocked.Exchange(ref _mesh, value: null) : null;
    }

    private ulong Digest() {
        TopologyGraph topology = Build();
        Seq<Seq<int>> components = topology.Components;
        double totalWeight = topology.Graph.Edges.Sum(topology.Weight);
        DigestValidator.Require(nameof(Build), topology.Graph.VertexCount == _expectedVertices
            && topology.Graph.EdgeCount == _expectedEdges
            && components.Count is 1
            && components[0].Count == _expectedVertices
            && double.Abs(totalWeight - _expectedWeight) <= ModelingFixtures.Tolerances.Absolute);
        ulong[] edges = [
            (ulong)topology.Graph.VertexCount,
            (ulong)topology.Graph.EdgeCount,
            .. topology.Graph.Edges.Select(static edge => ((ulong)(uint)edge.Source << 32) | (uint)edge.Target).Order(),
        ];
        return DigestValidator.RequireNonZeroDigest(nameof(Build), DigestValidator.HashSpan<ulong>(edges));
    }
}
