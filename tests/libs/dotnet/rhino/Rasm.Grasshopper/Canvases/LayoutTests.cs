using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Snap;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class LayoutTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AJointAlignmentAndStackUsesVisualOrderAndUndoesInOneStep()
        => Gen.Int[1, 80].Select(Gen.Int[-500, 500]).SampleAsync(static async (gap, origin) => {
            PointF[] initial = [new(origin + 375, 196), new(origin, 72), new(origin + 159, 121)];
            await RhinoHost.RunAsync((
                from graph in Relays(initial)
                let edit = new DocumentEdit.Arrange(new ObjectQuery.Everything(),
                    new ObjectPlacement.Align(Orientation.Vertical, 0), new ObjectPlacement.Space(Orientation.Horizontal, Some(gap)))
                from arranged in DocumentEdit.Apply(graph.Document, ("Stack", "Row"), edit)
                let bounds = graph.Rows.Map(static row => row.Attributes.AggregateBounds).Strict()
                from repeated in DocumentEdit.Apply(graph.Document, ("Stack", "Row"), edit)
                from observed in IO.lift(() => {
                    Assert.Equal(bounds[1].Top, bounds[0].Top, precision: 3);
                    Assert.Equal(bounds[1].Top, bounds[2].Top, precision: 3);
                    Assert.Equal(gap, bounds[2].Left - bounds[1].Right, precision: 3);
                    Assert.Equal(gap, bounds[0].Left - bounds[2].Right, precision: 3);
                    Assert.True(repeated.Node.IsNone);
                    graph.Document.Undo.Undo();
                    Assert.Equal(initial, graph.Rows.Map(static row => row.Attributes.Pivot));
                })
                select unit).Bracket().OnMainThread);
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task DistributionWithoutAFixedGapKeepsTheOuterEdgesAndEqualisesTheSpaceBetweenNeighbours()
        => RhinoHost.RunAsync((
            from graph in Relays(new PointF(300, 91), new PointF(170, -30), new PointF(-100, 16))
            from placed in DocumentEdit.Apply(graph.Document, ("Distribute", "Row"),
                new DocumentEdit.Arrange(new ObjectQuery.Everything(), new ObjectPlacement.Space(Orientation.Horizontal, None)))
            from observed in IO.lift(() => Assert.Equal([new PointF(300, 91), new PointF(100, -30), new PointF(-100, 16)],
                graph.Rows.Map(static row => row.Attributes.Pivot)))
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task LayeringAndLevellingAReversedWireKeepsTheFirstTiedPivotAnchored()
        => RhinoHost.RunAsync((
            from graph in Relays(new PointF(200, 121), new PointF(200, 72))
            let source = graph.Rows[1]
            let target = graph.Rows[0]
            from connected in IO.lift(() => Assert.True(Connections.Connect(source, target, ActionList.Empty)))
            from arranged in DocumentEdit.Apply(graph.Document, ("Arrange", "Pair"),
                new DocumentEdit.Arrange(new ObjectQuery.Everything(), new ObjectPlacement.Layered(), new ObjectPlacement.Level()))
            from observed in IO.lift(() => {
                Assert.Equal(200f, target.Attributes.Pivot.X);
                Assert.True(source.Attributes.AggregateBounds.Right < target.Attributes.AggregateBounds.Left);
                Assert.Equal(((IParameterAttributes)source.Attributes).Outlet.Y, ((IParameterAttributes)target.Attributes).Inlet.Y, precision: 3);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task SelectingAGroupAndOneOfItsMembersSnapsEachMemberOnceAndLeavesItsNeighbourAlone()
        => RhinoHost.RunAsync((
            from graph in Relays(new PointF(-19, 32), new PointF(56, -79), new PointF(127, 163))
            let grouping = new GroupObject()
            from grouped in IO.lift(() => {
                Assert.True(graph.Document.Objects.Add(grouping));
                grouping.AddContent(graph.Rows[0].InstanceId);
                grouping.AddContent(graph.Rows[1].InstanceId);
            })
            let grid = new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0, 0, 20, 30))
            let moves = ObjectPlacement.Arranged(graph.Document, [grouping, graph.Rows[0]], [grid], SnappingSettings.Default)
            from arranged in DocumentEdit.Apply(graph.Document, ("Snap", "Group"),
                new DocumentEdit.Arrange(new ObjectQuery.Ids(grouping.InstanceId, graph.Rows[0].InstanceId), grid))
            from observed in IO.lift(() => {
                Assert.Equal([graph.Rows[0].InstanceId, graph.Rows[1].InstanceId], moves.Map(static move => move.Object.InstanceId));
                Assert.Equal([new PointF(-20, 30), new PointF(60, -90), new PointF(127, 163)], graph.Rows.Map(static row => row.Attributes.Pivot));
                graph.Document.Undo.Undo();
                Assert.Equal([new PointF(-19, 32), new PointF(56, -79), new PointF(127, 163)], graph.Rows.Map(static row => row.Attributes.Pivot));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task TidySeparatesOverlappingNeighboursWithoutReversingThem()
        => RhinoHost.RunAsync((
            from graph in Relays(new PointF(30, 72), new PointF(30, 73))
            let before = graph.Rows[0].Attributes.AggregateBounds.Bottom - graph.Rows[1].Attributes.AggregateBounds.Top
            from arranged in DocumentEdit.Apply(graph.Document, ("Tidy", "Pair"), new DocumentEdit.Arrange(new ObjectQuery.Everything(), new ObjectPlacement.Tidy()))
            from observed in IO.lift(() => {
                Assert.True(before > 0);
                Assert.True(graph.Rows[0].Attributes.AggregateBounds.Bottom <= graph.Rows[1].Attributes.AggregateBounds.Top);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task FramingConstrainsTheEntireBoundsAndLeavesAnInteriorObjectInPlace()
        => RhinoHost.RunAsync((
            from graph in Relays(new PointF(-100, 0), new PointF(230, 205), new PointF(500, 400))
            let frame = new RectangleF(100, 100, 300, 250)
            let sizes = graph.Rows.Map(static row => row.Attributes.AggregateBounds.Size).Strict()
            from arranged in DocumentEdit.Apply(graph.Document, ("Frame", "Row"), new DocumentEdit.Arrange(new ObjectQuery.Everything(), new ObjectPlacement.Frame(frame)))
            from observed in IO.lift(() => {
                Assert.All(graph.Rows, row => Assert.True(frame.Contains(row.Attributes.AggregateBounds)));
                Assert.Equal(sizes, graph.Rows.Map(static row => row.Attributes.AggregateBounds.Size));
                Assert.Equal(new PointF(230, 205), graph.Rows[1].Attributes.Pivot);
            })
            select unit).Bracket().OnMainThread);

    private static IO<(Document Document, Seq<Relay> Rows)> Relays(params PointF[] pivots)
        => from document in GrasshopperHost.Inert
           let rows = toSeq(pivots).Map(point => {
               Relay relay = new();
               Assert.True(document.Objects.Add(relay));
               relay.Attributes.Pivot = point;
               relay.Attributes.Layout(Shape.Default);
               return relay;
           }).Strict()
           select (document, rows);
}
