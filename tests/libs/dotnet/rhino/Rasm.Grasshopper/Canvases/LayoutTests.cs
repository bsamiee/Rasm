using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.SpecialObjects;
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
    private static IO<RelayGraph> Arranged(PointF[] pivots, Seq<ObjectPlacement> placements, params Seq<(int Source, int Target)> wires)
        => from graph in RelayGraph.Of(pivots.Length, wires)
           from laid in IO.lift(() => Assert.All(graph.Relays, (relay, at) => {
               relay.Attributes.Pivot = pivots[at];
               relay.Attributes.Layout(Shape.Default);
           })).OnMainThread
           from arranged in graph.Document.Edit(("Arrange", "Relays"), DocumentEdit.Arrange(ObjectQuery.Everything, placements))
           select graph;

    private static Seq<PointF> Pivots(RelayGraph graph) => graph.Relays.Map(static relay => relay.Attributes.Pivot).Strict();

    private static Seq<RectangleF> Bounds(RelayGraph graph) => graph.Relays.Map(static relay => relay.Attributes.AggregateBounds).Strict();

    [Fact]
    public Task AJointAlignmentAndStackUsesVisualOrderAndUndoesInOneStep()
        => Gen.Int[1, 80].Select(Gen.Int[-500, 500]).SampleAsync(static async (gap, origin) => {
            PointF[] pivots = [new(origin + 375, 196), new(origin, 72), new(origin + 159, 121)];
            Seq<ObjectPlacement> row = [ObjectPlacement.Align(Orientation.Vertical, 0), ObjectPlacement.Space(Orientation.Horizontal, gap)];
            await RhinoHost.RunAsync((
                from graph in Arranged(pivots, row)
                let bounds = Bounds(graph)
                from repeated in graph.Document.Edit(("Arrange", "Relays"), DocumentEdit.Arrange(ObjectQuery.Everything, row))
                from observed in IO.lift(() => {
                    Assert.All(bounds, box => Assert.Equal(bounds[0].Top, box.Top, precision: 3));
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
            from graph in Arranged([new(300, 91), new(170, -30), new(-100, 16)], [ObjectPlacement.Space(Orientation.Horizontal)])
            from observed in IO.lift(() => Assert.Equal([new PointF(300, 91), new PointF(100, -30), new PointF(-100, 16)], Pivots(graph)))
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task LayeringAndLevellingAReversedWireKeepsTheFirstTiedPivotAnchored()
        => RhinoHost.RunAsync((
            from graph in Arranged([new(200, 121), new(200, 72)], [ObjectPlacement.Layered, ObjectPlacement.Level], (1, 0))
            from observed in IO.lift(() => {
                Assert.Equal(200f, Pivots(graph)[0].X);
                Assert.True(Bounds(graph)[1].Right < Bounds(graph)[0].Left);
                Assert.Equal(((IParameterAttributes)graph[1].Attributes).Outlet.Y, ((IParameterAttributes)graph[0].Attributes).Inlet.Y, precision: 3);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task SnappingAGroupAndOneOfItsMembersMovesEachMemberOnceAndLeavesItsNeighbourAlone()
        => RhinoHost.RunAsync((
            from graph in Arranged([new(-19, 32), new(56, -79), new(127, 163)], [])
            let container = new GroupObject()
            from grouped in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(container));
                Assert.All(graph.Relays.Take(2), relay => container.AddContent(relay.InstanceId));
            })
            from snapped in graph.Document.Edit(("Snap", "Group"), DocumentEdit.Arrange(
                Seq(container.InstanceId, graph[0].InstanceId), ObjectPlacement.SnapTo(SnapSpace.CreateOrthogonal(0, 0, 20, 30))))
            from observed in IO.lift(() => {
                Assert.Equal(2, snapped.ActionCount);
                Assert.Equal([new PointF(-20, 30), new PointF(60, -90), new PointF(127, 163)], Pivots(graph));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task TidyingSeparatesOverlappingNeighboursWithoutReversingThem()
        => RhinoHost.RunAsync((
            from graph in Arranged([new(30, 72), new(30, 73)], [ObjectPlacement.Tidy])
            from observed in IO.lift(() => {
                Assert.True(Bounds(graph)[0].Height > 1f);
                Assert.True(Bounds(graph)[0].Bottom <= Bounds(graph)[1].Top);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task FramingBringsTheWholeBoundsInsideAndLeavesAnInteriorObjectInPlace()
        => RhinoHost.RunAsync((
            from frame in IO.pure(new RectangleF(100, 100, 300, 250))
            from graph in Arranged([new(-100, 0), new(230, 205), new(500, 400)], [ObjectPlacement.Within(frame)])
            from observed in IO.lift(() => {
                Assert.All(Bounds(graph), box => Assert.True(frame.Contains(box)));
                Assert.Equal(new PointF(230, 205), Pivots(graph)[1]);
            })
            select unit).Bracket().OnMainThread);
}
