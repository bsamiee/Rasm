using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Testing;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.NodeGraphs.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NodeGraphTests(ViewFixture ui) : IClassFixture<ViewFixture> {
    [Fact]
    public void VerticalBranchesLeaveOneCellOfHorizontalClearance()
        => Gen.Int[32, 128].Sample(static width => {
            Key parent = new Key.Ordinal(0);
            Key first = new Key.Ordinal(1);
            Key second = new Key.Ordinal(2);
            Socket source = new(parent, parent);
            Seq<Wire> edges = [new(source, new Socket(first, first)), new(source, new Socket(second, second))];
            Graph branches = new([new(parent, "Root"), new(first, "Left"), new(second, "Right")], edges);
            NodeGraph graph = new(new Bound<Graph>(parent, "Branches", Some(branches), static _ => unitIO), new Vector2(width, 16f),
                new Interaction.Navigate(new Bound<PlotPlane>(parent, "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO))) {
                Flow = PhysicalAxis.Vertical,
            };

            HashMap<Key, Vector2> positions = graph.AutomaticPositions;
            Assert.Equal(2f * width, float.Abs(positions[first].X - positions[second].X), 1e-4f);
        }, iter: 24);

    [Fact]
    public void DroppingAWireReplacesOnlySingleInputsAndNeverCrossesPortTypes() {
        Context context = ui.Context;
        Key n1 = new Key.Named("n1");
        Key n2 = new Key.Named("n2");
        Key n3 = new Key.Named("n3");
        Key outPort = new Key.Named("out");
        Key inSingle = new Key.Named("in-single");
        Key inMany = new Key.Named("in-many");
        Key inOther = new Key.Named("in-other");

        Wire originalSingle = new(new Socket(n1, outPort), new Socket(n2, inSingle));
        Wire originalMany = new(new Socket(n1, outPort), new Socket(n2, inMany));
        Seq<Wire> wires = [originalSingle, originalMany];
        Atom<Seq<Edit<Graph>>> rewired = Atom(Seq<Edit<Graph>>());
        PlotPlane.Cartesian plane = new(new Axis.Linear(AxisRange.Validated(0f, 400f).ThrowIfFail()), new Axis.Linear(AxisRange.Validated(0f, 300f).ThrowIfFail()));
        PortType number = new(new Key.Named("number"));
        PortType text = new(new Key.Named("text"));
        Seq<GraphNode> nodes = [
            new(n1, n1.Identifier) { Outputs = [new Port(outPort, number)] },
            new(n2, n2.Identifier) {
                Inputs = [new Port(inSingle, number), new Port(inMany, number) { Limit = None }, new Port(inOther, text)],
            },
            new(n3, n3.Identifier) { Outputs = [new Port(outPort, number)] },
        ];
        Graph wired = new(nodes, wires);
        NodeGraph drawn = new(new Bound<Graph>(new Key.Named("graph"), "Graph", Some(wired), Observe(rewired)) { Settable = true }, new Vector2(80f, 24f),
            new Interaction.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some<PlotPlane>(plane), static _ => unitIO)));

        Seq<View> graph = toSeq(Flattened(drawn.Drawn(context), context).Distinct<View>(System.Collections.Generic.ReferenceEqualityComparer.Instance));
        Transfer fromN3 = new Transfer.Keys([Seq(n3, outPort)]);
        Drop refused = Assert.Single(graph.Filter(view => view.Key == Some(inOther)).Bind(static view => view.Behavior.Drop.ToSeq()));
        Expect.FailedReason(refused.Accepted(fromN3, None, Placement.Inside), GraphReason.Unfit);
        Seq<IO<Unit>> accepted = graph.Bind(static view => view.Behavior.Drop.ToSeq())
            .Choose(drop => drop.Accepted(fromN3, None, Placement.Inside).ToOption()).Strict();
        accepted.Iter(static effect => effect.Run());
        Seq<Seq<Wire>> changes = rewired.Value.Map(edit => edit.Change(wired).ThrowIfFail().Wires);
        Assert.Equal([[originalMany, new Wire(new Socket(n3, outPort), new Socket(n2, inSingle))],
            wires.Add(new Wire(new Socket(n3, outPort), new Socket(n2, inMany)))],
            changes.OrderBy(static change => change.Count));
    }

    [Fact]
    public void AGraphBoundToSomeNodePositionsStillDrawsEveryNode() {
        Context context = ui.Context;
        Key placed = new Key.Named("placed");
        Key free = new Key.Named("free");
        Graph pair = new([new(placed, placed.Identifier), new(free, free.Identifier)], []);
        NodeGraph graph = new(new Bound<Graph>(new Key.Named("graph"), "Graph", Some(pair), static _ => unitIO), new Vector2(80f, 24f),
            new Interaction.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO))) {
            Positions = new Bound<HashMap<Key, Vector2>>(new Key.Named("positions"), "Positions", Some(HashMap((placed, Vector2.Zero))), static _ => unitIO) { Settable = true },
        };

        Seq<View> drawn = Flattened(graph.Drawn(context), context);
        Assert.All(Seq(placed, free), key => Assert.Contains(drawn, view => view.Key == Some(key)));
    }
}
