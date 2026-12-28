using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Snap;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class LayoutTests {
    private static IO<RelayGraph> Placed(PointF[] pivots, params Seq<(int Source, int Target)> wires)
        => from graph in RelayGraph.Of(pivots.Length, wires)
           from laid in IO.lift(() => Assert.All(graph.Relays, (relay, at) => {
               relay.Attributes.Pivot = pivots[at];
               relay.Attributes.Layout(Shape.Default);
           })).OnMainThread
           select graph;

    private static IO<EditResult> Arranged(RelayGraph graph, params Seq<ObjectPlacement> placements)
        => graph.Document.Edit(("Arrange", "Relays"), DocumentEdit.Arrange(ObjectQuery.Everything, placements));

    private static Seq<PointF> Pivots(RelayGraph graph) => graph.Relays.Map(static relay => relay.Attributes.Pivot).Strict();

    private static Seq<RectangleF> Bounds(RelayGraph graph) => graph.Relays.Map(static relay => relay.Attributes.AggregateBounds).Strict();

    [Fact]
    public Task AJointAlignmentAndStackUsesVisualOrderAndUndoesInOneStep()
        => Gen.Int[1, 80].Select(Gen.Int[-500, 500]).SampleAsync(static async (gap, origin) => {
            PointF[] pivots = [new(origin + 375, 196), new(origin, 72), new(origin + 159, 121)];
            Seq<ObjectPlacement> row = [new ObjectPlacement.Align(Orientation.Vertical, 0), new ObjectPlacement.Stack(Orientation.Horizontal, gap)];
            await RhinoHost.RunAsync((
                from graph in Placed(pivots)
                from stacked in Arranged(graph, row)
                let bounds = Bounds(graph)
                from repeated in Arranged(graph, row)
                from observed in IO.lift(() => {
                    Assert.All(bounds, box => Assert.Equal(bounds[1].Top, box.Top, precision: 3));
                    Assert.Equal(gap, bounds[2].Left - bounds[1].Right, precision: 3);
                    Assert.Equal(gap, bounds[0].Left - bounds[2].Right, precision: 3);
                    Assert.True(repeated.Node.IsNone);
                    graph.Document.Undo.Undo();
                    Assert.Equal(pivots, Pivots(graph));
                })
                select unit).Bracket().OnMainThread);
        });

    [Fact]
    public Task DistributionWithoutAFixedGapKeepsTheOuterEdgesAndEqualisesTheSpaceBetweenNeighbours()
        => RhinoHost.RunAsync((
            from graph in Placed([new(300, 91), new(170, -30), new(-100, 16)])
            from distributed in Arranged(graph, new ObjectPlacement.Distribute(Orientation.Horizontal))
            from observed in IO.lift(() => Assert.Equal([new PointF(300, 91), new PointF(100, -30), new PointF(-100, 16)], Pivots(graph)))
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task LayeringAndLevellingAReversedWireKeepsTheFirstTiedPivotAnchored()
        => RhinoHost.RunAsync((
            from graph in Placed([new(200, 121), new(200, 72)], (1, 0))
            from layered in Arranged(graph, new ObjectPlacement.Layered(), new ObjectPlacement.Level())
            from observed in IO.lift(() => {
                Assert.Equal(200f, Pivots(graph)[0].X);
                Assert.True(Bounds(graph)[1].Right < Bounds(graph)[0].Left);
                Assert.Equal(((IParameterAttributes)graph[1].Attributes).Outlet.Y, ((IParameterAttributes)graph[0].Attributes).Inlet.Y, precision: 3);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task SelectingAGroupAndOneOfItsMembersSnapsEachMemberOnceAndLeavesItsNeighbourAlone()
        => RhinoHost.RunAsync((
            from graph in Placed([new(-19, 32), new(56, -79), new(127, 163)])
            let container = new GroupObject()
            from grouped in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(container));
                Assert.All(graph.Relays.Take(2), relay => container.AddContent(relay.InstanceId));
            })
            let grid = new ObjectPlacement.SnapTo(SnapSpace.CreateOrthogonal(0, 0, 20, 30))
            let moves = ObjectPlacement.Arranged(graph.Document, [container, graph[0]], [grid], SnappingSettings.Default)
            from snapped in graph.Document.Edit(("Snap", "Group"), DocumentEdit.Arrange(Seq(container.InstanceId, graph[0].InstanceId), grid))
            from observed in IO.lift(() => {
                Assert.Equal([0, 1], moves.Map(move => graph.At(move.Object.InstanceId)));
                Assert.Equal([new PointF(-20, 30), new PointF(60, -90), new PointF(127, 163)], Pivots(graph));
                graph.Document.Undo.Undo();
                Assert.Equal([new PointF(-19, 32), new PointF(56, -79), new PointF(127, 163)], Pivots(graph));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task MovingAGroupCarriesItsMembersAndTheWholeDockOfASliderInOneUndoStep()
        => RhinoHost.RunAsync((
            from graph in Placed([new(-19, 32), new(56, -79), new(127, 163), new(300, 163)])
            let container = new GroupObject()
            from grouped in IO.lift(() => {
                Guid dock = Guid.NewGuid();
                Assert.True(graph.Document.Objects.Add(container));
                Assert.All(graph.Relays.Take(2), relay => container.AddContent(relay.InstanceId));
                Assert.All(graph.Relays.Skip(1).Take(2), relay => relay.CustomValues.Set("Attr.Platoon", dock));
            })
            from moved in graph.Document.Edit(("Move", "Group"), DocumentEdit.Move(Seq(container.InstanceId, graph[0].InstanceId), new SizeF(10, -4)))
            from observed in IO.lift(() => {
                Assert.Equal([new PointF(-9, 28), new PointF(66, -83), new PointF(137, 159), new PointF(300, 163)], Pivots(graph));
                graph.Document.Undo.Undo();
                Assert.Equal([new PointF(-19, 32), new PointF(56, -79), new PointF(127, 163), new PointF(300, 163)], Pivots(graph));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task TidySeparatesOverlappingNeighboursWithoutReversingThem()
        => RhinoHost.RunAsync((
            from graph in Placed([new(30, 72), new(30, 73)])
            let overlap = Bounds(graph)[0].Bottom - Bounds(graph)[1].Top
            from tidied in Arranged(graph, new ObjectPlacement.Tidy())
            from observed in IO.lift(() => {
                Assert.True(overlap > 0f);
                Assert.True(Bounds(graph)[0].Bottom <= Bounds(graph)[1].Top);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task FramingConstrainsTheEntireBoundsAndLeavesAnInteriorObjectInPlace()
        => RhinoHost.RunAsync((
            from graph in Placed([new(-100, 0), new(230, 205), new(500, 400)])
            let frame = new RectangleF(100, 100, 300, 250)
            let sizes = Bounds(graph).Map(static box => box.Size).Strict()
            from framed in Arranged(graph, new ObjectPlacement.Within(frame))
            from observed in IO.lift(() => {
                Assert.All(Bounds(graph), box => Assert.True(frame.Contains(box)));
                Assert.Equal(sizes, Bounds(graph).Map(static box => box.Size));
                Assert.Equal(new PointF(230, 205), Pivots(graph)[1]);
            })
            select unit).Bracket().OnMainThread);
}
