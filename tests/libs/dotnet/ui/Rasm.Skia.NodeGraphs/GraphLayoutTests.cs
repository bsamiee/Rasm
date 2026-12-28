using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.NodeGraphs.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GraphLayoutTests {
    private static readonly Key s_input = new Key.Named("in");
    private static readonly Key s_output = new Key.Named("out");
    private static readonly Key s_number = new Key.Named("number");
    private static readonly GraphLayout s_avoiding = new() { Cell = new Vector2(80f, 24f), Routing = RouteMode.ObstacleAvoiding };

    private static Key Named(int index) => new Key.Ordinal((uint)index);

    private static GraphNode Stage(int index)
        => new(Named(index), $"Stage {index}") {
            Inputs = [new Port(s_input, s_number) { Limit = int.MaxValue }],
            Outputs = [new Port(s_output, s_number) { Limit = int.MaxValue }],
        };

    private static Graph Staged(int count, params ReadOnlySpan<(int From, int To)> links)
        => new(toSeq(Enumerable.Range(0, count)).Map(Stage).Strict(), toSeq(links.ToArray()).Distinct()
            .Map(static link => new Wire(new PortKey(Named(link.From), s_output), new PortKey(Named(link.To), s_input))).Strict());

    [Fact]
    public void AnAvoidingWireRunsFromPortToPortAtRightAnglesAndCrossesNoNode()
        => Gen.Int[2, 14].SelectMany(static count => Gen.Int[0, count - 1].Select(Gen.Int[0, count - 1]).Array[1, 2 * count].Select(links => (Count: count, Links: links)))
            .Sample(static sample => {
                Graph graph = Staged(sample.Count, sample.Links);
                PlacedGraph layout = s_avoiding.Solve(graph);
                Assert.All(graph.Wires, wire => {
                    Seq<Vector2> points = layout.Wires[wire.Identity].ThrowIfFail().Points;
                    Assert.Equal((layout.FindPort(wire.From).Map(static port => port.At), layout.FindPort(wire.To).Map(static port => port.At)), (points.Head, points.Last));
                    Assert.All(points.Zip(points.Tail), leg => {
                        Vector2 step = Vector2.Abs(leg.Second - leg.First);
                        SKRect span = new SKRect(leg.First.X, leg.First.Y, leg.Second.X, leg.Second.Y).Standardized;
                        Assert.InRange(float.Min(step.X, step.Y), 0f, 0.05f);
                        Assert.DoesNotContain(layout.Nodes, node => node.Box.IntersectsWith(span));
                    });
                });
            }, iter: 100);

    [Fact]
    public void AWireIsRefusedOnlyWhileAnotherNodeCoversItsPort() {
        Graph graph = Staged(3, (0, 1));
        Fin<WireRoute> Routed(Vector2 other) => s_avoiding.Solve(graph with {
            Placed = HashMap((Named(0), Vector2.Zero), (Named(1), new Vector2(200f, 0f)), (Named(2), other)),
        }).Wires[graph.Wires[0].Identity];

        Expect.FailedReason(Routed(new Vector2(160f, -10f)), GraphReason.Blocked);
        Assert.True(Routed(new Vector2(160f, 200f)).IsSucc);
    }

    [Fact]
    public void PlacedNodesKeepTheirSpotsWhileTheRestStayClearOfEveryNode()
        => Gen.Int[-300, 300].Array[4].Sample(static at => {
            HashMap<Key, Vector2> placed = HashMap((Named(0), new Vector2(at[0], at[1])), (Named(3), new Vector2(at[2], at[3])));
            PlacedGraph layout = s_avoiding.Solve(Staged(8, (0, 1), (1, 2), (1, 3), (3, 4), (4, 5), (2, 5), (6, 0)) with { Placed = placed });

            Assert.All(placed.AsIterable(), pin => Assert.Equal(pin.Value, layout.Positions[pin.Key]));
            Assert.All(layout.Nodes.Filter(node => !placed.ContainsKey(node.Value.Key)), free =>
                Assert.DoesNotContain(layout.Nodes, other => other.Value.Key != free.Value.Key && other.Box.IntersectsWith(free.Box)));
        }, iter: 100);

    [Fact]
    public void ARankThreeNodeSharesTheColumnThreeStagesDownWithOrWithoutAWire() {
        Graph graph = Staged(6, (0, 1), (1, 2), (2, 3), (0, 4));
        HashMap<Key, int> ranks = HashMap((Named(0), 0), (Named(4), 3), (Named(5), 3));
        HashMap<Key, Vector2> positions = s_avoiding.Solve(graph with { Nodes = graph.Nodes.Map(node => node with { Rank = ranks.Find(node.Key) }).Strict() }).Positions;

        Assert.All(Seq(1, 2, 3), index => Assert.True(positions[Named(index - 1)].X + 80f < positions[Named(index)].X));
        Assert.All(Seq(4, 5), index => Assert.Equal(positions[Named(3)].X, positions[Named(index)].X, 1e-3f));
    }

    [Fact]
    public void AWireFollowingThePointerEndsUnderItInEveryMode() {
        PlacedGraph layout = s_avoiding.Solve(Staged(3, (0, 1), (1, 2)));
        PortKey from = new(Named(0), s_output);
        Vector2 pointer = new(140f, 170f);

        Assert.All(RouteMode.Items, mode => {
            Seq<Vector2> points = layout.Route(new Wire(from, from) { Routing = mode }, pointer).ThrowIfFail().Points;
            Assert.Equal((layout.FindPort(from).Map(static port => port.At), Some(pointer)), (points.Head, points.Last));
        });
    }

    [Fact]
    public async Task AChangedGraphShowsTheLastLayoutUntilItsOwnIsReady() {
        using GraphLayoutSession session = new();
        PlacedGraph first = session.Solve(s_avoiding, Staged(21, (0, 20)));
        Graph next = Staged(22, (0, 21));

        Assert.Same(first, session.Solve(s_avoiding, next));
        _ = await session.State.Changed.Take(1).FoldReduce(unit, static (_, _) => unit).RunAsync(TestContext.Current.CancellationToken);
        Assert.True(await session.State.Read.RunAsync(TestContext.Current.CancellationToken) is (false, { IsNone: true }));
        Assert.Equal(22, session.Solve(s_avoiding, next).Nodes.Count);
    }
}
