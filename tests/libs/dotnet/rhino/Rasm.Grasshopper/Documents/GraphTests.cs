using CsCheck;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using QuikGraph;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class GraphTests {
    [Fact]
    public Task ClosingARingCollapsesItsMembersToOneLayerWithoutMovingTheIsolatedSource()
        => Gen.Int[2, 9].SampleAsync(static async size => {
            (WireGraph chain, WireGraph loop, Guid[] ids) = await RhinoHost.RunAsync((
                from document in GrasshopperHost.Inert
                let nodes = Enumerable.Range(0, size + 3).Select(static _ => new Relay()).ToArray()
                from linked in IO.lift(() => {
                    Assert.All(nodes.Reverse(), node => Assert.True(document.Objects.Add(node)));
                    Assert.All(nodes.Take(size + 1).Zip(nodes.Skip(1)), pair =>
                        Assert.True(Connections.Connect(pair.First, pair.Second, ActionList.Empty)));
                })
                let open = WireGraph.Of(document.Objects.Connectivity)
                from closed in IO.lift(() => Assert.True(Connections.Connect(nodes[size], nodes[1], ActionList.Empty)))
                select (open, WireGraph.Of(document.Objects.Connectivity), nodes.Select(static node => node.InstanceId).ToArray())).Bracket().OnMainThread);
            Assert.Empty(chain.Cycles);
            Assert.Equal(Enumerable.Range(0, size + 2), ids[..^1].Select(id => chain.Ranks[id]));
            Assert.Equal(ids[1..^2].Order(), Assert.Single(loop.Cycles).Order());
            Assert.Collection(loop.Layers(),
                row => Assert.Equal(new[] { ids[0], ids[^1] }.Order(), row.Order()),
                row => Assert.Equal(ids[1..^2].Order(), row.Order()),
                row => Assert.Equal(ids[^2], Assert.Single(row)));
        });

    [Fact]
    public Task AShortcutBypassingACycleIsRedundantButStillGivesTheShortestDirectedPath()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let start = new Relay()
            let first = new Relay()
            let second = new Relay()
            let end = new Relay()
            from wired in IO.lift(() => {
                Assert.All([start, first, second, end], node => Assert.True(document.Objects.Add(node)));
                Assert.True(Connections.Connect(start, first, ActionList.Empty));
                Assert.True(Connections.Connect(first, second, ActionList.Empty));
                Assert.True(Connections.Connect(second, first, ActionList.Empty));
                Assert.True(Connections.Connect(second, end, ActionList.Empty));
                Assert.True(Connections.Connect(start, end, ActionList.Empty));
            })
            let graph = WireGraph.Of(document.Objects.Connectivity)
            let shortcut = new SEquatableEdge<Guid>(start.InstanceId, end.InstanceId)
            from observed in IO.lift(() => {
                CancellationToken token = TestContext.Current.CancellationToken;
                Assert.Equal(shortcut, Assert.Single(graph.Redundant()));
                Assert.Equal(shortcut, Assert.Single(Assert.Single(graph.Path(start.InstanceId, end.InstanceId, token).ToSeq())));
                Assert.True(graph.Path(second.InstanceId, start.InstanceId, token).IsNone);
                Assert.True(graph.Path(start.InstanceId, Guid.NewGuid(), token).IsNone);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task OneComponentEdgeRecoversBothPhysicalWiresAndExcludesTheOtherRecipient()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let next = Definition.Create<Subtraction, Grasshopper2.Components.Component>()
            let first = next.Parameters.Input(0)
            let second = next.Parameters.Input(1)
            let output = graph.Component.Parameters.Output(0)
            let branch = new Relay()
            from wired in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(next));
                Assert.True(graph.Document.Objects.Add(branch));
                Assert.True(Connections.Connect(output, second, ActionList.Empty));
                Assert.True(Connections.Connect(output, branch, ActionList.Empty));
                Assert.True(Connections.Connect(output, first, ActionList.Empty));
            })
            let edge = new SEquatableEdge<Guid>(graph.Component.InstanceId, next.InstanceId)
            let wires = WireGraph.WiresOf(graph.Document, edge)
            from observed in IO.lift(() => {
                Assert.Equal(new[] { (output.InstanceId, first.InstanceId), (output.InstanceId, second.InstanceId) }.Order(),
                    wires.Select(static wire => (wire.Source, wire.Target)).Order());
            })
            select unit).Bracket().OnMainThread);
}
