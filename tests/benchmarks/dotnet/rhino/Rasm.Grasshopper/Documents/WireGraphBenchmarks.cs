using System.Globalization;
using BenchmarkDotNet.Attributes;
using QuikGraph;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Host;

namespace Rasm.Grasshopper.Benchmarks.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Documents")]
public class WireGraphBenchmarks {
    private Ladder? _ladder;
    private WireGraph? _graph;

    [Params(102, 1_002)]
    public int Components { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _ladder = RhinoBenchHost.Run(DocFixtures.Built(Components));
        _graph = Of();
        _ = Checked();
    }

    [Benchmark]
    public WireGraph Of() => WireGraph.Of(ProceduralFixtures.Required(_ladder).Document.Objects.Connectivity);

    [Benchmark]
    public Seq<Seq<Guid>> Layers() => ProceduralFixtures.Required(_graph).Layers();

    [Benchmark]
    public Seq<SEquatableEdge<Guid>> Redundant() => ProceduralFixtures.Required(_graph).Redundant();

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Checked();
        } finally {
            _ = RhinoBenchHost.OnMainThread(() => _ladder?.Document.Close());
        }
    }

    private Unit Checked() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        WireGraph graph = Of();
        Seq<Seq<Guid>> layers = ProceduralFixtures.Required(_graph).Layers();
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"wires-{Components}-graph"), graph.Graph.VertexCount == Components && graph.Graph.EdgeCount == DocFixtures.Wires(Components));
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"wires-{Components}-layers"), layers.Count == DocFixtures.Depth(Components) + 2
            && layers.Head.Exists(first => first == Seq(ladder.Head.InstanceId))
            && layers.Last.Exists(last => last == Seq(ladder.Tail.InstanceId))
            && layers.Tail.Init.ForAll(static layer => layer.Count == DocFixtures.Width));
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"wires-{Components}-redundant"), Redundant() is [var shortcut] && (shortcut.Source, shortcut.Target) == (ladder.Head.InstanceId, ladder.Tail.InstanceId));
        return unit;
    }
}
