using CsCheck;
using Grasshopper2.Components;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using QuikGraph;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GraphTests {
    [Fact]
    public Task ClosingARingCollapsesItsMembersToOneLayerWithoutMovingTheIsolatedSource()
        => Gen.Int[2, 9].SampleAsync(static async size => await RhinoHost.RunAsync((
            from graph in RelayGraph.Of(size + 3, toSeq(Enumerable.Range(0, size + 1)).Map(static at => (at, at + 1)).Strict())
            let chain = WireGraph.Of(graph.Document.Objects.Connectivity)
            from closed in IO.lift(() => Assert.True(Connections.Connect(graph[size], graph[1], ActionList.Empty)))
            let loop = WireGraph.Of(graph.Document.Objects.Connectivity)
            let ring = toSeq(Enumerable.Range(1, size)).Strict()
            from observed in IO.lift(() => {
                Assert.Empty(chain.Cycles);
                Assert.Equal(Enumerable.Range(0, size + 2), graph.Relays.Take(size + 2).Map(relay => chain.Ranks[relay.InstanceId]));
                Assert.Equal(ring, Assert.Single(loop.Cycles).Map(graph.At).Order());
                Assert.Equal<Seq<int>>([[0, size + 2], ring, [size + 1]], loop.Layers().Map(layer => toSeq(layer.Map(graph.At).Order()).Strict()));
            })
            select unit).Bracket().OnMainThread));

    [Fact]
    public Task AShortcutPastACycleIsRedundantAndStillTheShortestPath()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(4, (0, 1), (1, 2), (2, 1), (2, 3), (0, 3))
            let wires = WireGraph.Of(graph.Document.Objects.Connectivity)
            let shortcut = new SEquatableEdge<Guid>(graph[0].InstanceId, graph[3].InstanceId)
            from observed in IO.lift(() => {
                Assert.Equal(shortcut, Assert.Single(wires.Redundant()));
                Assert.Equal(shortcut, Assert.Single(Assert.Single(wires.Path(shortcut.Source, shortcut.Target, TestContext.Current.CancellationToken).ToSeq())));
                Assert.True(wires.Path(shortcut.Target, shortcut.Source, TestContext.Current.CancellationToken).IsNone);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task AnEdgeBetweenComponentsNamesEachWireBehindIt()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let next = Definition.Create<Subtraction, Component>()
            let output = graph.Component.Parameters.Output(0)
            let inputs = toSeq(next.Parameters.Inputs).Strict()
            let bystander = new Relay()
            from wired in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(next));
                Assert.True(graph.Document.Objects.Add(bystander));
                Assert.All([inputs[1], bystander, inputs[0]], target => Assert.True(Connections.Connect(output, target, ActionList.Empty)));
            })
            from observed in IO.lift(() => Assert.Equal(inputs.Map(input => (output.InstanceId, input.InstanceId)).Order(),
                WireGraph.WiresOf(graph.Document, new(graph.Component.InstanceId, next.InstanceId)).Map(static wire => (wire.Source, wire.Target)).Order()))
            select unit).Bracket().OnMainThread);
}
