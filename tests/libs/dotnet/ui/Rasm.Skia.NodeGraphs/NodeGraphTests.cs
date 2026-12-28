using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Testing;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.NodeGraphs.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NodeGraphTests(ViewFixture ui) : IClassFixture<ViewFixture> {
    private static readonly Key s_number = new Key.Named("number");
    private static readonly Key s_in = new Key.Named("in");
    private static readonly Key s_out = new Key.Named("out");
    private static readonly PlotPlane s_plane = new PlotPlane.Cartesian(AxisRange.Validated(0f, 1000f).ThrowIfFail(), AxisRange.Validated(600f, 0f).ThrowIfFail());

    private static GraphNode Stage(string name) => new(new Key.Named(name), name) { Inputs = [new Port(s_in, s_number)], Outputs = [new Port(s_out, s_number)] };

    private static Wire Link(string from, string to) => new(new PortKey(new Key.Named(from), s_out), new PortKey(new Key.Named(to), s_in));

    private Seq<View> Drawn(Graph graph, Atom<Seq<(string Name, Edit<Graph> Edit)>> edits) {
        Snapshot<Graph> state = new([graph], (property, edit) => edits.SwapIO(held => held.Add((property.Name, edit))).Map(static _ => unit));
        Bound<PlotPlane> view = new(new Key.Named("view"), "View", s_plane, static _ => unitIO);
        NodeGraph editor = new(state, new Interaction.Navigate(view)) {
            Chosen = new Bound<Selection>(new Key.Named("chosen"), "Chosen", Selection.Unselected, static _ => unitIO) { Settable = true },
        };
        return toSeq(Flattened(editor.Build(ui.Context), ui.Context).Distinct<View>(System.Collections.Generic.ReferenceEqualityComparer.Instance)).Strict();
    }

    [Fact]
    public void AWireDroppedOnAPortReplacesASingleInputAndTellsAnotherTypeApart() {
        Key glaze = new Key.Named("glaze");
        Port many = new(new Key.Named("many"), s_number) { Limit = int.MaxValue };
        Port text = new(new Key.Named("text"), new Key.Named("text"));
        Graph graph = new([Stage("clay"), Stage("kiln"), new GraphNode(glaze, "glaze") { Inputs = [new Port(s_in, s_number), many, text] }], [Link("clay", "glaze")]);
        Atom<Seq<(string Name, Edit<Graph> Edit)>> edits = Atom(Seq<(string Name, Edit<Graph> Edit)>());
        Seq<View> drawn = Drawn(graph, edits);
        DataTransfer lifted = new DataTransfer.Keys([Seq<Key>(new Key.Named("kiln"), s_out)]);

        Fin<Graph> Dropped(Port port) {
            Drop drop = Assert.Single(drawn.Filter(view => view.Key == Some(new PortKey(glaze, port.Key).Identity)).Bind(static view => view.Behavior.Drop.ToSeq()));
            _ = drop.Accepted(lifted, None, Placement.Inside).ThrowIfFail().Run();
            return edits.Value.Last.Map(held => held.Edit.Change(graph)).IfNone(graph);
        }

        Assert.Equal([Link("kiln", "glaze")], Dropped(new Port(s_in, s_number)).ThrowIfFail().Wires);
        Assert.Equal(2, Dropped(many).ThrowIfFail().Wires.Count);
        Expect.FailedReason(Dropped(text), GraphReason.Mismatch);
    }

    [Fact]
    public void APortLiftsItselfWithTheWireThatEndsThere() {
        Seq<View> drawn = Drawn(new([Stage("clay"), Stage("kiln")], [Link("clay", "kiln")]), Atom(Seq<(string Name, Edit<Graph> Edit)>()));

        Assert.All(drawn.Filter(static view => view.Behavior.Lift.IsSome), port => {
            Interaction.Choose choose = Assert.IsType<Interaction.Choose>(Assert.Single(port.Behavior.Interaction.ToSeq()));
            Assert.All(choose.Keys, key => Assert.Contains(Assert.IsType<View.Layers>(port).Views, child => child.Key == Some(key)));
        });
        Key end = new PortKey(new Key.Named("kiln"), s_in).Identity;
        Lift lift = Assert.Single(drawn.Filter(view => view is View.Layers layers && layers.Views.Exists(child => child.Key == Some(end))).Bind(static view => view.Behavior.Lift.ToSeq()));
        Assert.Equal([[new Key.Named("kiln"), s_in, Link("clay", "kiln").Identity]], Assert.IsType<DataTransfer.Keys>(lift.Payload([end]).Run()).Paths);
    }

    [Fact]
    public void ADraggedNodeAloneIsPlacedByHandAndEveryOtherStaysWhereItWas() {
        Graph graph = new([Stage("clay"), Stage("kiln"), Stage("glaze"), Stage("wax")], [Link("clay", "kiln"), Link("kiln", "glaze"), Link("glaze", "wax")]);
        Interaction.Drag<Graph> drag = Assert.Single(Drawn(graph, Atom(Seq<(string Name, Edit<Graph> Edit)>())).Choose(static view =>
            view.Behavior.Interaction.Bind(static held => held is Interaction.Drag<Graph> nodes ? Some(nodes) : None)));
        PlacedGraph before = GraphLayout.Default.Solve(graph, s_plane);
        Key kiln = new Key.Named("kiln");
        Vector2 to = before.Positions[kiln] + new Vector2(0f, 400f);

        Graph moved = drag.Grips.Moved(graph, [new Grip(kiln, to)], KeyModifiers.None).Value;
        PlacedGraph after = GraphLayout.Default.Solve(moved, s_plane);

        Assert.Equal([kiln], moved.Placed.Keys);
        Assert.All(before.Positions.AsIterable(), held => Assert.Equal(held.Key == kiln ? to : held.Value, after.Positions[held.Key]));
    }

    [Fact]
    public void ANodeAddedAtAWireJoinsItsTwoEndsAndTheirFrame() {
        Wire wire = Link("clay", "kiln");
        Graph graph = new([Stage("clay"), Stage("kiln")], [wire]) { Frames = [new NodeFrame(new Key.Named("fired"), "Fired", [wire.From.Node, wire.To.Node])] };

        Graph grown = graph.Added(Stage("glaze"), wire.Identity).ThrowIfFail();

        Assert.Equal([Link("clay", "glaze"), Link("glaze", "kiln")], grown.Wires);
        Assert.Contains(new Key.Named("glaze"), grown.Frames[0].Nodes);
        (Seq<GraphNode> added, Seq<GraphNode> removed, Seq<Wire> connected, Seq<Wire> disconnected) = grown.Since(graph);
        Assert.Equal((1, 0, 2, wire), (added.Count, removed.Count, connected.Count, Assert.Single(disconnected)));
    }
}
