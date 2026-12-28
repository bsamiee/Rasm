using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WireTests {

    // --- [ORDER]

    [Fact]
    public Task MovingAnExistingWireAtOneEndPreservesTheOtherOrderThroughUndoAndRedo()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(4, (2, 1), (0, 3), (0, 1))
            from moved in graph.Document.Edit(("Reorder", "Wire"), DocumentEdit.Connect(graph[0], graph[1], atTarget: 0))
            from repeated in graph.Document.Edit(("Reconnect", "Wire"), DocumentEdit.Connect(graph[0], graph[1]))
            from observed in IO.lift(() => {
                Assert.True(repeated.Node.IsNone);
                Assert.Equal((Seq(0, 2), Seq(3, 1)), (graph.Sources(1), graph.Recipients(0)));
                graph.Document.Undo.Undo();
                Assert.Equal((Seq(2, 0), Seq(3, 1)), (graph.Sources(1), graph.Recipients(0)));
                graph.Document.Undo.Redo();
                Assert.Equal((Seq(0, 2), Seq(3, 1)), (graph.Sources(1), graph.Recipients(0)));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReorderingInputsMovesTheirWiresWithoutSwappingTheOperandsOfSubtraction()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([31d]), Garden.TreeFromList([2d]))
            let ports = graph.Component.Parameters
            let first = ports.Input(0)
            let second = ports.Input(1)
            from placed in graph.Document.Edit(("Place", "Stock"), DocumentEdit.Place(Garden.TreeFromList([17d]), new PointF(-180, 0)))
            let stock = Assert.IsType<IParameter<double>>(Assert.Single(placed.Placed), exactMatch: false)
            from connected in graph.Document.Edit(("Wire", "Stock"), DocumentEdit.Connect(stock, first))
            from sorted in graph.Document.Edit(("Reverse", "Inputs"), DocumentEdit.SortParameters(graph.Component, Side.Input, port => port == second ? -1 : 1))
            from wired in Definition.Solved<double>(graph)
            from observed in IO.lift(() => {
                Assert.Equal([second, first], ports.Inputs);
                Assert.True(Definition.Wired(stock, ports.Input(1)));
                graph.Document.Undo.Undo();
                Assert.True(Definition.Wired(stock, ports.Input(0)));
                graph.Document.Undo.Redo();
                Assert.Same(first, ports.Input(1));
            }).OnMainThread
            from disconnected in graph.Document.Edit(("Cut", "Stock"), DocumentEdit.Disconnect(new WireEnds(stock.InstanceId, first.InstanceId)))
            from stored in Definition.Solved<double>(graph)
            from answered in IO.lift(() => Assert.Equal((Seq(15d), Seq(29d)), (wired, stored)))
            select unit).Bracket());

    // --- [REPLACEMENT]

    [Fact]
    public Task SplicingAFanOutReplacesTheMiddleAtEveryEndpointAndOneUndoRestoresIt()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(6, (5, 3), (1, 2), (0, 2), (2, 4), (2, 3))
            from spliced in graph.Document.Edit(("Splice", "Fan"), DocumentEdit.Splice(graph[2]))
            from observed in IO.lift(() => {
                Assert.Null(graph.Document.Objects.Find(graph[2].InstanceId));
                Assert.Equal((Seq(5, 1, 0), Seq(1, 0)), (graph.Sources(3), graph.Sources(4)));
                Assert.Equal((Seq(4, 3), Seq(4, 3)), (graph.Recipients(0), graph.Recipients(1)));
                graph.Document.Undo.Undo();
                Assert.Equal((Seq(1, 0), Seq(4, 3), Seq(5, 2)), (graph.Sources(2), graph.Recipients(2), graph.Sources(3)));
            })
            select unit).Bracket().OnMainThread);

    [Theory]
    [InlineData(Side.Input, 5, 2)]
    [InlineData(Side.Output, 2, 5)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task InsertingAtEitherEndMovesTheWholeOrderedFanAndUndoReconnectsTheOriginalPort(Side side, int left, int right)
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(5, (1, 2), (0, 2), (2, 4), (2, 3))
            let inserted = new Relay()
            from split in graph.Document.Edit(("Insert", "Relay"), DocumentEdit.Insert(inserted, graph[2], side))
            let whole = new RelayGraph(graph.Document, graph.Relays.Add(inserted))
            from observed in IO.lift(() => {
                Assert.Same(inserted, Assert.Single(split.Placed));
                Assert.Equal((Seq(1, 0), Seq(right), Seq(left), Seq(4, 3)), (whole.Sources(left), whole.Recipients(left), whole.Sources(right), whole.Recipients(right)));
                Assert.All([0, 1], source => Assert.Equal(Seq(left), whole.Recipients(source)));
                Assert.All([3, 4], target => Assert.Equal(Seq(right), whole.Sources(target)));
                graph.Document.Undo.Undo();
                Assert.Null(graph.Document.Objects.Find(inserted.InstanceId));
                Assert.Equal((Seq(1, 0), Seq(4, 3)), (graph.Sources(2), graph.Recipients(2)));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RetypingAFloatingRelayInfersTheUpstreamTypeAndKeepsTheDownstreamCalculationThroughUndoAndRedo()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([50d]), Garden.TreeFromList([3d]))
            let input = graph.Component.Parameters.Input(0)
            let relay = new Relay { UserName = "stock" }
            from placed in graph.Document.Edit(("Place", "Stock"),
                DocumentEdit.Place(Garden.TreeFromList([21d]), new PointF(-400, 0)), DocumentEdit.Place(relay, new PointF(-200, 0)))
            let source = Assert.IsType<IParameter>(placed.Placed[0], exactMatch: false)
            from connected in graph.Document.Edit(("Wire", "Stock"), DocumentEdit.Connect(source, relay), DocumentEdit.Connect(relay, input))
            from changed in graph.Document.Edit(("Retype", "Stock"), DocumentEdit.Retype(relay))
            let typed = Assert.IsType<IParameter<double>>(Assert.Single(changed.Placed), exactMatch: false)
            from solved in Definition.Solved<double>(graph)
            from observed in IO.lift(() => {
                Assert.Equal(("stock", Seq(18d)), (typed.UserName, solved));
                Assert.Null(graph.Document.Objects.Find(relay.InstanceId));
                graph.Document.Undo.Undo();
                Relay original = Assert.IsType<Relay>(graph.Document.Objects.Find(relay.InstanceId));
                Assert.True(Definition.Wired(source, original));
                Assert.True(Definition.Wired(original, input));
                graph.Document.Undo.Redo();
            }).OnMainThread
            from again in Definition.Solved<double>(graph)
            from answered in IO.lift(() => Assert.Equal(Seq(18d), again))
            select unit).Bracket());

    // --- [OWNERSHIP]

    public static TheoryData<Func<IParameter, DocumentEdit>> DestructiveEdits
        => new() {
            static parameter => DocumentEdit.Splice(parameter),
            static parameter => DocumentEdit.Retype(parameter),
        };

    [Theory]
    [MemberData(nameof(DestructiveEdits), DisableDiscoveryEnumeration = true)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReplacingAFloatingParameterRefusesAComponentPortEvenWhenWired(Func<IParameter, DocumentEdit> edit)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let input = graph.Component.Parameters.Input(0)
            let source = new Relay()
            from connected in graph.Document.Edit(("Wire", "Input"), DocumentEdit.Place(source, PointF.Empty), DocumentEdit.Connect(source, input))
            from refused in graph.Document.Edit(("Replace", "Input"), edit(input)).Try().Run().As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Invalid);
                Assert.True(Definition.Wired(source, graph.Component.Parameters.Input(0)));
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AConnectionCannotPublishUndoInADocumentThatOwnsNeitherEndpoint()
        => RhinoHost.RunAsync((
            from owner in RelayGraph.Of(2)
            from other in GrasshopperHost.Inert
            from failed in other.Edit(("Wire", "Pair"), DocumentEdit.Connect(owner[0], owner[1])).Try().Run().As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(failed, RhinoReason.Invalid);
                Assert.Equal((Seq<int>(), Seq<int>()), (owner.Recipients(0), owner.Sources(1)));
                Assert.Empty(other.Undo.CentralUndoSequence);
            })
            select unit).Bracket());

    // --- [BOUNDARIES]

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(false, false)]
    public Task IsolatingASelectionCutsOnlyTheRequestedBoundaryAndKeepsInternalWires(bool incoming, bool outgoing)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let next = Definition.Create<Subtraction, Component>()
            let relays = toSeq(Enumerable.Range(0, 4)).Map(static _ => new Relay()).Strict()
            let wires = Seq<(IParameter Source, IParameter Target)>(
                (relays[0], relays[1]), (relays[1], relays[2]), (relays[2], relays[3]),
                (relays[0], graph.Component.Parameters.Input(0)), (graph.Component.Parameters.Output(0), next.Parameters.Input(1)), (next.Parameters.Output(0), relays[3]))
            let cut = Seq(incoming, true, outgoing, incoming, true, outgoing)
            let held = fun(() => wires.Map(static wire => Definition.Wired(wire.Source, wire.Target)).Strict())
            from wired in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(next));
                Assert.All(relays, relay => Assert.True(graph.Document.Objects.Add(relay)));
                Assert.All(wires, static wire => Assert.True(Connections.Connect(wire.Source, wire.Target, ActionList.Empty)));
            })
            from isolated in graph.Document.Edit(("Isolate", "Stages"), DocumentEdit.Isolate(
                Seq(next.InstanceId, graph.Component.InstanceId, relays[1].InstanceId, relays[2].InstanceId), pins: false, inputs: !incoming, outputs: !outgoing))
            from observed in IO.lift(() => {
                Assert.Equal(cut, held());
                graph.Document.Undo.Undo();
                Assert.All(held(), static joined => Assert.True(joined));
                graph.Document.Undo.Redo();
                Assert.Equal(cut, held());
            })
            select unit).Bracket().OnMainThread);
}
