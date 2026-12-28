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
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class WireTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReorderingInputsMovesTheirWiresWithoutSwappingTheOperandsOfSubtraction()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([31d]), Garden.TreeFromList([2d]))
            let ports = graph.Component.Parameters
            let first = ports.Input(0)
            let second = ports.Input(1)
            from placed in DocumentEdit.Apply(graph.Document, ("Place", "Stock"), new DocumentEdit.Place(new ObjectSource.Value(17d), new PointF(-180, 0)))
            let stock = Assert.IsType<IParameter<double>>(Assert.Single(placed.Placed), exactMatch: false)
            from connected in DocumentEdit.Apply(graph.Document, ("Wire", "Stock"), new DocumentEdit.Wire(new WireEdit.Connect(stock, first)))
            from sorted in DocumentEdit.Apply(graph.Document, ("Reverse", "Inputs"),
                new DocumentEdit.Sides(graph.Component, new SideEdit.Order(Side.Input, port => port == second ? -1 : 1)))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Same(second, ports.Input(0));
                Assert.True(Definition.Wired(stock, ports.Input(1)));
                Assert.Equal(15d, Assert.Single(Definition.Output<double>(graph.Component).AllItems));
                graph.Document.Undo.Undo();
                Assert.True(Definition.Wired(stock, ports.Input(0)));
                graph.Document.Undo.Redo();
                Assert.Same(first, ports.Input(1));
            }).OnMainThread
            from disconnected in DocumentEdit.Apply(graph.Document, ("Cut", "Stock"), new DocumentEdit.Wire(new WireEdit.Disconnect(stock, first)))
            from fallback in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from restored in IO.lift(() => Assert.Equal(29d, Assert.Single(Definition.Output<double>(graph.Component).AllItems)))
            select unit).Bracket());

    public static TheoryData<Side> Ends => [Side.Input, Side.Output];

    [Theory]
    [MemberData(nameof(Ends))]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task InsertingAtEitherEndMovesTheWholeOrderedFanAndUndoReconnectsTheOriginalPort(Side side)
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let a = new Relay()
            let b = new Relay()
            let c = new Relay()
            let d = new Relay()
            let middle = new Relay()
            let inserted = new Relay()
            from initial in IO.lift(() => {
                Assert.All([a, b, middle, c, d], row => Assert.True(document.Objects.Add(row)));
                Assert.True(Connections.Connect(b, middle, ActionList.Empty));
                Assert.True(Connections.Connect(a, middle, ActionList.Empty));
                Assert.True(Connections.Connect(middle, d, ActionList.Empty));
                Assert.True(Connections.Connect(middle, c, ActionList.Empty));
            })
            from split in DocumentEdit.Apply(document, ("Insert", "Relay"), new DocumentEdit.Wire(new WireEdit.Insert(middle, side, inserted)))
            from observed in IO.lift(() => {
                Assert.Same(inserted, Assert.Single(split.Placed));
                (Relay left, Relay right) = side switch { Side.Input => (inserted, middle), Side.Output => (middle, inserted) };
                Assert.Equal([b.InstanceId, a.InstanceId], left.Inputs.Forwards);
                Assert.Equal(right.InstanceId, Assert.Single(left.Outputs.Forwards));
                Assert.Equal(left.InstanceId, Assert.Single(right.Inputs.Forwards));
                Assert.Equal([d.InstanceId, c.InstanceId], right.Outputs.Forwards);
                Assert.All([a, b], row => Assert.True(Definition.Wired(row, left)));
                Assert.All([c, d], row => Assert.True(Definition.Wired(right, row)));
                document.Undo.Undo();
                Assert.Null(document.Objects.Find(inserted.InstanceId));
                Assert.Equal([b.InstanceId, a.InstanceId], middle.Inputs.Forwards);
                Assert.Equal([d.InstanceId, c.InstanceId], middle.Outputs.Forwards);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RetypingAFloatingRelayInfersTheUpstreamTypeAndKeepsTheDownstreamCalculationThroughUndoAndRedo()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([50d]), Garden.TreeFromList([3d]))
            let input = graph.Component.Parameters.Input(0)
            let relay = new Relay { UserName = "stock" }
            from placed in DocumentEdit.Apply(graph.Document, ("Place", "Stock"),
                new DocumentEdit.Place(new ObjectSource.Value(21d), new PointF(-400, 0)),
                new DocumentEdit.Place(new ObjectSource.Instance(relay), new PointF(-200, 0)))
            let source = Assert.IsType<IParameter<double>>(placed.Placed[0], exactMatch: false)
            from connected in DocumentEdit.Apply(graph.Document, ("Wire", "Stock"),
                new DocumentEdit.Wire(new WireEdit.Connect(source, relay)), new DocumentEdit.Wire(new WireEdit.Connect(relay, input)))
            from changed in DocumentEdit.Apply(graph.Document, ("Retype", "Stock"), new DocumentEdit.Wire(new WireEdit.Retype(relay)))
            let typed = Assert.IsType<IParameter<double>>(Assert.Single(changed.Placed), exactMatch: false)
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal("stock", typed.UserName);
                Assert.Equal(18d, Assert.Single(Definition.Output<double>(graph.Component).AllItems));
                Assert.Null(graph.Document.Objects.Find(relay.InstanceId));
                graph.Document.Undo.Undo();
                Relay original = Assert.IsType<Relay>(graph.Document.Objects.Find(relay.InstanceId));
                Assert.True(Definition.Wired(source, original));
                Assert.True(Definition.Wired(original, input));
                graph.Document.Undo.Redo();
            }).OnMainThread
            from again in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from result in IO.lift(() => Assert.Equal(18d, Assert.Single(Definition.Output<double>(graph.Component).AllItems)))
            select unit).Bracket());

    public static TheoryData<IsolatedWires, bool, bool> Cuts
        => new() {
            { IsolatedWires.Inputs, false, true },
            { IsolatedWires.Outputs, true, false },
            { IsolatedWires.Inputs | IsolatedWires.Outputs, false, false },
        };

    [Theory]
    [MemberData(nameof(Cuts))]
    public Task IsolatingASelectionCutsOnlyTheRequestedBoundaryAndKeepsInternalWires(IsolatedWires cut, bool incoming, bool outgoing)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let b = graph.Component
            let c = Definition.Create<Subtraction, Component>()
            let a = new Relay()
            let d = new Relay()
            let left = new Relay()
            let right = new Relay()
            let boundary = fun(() => (
                Relays: (Definition.Wired(a, left), Definition.Wired(left, right), Definition.Wired(right, d)),
                Components: (Definition.Wired(a, b.Parameters.Input(0)), Definition.Wired(b.Parameters.Output(0), c.Parameters.Input(1)),
                    Definition.Wired(c.Parameters.Output(0), d))))
            from initial in IO.lift(() => Assert.All([
                .. Seq<IDocumentObject>(a, c, d, left, right).Map(row => graph.Document.Objects.Add(row)),
                Connections.Connect(a, b.Parameters.Input(0), ActionList.Empty),
                Connections.Connect(b.Parameters.Output(0), c.Parameters.Input(1), ActionList.Empty),
                Connections.Connect(c.Parameters.Output(0), d, ActionList.Empty),
                Connections.Connect(a, left, ActionList.Empty),
                Connections.Connect(left, right, ActionList.Empty),
                Connections.Connect(right, d, ActionList.Empty),
            ], Assert.True))
            from isolated in DocumentEdit.Apply(graph.Document, ("Isolate", "Pair"),
                new DocumentEdit.Change(new ObjectQuery.Ids(c.InstanceId, b.InstanceId, left.InstanceId, right.InstanceId), new ObjectChange.Isolated(cut)))
            from cutWires in IO.lift(boundary)
            from undone in IO.lift(graph.Document.Undo.Undo)
            from wholeWires in IO.lift(boundary)
            from redone in IO.lift(graph.Document.Undo.Redo)
            from recutWires in IO.lift(boundary)
            let cutBoundary = (incoming, true, outgoing)
            from observed in IO.lift(() => Assert.Equal(((cutBoundary, cutBoundary), ((true, true, true), (true, true, true)), (cutBoundary, cutBoundary)),
                (cutWires, wholeWires, recutWires)))
            select unit).Bracket().OnMainThread);
}
