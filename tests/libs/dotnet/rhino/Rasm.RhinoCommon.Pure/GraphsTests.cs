using QuikGraph;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GraphsTests {
    [Fact]
    public void CondensationOrdersDependenciesBeforeTheirDependents() {
        Seq<SEquatableEdge<string>[]> paths = [
            [new("b", "c"), new("a", "b")],
            [new("a", "b"), new("b", "c"), new("a", "c")],
        ];
        Assert.All(paths.Map(static edges => edges.ToAdjacencyGraph()), static graph => {
            Assert.Empty(graph.Cycles);
            Assert.Equal(Seq("a", "b", "c"), graph.SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle)).ThrowIfFail());
        });
    }

    [Fact]
    public void CondensationRejectsSelfLoopsAndExcludesIncomingVerticesFromCycles() {
        Seq<(SEquatableEdge<string>[] Edges, Set<string> Members)> cases = [
            ([new("x", "x")], Set("x")),
            ([new("x", "y"), new("y", "x"), new("z", "x")], Set("x", "y")),
        ];
        Assert.All(cases.Map(static row => (Graph: row.Edges.ToAdjacencyGraph(), row.Members)), static row => {
            Assert.Equal(row.Members, toSet(Assert.Single(row.Graph.Cycles)));
            _ = Expect.FailedReason(row.Graph.SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle)), RhinoReason.Repeated);
        });
    }

    [Fact]
    public async Task ReachedKeepsMissingVerticesAndContinuesAlongReadableBranches() {
        HashMap<string, Seq<string>> adj = HashMap(
            ("root", Seq("ok", "missing")),
            ("ok", Seq("leaf")),
            ("leaf", Seq<string>()));
        (ArrayBidirectionalGraph<string, SEquatableEdge<string>> reached, HashMap<string, Fin<Seq<SEquatableEdge<string>>>> readings) = await GraphTraversals.Reached(
            "root",
            vertex => IO.lift(adj.Find(vertex).ToFin(Fault.Of(RhinoReason.Missing, vertex)))
                .Map(neighbors => neighbors.Map(target => new SEquatableEdge<string>(vertex, target)).Strict()),
            identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Set("root", "ok", "missing", "leaf"), toSet(reached.Vertices));
        Assert.Equal(
            HashSet(new SEquatableEdge<string>("root", "ok"), new SEquatableEdge<string>("root", "missing"), new SEquatableEdge<string>("ok", "leaf")),
            toHashSet(reached.Edges));
        Assert.Equal(Seq(new SEquatableEdge<string>("ok", "leaf")), readings["ok"].ThrowIfFail());
        Assert.Empty(readings["leaf"].ThrowIfFail());
        _ = Expect.FailedReason(readings["missing"], RhinoReason.Missing);
    }
}
