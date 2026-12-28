using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.NodeGraphs;
using Rasm.Testing;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.NodeGraphs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NodeGraphTests(ViewFixture ui) : IClassFixture<ViewFixture> {
    private static readonly Key s_number = new Key.Named("number");
    private static readonly Key s_in = new Key.Named("in");
    private static readonly Key s_out = new Key.Named("out");
    private static readonly Key s_clay = new Key.Named("clay");
    private static readonly Key s_kiln = new Key.Named("kiln");
    private static readonly Key s_glaze = new Key.Named("glaze");
    private static readonly PlotPlane s_plane = new PlotPlane.Cartesian(AxisRange.Validated(0f, 1000f).ThrowIfFail(), AxisRange.Validated(600f, 0f).ThrowIfFail());

    private static GraphNode Stage(Key key) => new(key, key.Identifier) { Inputs = [new Port(s_in, s_number)], Outputs = [new Port(s_out, s_number)] };

    private static Wire Link(Key from, Key to) => new(new PortKey(from, s_out), new PortKey(to, s_in));

    private Seq<View> Drawn(Graph graph, Atom<Seq<Edit<Graph>>> edits) {
        Snapshot<Graph> state = new([graph], (_, edit) => edits.SwapIO(held => held.Add(edit)).Map(static _ => unit));
        Bound<PlotPlane> view = new(new Key.Named("view"), "View", s_plane, static _ => unitIO);
        NodeGraph editor = new(state, new Interaction.Navigate(view)) {
            Chosen = new Bound<Selection>(new Key.Named("chosen"), "Chosen", Selection.Unselected, static _ => unitIO) { Settable = true },
        };
        return toSeq(Flattened(editor.Build(ui.Context), ui.Context).Distinct<View>(System.Collections.Generic.ReferenceEqualityComparer.Instance)).Strict();
    }

    [Fact]
    public void VerticalBranchesLeaveOneCellOfHorizontalClearance()
        => Gen.Int[32, 128].Sample(static width => {
            HashMap<Key, Vector2> positions = new GraphLayout { Cell = new Vector2(width, 16f), Flow = PhysicalAxis.Vertical }
                .Solve(new([Stage(s_clay), Stage(s_kiln), Stage(s_glaze)], [Link(s_clay, s_kiln), Link(s_clay, s_glaze)]), token: TestContext.Current.CancellationToken).Positions;

            Assert.Equal(2f * width, float.Abs(positions[s_kiln].X - positions[s_glaze].X), 1e-4f);
        }, iter: 24);

    [Fact]
    public void DroppingAWireReplacesOnlySingleInputsAndNeverCrossesPortTypes() {
        Port many = new(new Key.Named("many"), s_number) { Limit = int.MaxValue };
        Port text = new(new Key.Named("text"), new Key.Named("text"));
        Wire kept = new(new PortKey(s_clay, s_out), new PortKey(s_glaze, many.Key));
        Graph graph = new([Stage(s_clay), Stage(s_kiln), new GraphNode(s_glaze, "glaze") { Inputs = [new Port(s_in, s_number), many, text] }], [Link(s_clay, s_glaze), kept]);
        Atom<Seq<Edit<Graph>>> edits = Atom(Seq<Edit<Graph>>());
        Seq<View> drawn = Drawn(graph, edits);
        DataTransfer lifted = new CarriedItems([[s_kiln, s_out]]);

        Fin<Graph> Dropped(Key port) {
            Drop drop = Assert.Single(drawn.Filter(view => view.Key == Some(new PortKey(s_glaze, port).Identity)).Bind(static view => view.Behavior.Drop.ToSeq()));
            _ = drop.Accepted(lifted, None, DropPosition.Inside).ThrowIfFail().Run();
            return edits.Value.Last.Map(edit => edit.Change(graph)).IfNone(graph);
        }

        Assert.Equal([kept, Link(s_kiln, s_glaze)], Dropped(s_in).ThrowIfFail().Wires);
        Assert.Equal(graph.Wires.Add(new Wire(new PortKey(s_kiln, s_out), new PortKey(s_glaze, many.Key))), Dropped(many.Key).ThrowIfFail().Wires);
        Expect.FailedReason(Dropped(text.Key), GraphReason.Mismatch);
    }

    [Fact]
    public void AGraphWithSomeNodesPlacedStillDrawsEveryNode() {
        Seq<View> drawn = Drawn(new([Stage(s_clay), Stage(s_kiln)], []) { Placed = HashMap((s_clay, Vector2.Zero)) }, Atom(Seq<Edit<Graph>>()));

        Assert.All(Seq(s_clay, s_kiln), key => Assert.Contains(drawn, view => view.Key == Some(key)));
    }

    [Fact]
    public void ADraggedNodeAloneIsPlacedByHandAndEveryOtherStaysWhereItWas() {
        Key wax = new Key.Named("wax");
        Graph graph = new([Stage(s_clay), Stage(s_kiln), Stage(s_glaze), Stage(wax)], [Link(s_clay, s_kiln), Link(s_kiln, s_glaze), Link(s_glaze, wax)]);
        Interaction.Drag<Graph> drag = Assert.Single(Drawn(graph, Atom(Seq<Edit<Graph>>())).Choose(static view =>
            view.Behavior.Interaction.Bind(static held => held is Interaction.Drag<Graph> nodes ? Some(nodes) : None)));
        PlacedGraph before = new GraphLayout().Solve(graph, s_plane, TestContext.Current.CancellationToken);
        Vector2 to = before.Positions[s_kiln] + new Vector2(0f, 400f);

        Graph moved = drag.Grips.Moved(graph, [new Grip(s_kiln, to)], KeyModifiers.None).Value;
        PlacedGraph after = new GraphLayout().Solve(moved, s_plane, TestContext.Current.CancellationToken);

        Assert.Equal([s_kiln], moved.Placed.Keys);
        Assert.All(before.Positions.AsIterable().ToSeq(), held => Assert.Equal(held.Key == s_kiln ? to : held.Value, after.Positions[held.Key]));
    }

    [Fact]
    public void APortLiftsItselfWithTheWireThatEndsThere() {
        Seq<View> drawn = Drawn(new([Stage(s_clay), Stage(s_kiln)], [Link(s_clay, s_kiln)]), Atom(Seq<Edit<Graph>>()));
        Key end = new PortKey(s_kiln, s_in).Identity;
        Lift lift = Assert.Single(drawn.Filter(view => view is View.Layers layers && layers.Views.Exists(child => child.Key == Some(end))).Bind(static view => view.Behavior.Lift.ToSeq()));

        Assert.Equal([[s_kiln, s_in, Link(s_clay, s_kiln).Identity]], Assert.IsType<CarriedItems>(lift.Payload([end]).Run().Value).Paths);
    }
}
