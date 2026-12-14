using System.Globalization;
using BenchmarkDotNet.Attributes;
using QuikGraph;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Doc;

namespace Rasm.Grasshopper.Benchmarks.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Doc")]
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

    [Benchmark]
    public Option<Seq<SEquatableEdge<Guid>>> Path() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        return ProceduralFixtures.Required(_graph).Path(ladder.Head.InstanceId, ladder.Chains[^1][^1].InstanceId);
    }

    [Benchmark]
    public int Reach() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        return Relationship.Outputs.Reach(ladder.Document, [ladder.Head.InstanceId], DocFixtures.Depth(Components) + 1, static _ => true).Count;
    }

    [Benchmark]
    public string Dot() => ProceduralFixtures.Required(_graph).Dot();

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Checked();
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _ladder?.Document.Close());
        }
    }

    private Unit Checked() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        WireGraph graph = Of();
        DigestValidator.Require(nameof(Path), Path().Exists(path => path.Count == DocFixtures.Depth(Components)));
        DigestValidator.Require(nameof(Reach), Reach() >= Components - 1 && Dot().Length > Components);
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
