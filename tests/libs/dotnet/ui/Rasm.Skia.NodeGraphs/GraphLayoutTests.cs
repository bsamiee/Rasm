using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.NodeGraphs.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GraphLayoutTests {
    private static readonly Key s_input = new Key.Named("in");
    private static readonly Key s_output = new Key.Named("out");
    private static readonly PortType s_number = new(new Key.Named("number"));

    private static Key Named(int index) => new Key.Ordinal((uint)index);

    private static GraphNode Stage(int index)
        => new(Named(index), $"Stage {index}") {
            Inputs = [new Port(s_input, s_number) { Limit = None }],
            Outputs = [new Port(s_output, s_number) { Limit = None }],
        };

    private static Graph Staged(int count, params ReadOnlySpan<(int From, int To)> links)
        => new(toSeq(Enumerable.Range(0, count)).Map(Stage).Strict(), toSeq(links.ToArray()).Distinct()
            .Map(static link => new Wire(new Socket(Named(link.From), s_output), new Socket(Named(link.To), s_input))).Strict());

    private static LayoutRequest Request(Graph graph, HashMap<Key, Vector2> positions = default)
        => new(graph, new Vector2(80f, 24f), PlotPlane.Cartesian.Unit, PhysicalAxis.Horizontal, positions,
            GraphLayoutOptions.Default with { Routing = RouteMode.ObstacleAvoiding });

    [Fact]
    public void AnAvoidingWireRunsFromPortToPortAtRightAnglesAndCrossesNoNode()
        => Gen.Int[2, 14].SelectMany(static count => Gen.Int[0, count - 1].Select(Gen.Int[0, count - 1]).Array[1, 2 * count].Select(links => (Count: count, Links: links)))
            .Sample(static sample => {
                Graph graph = Staged(sample.Count, sample.Links);
                SolvedGraphLayout layout = Request(graph).Solve();
                Assert.All(graph.Wires, wire => {
                    Seq<Vector2> points = Assert.IsType<RoutedWire.Routed>(layout.Wires[wire.Identity]).Points;
                    Assert.Equal((layout.Ports[wire.From].Anchor, layout.Ports[wire.To].Anchor), (points[0], points[^1]));
                    Assert.All(points.Zip(points.Tail), leg => {
                        Vector2 step = Vector2.Abs(leg.Second - leg.First);
                        SKRect span = new SKRect(leg.First.X, leg.First.Y, leg.Second.X, leg.Second.Y).Standardized;
                        Assert.InRange(float.Min(step.X, step.Y), 0f, 0.05f);
                        Assert.DoesNotContain(layout.OrderedNodes, node => node.Box.IntersectsWith(span));
                    });
                });
            }, iter: 100);

    [Fact]
    public void AWireIsRefusedOnlyWhileAnotherNodeCoversItsPort() {
        Graph graph = Staged(3, (0, 1));
        RoutedWire Routed(Vector2 other)
            => Request(graph, HashMap((Named(0), Vector2.Zero), (Named(1), new Vector2(200f, 0f)), (Named(2), other))).Solve().Wires[graph.Wires[0].Identity];

        Assert.Equal(GraphReason.Unfit, Assert.IsType<RoutedWire.NoRoute>(Routed(new Vector2(160f, -10f))).Reason);
        _ = Assert.IsType<RoutedWire.Routed>(Routed(new Vector2(160f, 200f)));
    }

    [Fact]
    public void PlacedNodesKeepTheirSpotsWhileTheRestStayClearOfEveryNode()
        => Gen.Int[-300, 300].Array[4].Sample(static at => {
            HashMap<Key, Vector2> placed = HashMap((Named(0), new Vector2(at[0], at[1])), (Named(3), new Vector2(at[2], at[3])));
            SolvedGraphLayout layout = Request(Staged(8, (0, 1), (1, 2), (1, 3), (3, 4), (4, 5), (2, 5), (6, 0)), placed).Solve();

            Assert.All(placed.AsIterable(), pin => Assert.Equal(pin.Value, layout.Positions[pin.Key]));
            Seq<PlacedGraphNode> nodes = layout.OrderedNodes;
            Assert.All(nodes.Filter(node => !placed.ContainsKey(node.Node.Key)), free =>
                Assert.DoesNotContain(nodes, other => other.Node.Key != free.Node.Key && other.Box.IntersectsWith(free.Box)));
        }, iter: 100);

    [Fact]
    public void ARankThreeNodeSharesTheColumnThreeStagesDownWithOrWithoutAWire() {
        Graph graph = Staged(6, (0, 1), (1, 2), (2, 3), (0, 4));
        HashMap<Key, int> ranks = HashMap((Named(0), 0), (Named(4), 3), (Named(5), 3));
        HashMap<Key, Vector2> positions = Request(graph with { Nodes = graph.Nodes.Map(node => node with { Rank = ranks.Find(node.Key) }).Strict() }).Positions();

        Assert.All(Seq(1, 2, 3), index => Assert.True(positions[Named(index - 1)].X + 80f < positions[Named(index)].X));
        Assert.All(Seq(4, 5), index => Assert.Equal(positions[Named(3)].X, positions[Named(index)].X, 1e-3f));
    }

    [Fact]
    public void AWireFollowingThePointerEndsUnderItInEveryMode() {
        SolvedGraphLayout layout = Request(Staged(3, (0, 1), (1, 2))).Solve();
        Socket from = new(Named(0), s_output);
        Vector2 pointer = new(140f, 170f);

        Assert.All(RouteMode.Items, mode => {
            Seq<Vector2> points = Assert.IsType<RoutedWire.Routed>(layout.Route(new Wire(from, from) { Routing = mode }, pointer)).Points;
            Assert.Equal((layout.Ports[from].Anchor, pointer), (points[0], points[^1]));
        });
    }

    [Fact]
    public async Task AChangedGraphShowsTheLastLayoutUntilItsOwnIsReady() {
        using GraphLayoutSession session = new();
        SolvedGraphLayout first = session.Resolve(Request(Staged(21, (0, 20))));

        Assert.Same(first, session.Resolve(Request(Staged(22, (0, 21)))));
        _ = await session.State.Changed.Take(1).FoldReduce(unit, static (_, _) => unit).RunAsync(TestContext.Current.CancellationToken);
        Assert.True((await session.State.Read.RunAsync(TestContext.Current.CancellationToken)).Exists(static state =>
            state is GraphLayoutState.Ready { Layout.Nodes.Count: 22 }));
    }
}
