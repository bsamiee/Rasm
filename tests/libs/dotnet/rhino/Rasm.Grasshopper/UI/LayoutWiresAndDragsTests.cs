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
using Rasm.Grasshopper.Doc;
using Rasm.Grasshopper.UI;
using Rasm.RhinoCommon;
using Rasm.Traversals;
using Xunit;

namespace Rasm.Grasshopper.Tests.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class LayoutWiresAndDragsTests {

    // --- [PLACEMENTS]

    [Fact]
    public async Task AligningLeftEdgesLeavesYUnchangedRecordsOneUndoAndIsIdempotent() {
        (bool changed, bool noOp, Seq<PointF> prior, Seq<PointF> result, Seq<PointF> restored, Seq<float> leftEdges, int history) =
            await RhinoHost.RunAsync((
                from placed in Relays(new PointF(31, 72), new PointF(190, 121), new PointF(406, 196))
                let pivots = Pivots(placed.Rows)
                from moved in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Align(Orientation.Horizontal, 0)])
                let aligned = Pivots(placed.Rows)
                let edges = placed.Rows.Map(static row => row.Attributes.AggregateBounds.Left).Strict()
                from repeated in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Align(Orientation.Horizontal, 0)])
                let records = placed.Document.Undo.CentralUndoSequence.Count()
                from undone in IO.lift(placed.Document.Undo.Undo)
                select (moved, repeated, pivots, aligned, Pivots(placed.Rows), edges, records)).Bracket().OnUiThread());
        Assert.True(changed);
        Assert.False(noOp);
        Assert.All(leftEdges, edge => Assert.Equal(leftEdges[0], edge, precision: 3));
        Assert.Equal(prior.Map(static point => point.Y), result.Map(static point => point.Y));
        Assert.Equal(prior, restored);
        Assert.Equal(1, history);
    }

    [Fact]
    public async Task StackingSetsTheSpecifiedGapBetweenAdjacentObjectBounds() {
        Seq<float> gaps = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(31, 72), new PointF(190, 121), new PointF(406, 196))
            from arranged in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Space(Orientation.Horizontal, Some(37))])
            select Seq(placed.Rows[1].Attributes.AggregateBounds.Left - placed.Rows[0].Attributes.AggregateBounds.Right,
                placed.Rows[2].Attributes.AggregateBounds.Left - placed.Rows[1].Attributes.AggregateBounds.Right)).Bracket().OnUiThread());
        Assert.All(gaps, static gap => Assert.Equal(37f, gap, precision: 3));
    }

    [Fact]
    public async Task LevelingAConnectedPairMakesOutletAndInletShareOneYCoordinate() {
        (float outlet, float inlet, Seq<float> originalX, Seq<float> finalX) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(31, 72), new PointF(190, 121))
            let xs = Pivots(placed.Rows).Map(static point => point.X)
            from connected in DocumentEdits.Connect(placed.Rows[0], placed.Rows[1], ActionList.Empty)
            from arranged in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Level()])
            select (((IParameterAttributes)placed.Rows[0].Attributes).Outlet.Y, ((IParameterAttributes)placed.Rows[1].Attributes).Inlet.Y,
                xs, Pivots(placed.Rows).Map(static point => point.X))).Bracket().OnUiThread());
        Assert.Equal(outlet, inlet, precision: 3);
        Assert.Equal(originalX, finalX);
    }

    [Fact]
    public async Task LayeringAReversedWireKeepsTheFirstObjectAnchoredWhenPivotsTie() {
        (float keptX, RectangleF source, RectangleF target) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(200, 121), new PointF(200, 72))
            from connected in DocumentEdits.Connect(placed.Rows[1], placed.Rows[0], ActionList.Empty)
            from arranged in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Layered()])
            select (placed.Rows[0].Attributes.Pivot.X, placed.Rows[1].Attributes.AggregateBounds, placed.Rows[0].Attributes.AggregateBounds)).Bracket().OnUiThread());
        Assert.Equal(200f, keptX, precision: 3);
        Assert.True(source.Right < target.Left);
    }

    [Fact]
    public async Task FramingMovesOutsideObjectsInsideWithoutChangingTheirSize() {
        RectangleF frame = new(100, 100, 200, 200);
        (Seq<RectangleF> prior, Seq<RectangleF> after) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(-100, 0), new PointF(500, 400))
            let before = placed.Rows.Map(static row => row.Attributes.AggregateBounds).Strict()
            from moved in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Frame(frame)])
            select (before, placed.Rows.Map(static row => row.Attributes.AggregateBounds).Strict())).Bracket().OnUiThread());
        Assert.All(after, box => Assert.True(frame.Contains(box)));
        Assert.Equal(prior.Map(static bounds => bounds.Size), after.Map(static bounds => bounds.Size));
    }

    [Fact]
    public async Task GridSnapsBothAxesToNearestRectangularGridNode() {
        Seq<PointF> final = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(19, 32), new PointF(56, 79))
            from arranged in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0, 0, 20, 30))])
            select Pivots(placed.Rows)).Bracket().OnUiThread());
        Assert.Equal(Seq(new PointF(20, 30), new PointF(60, 90)), final);
    }

    [Fact]
    public async Task SelectingAGroupArrangesItsMembersInsteadOfMovingTheGroupShell() {
        (Seq<PointF> members, PointF unrelated) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(19, 32), new PointF(56, 79), new PointF(127, 163))
            from container in DocumentEdits.Add(placed.Document, new GroupObject())
            from grouped in IO.lift(() => {
                container.AddContent(placed.Rows[0].InstanceId);
                container.AddContent(placed.Rows[1].InstanceId);
            })
            from arranged in Placements.Arrange(placed.Document, [container.InstanceId], [new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0, 0, 20, 30))])
            select (Pivots(placed.Rows.Take(2)), placed.Rows[2].Attributes.Pivot)).Bracket().OnUiThread());
        Assert.Equal(Seq(new PointF(20, 30), new PointF(60, 90)), members);
        Assert.Equal(new PointF(127, 163), unrelated);
    }

    [Fact]
    public async Task TidySeparatesOverlappingVerticallyAdjacentObjectsWithoutReversingTheirOrder() {
        (bool initiallyOverlapping, bool moved, float firstBottom, float secondTop) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(30, 72), new PointF(30, 73))
            let overlap = placed.Rows[0].Attributes.AggregateBounds.Bottom > placed.Rows[1].Attributes.AggregateBounds.Top
            from arranged in Placements.Arrange(placed.Document, Ids(placed.Rows), [new ObjectPlacement.Tidy()])
            select (overlap, arranged, placed.Rows[0].Attributes.AggregateBounds.Bottom, placed.Rows[1].Attributes.AggregateBounds.Top)).Bracket().OnUiThread());
        Assert.True(initiallyOverlapping);
        Assert.True(moved);
        Assert.True(firstBottom <= secondTop);
    }

    // --- [ROUTING]

    [Fact]
    public async Task OrthogonalRoutesDistinguishFlatForwardBendsAndBackwardWraps() {
        (Polyline flat, Polyline forward, Polyline backward) = await RhinoHost.RunAsync(IO.lift(static () => (
            OrthogonalRoute.Route(new(10, 20), new(110, 21)),
            OrthogonalRoute.Route(new(10, 20), new(110, 90)),
            OrthogonalRoute.Route(new(110, 20), new(10, 90)))));
        Assert.Equal([new Point3d(10, 20, 0), new Point3d(110, 21, 0)], [.. flat]);
        Assert.Equal([new Point3d(10, 20, 0), new Point3d(60, 20, 0), new Point3d(60, 90, 0), new Point3d(110, 90, 0)], [.. forward]);
        Assert.Equal([new Point3d(110, 20, 0), new Point3d(170, 20, 0), new Point3d(170, 150, 0), new Point3d(-50, 150, 0),
            new Point3d(-50, 90, 0), new Point3d(10, 90, 0)], [.. backward]);
    }

    [Fact]
    public async Task OversizedFilletClampsToHalfTheShorterSegmentAndKeepsBothEndpoints() {
        (float cornerDistance, float startDistance, float endDistance, RectangleF bounds) = await RhinoHost.RunAsync(IO.lift(static () => {
            RoutedWire<RoundedRoute> wire = new(new PointF(0, 0), new PointF(10, 2));
            return (wire.DistanceTo(new PointF(10, 0)), wire.DistanceTo(new PointF(0, 0)), wire.DistanceTo(new PointF(10, 2)), wire.Bounds);
        }));
        Assert.InRange(cornerDistance, 0.3f, 0.5f);
        Assert.Equal(0f, startDistance);
        Assert.Equal(0f, endDistance);
        Assert.Equal(new RectangleF(0, 0, 10, 2), bounds);
    }

    [Fact]
    public async Task InvisibleRouteIsNotHitTestableEvenWhereItsLineCrossesTheBox() {
        (float distance, bool intersects) = await RhinoHost.RunAsync(IO.lift(static () => {
            RoutedWire<InvisibleRoute> wire = new(new PointF(0, 0), new PointF(100, 0));
            return (wire.DistanceTo(new PointF(50, 0)), wire.Intersects(new RectangleF(45, -5, 10, 10)));
        }));
        Assert.Equal(float.PositiveInfinity, distance);
        Assert.False(intersects);
    }

    [Fact]
    public async Task ASecondRouteFailsAsTakenAndClosingTheScopeRestoresTheNativeRoute() {
        (Fin<Unit> taken, Type? restored) = await RhinoHost.RunAsync(
            from refused in (Wires.Route<StraightRoute>()
                >> IO.liftAsync(static () => Wires.Route<OrthogonalRoute>().Bracket().RunSafeAsync().AsTask())).Bracket()
            select (refused, WireShape.ShapeType));
        Assert.Equal(RhinoReason.Taken, taken.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Null(restored);
    }

    // --- [INPUTS]

    private static IO<(Document Document, Seq<Relay> Rows)> Relays(params PointF[] pivots)
        => from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
           from rows in toSeq(pivots).MapM(pivot => DocumentEdits.Add(document, new Relay()).Bind(relay => IO.lift(() => {
               relay.Attributes.Pivot = pivot;
               relay.Attributes.Layout(Shape.Default);
               return relay;
           })))
           select (document, rows);

    private static Seq<Guid> Ids(Seq<Relay> rows) => rows.Map(static row => row.InstanceId).Strict();

    private static Seq<PointF> Pivots(Seq<Relay> rows) => rows.Map(static row => row.Attributes.Pivot).Strict();
}

// --- [SHAPES] --------------------------------------------------------------------------

internal readonly struct RoundedRoute : IWireRoute {
    public static float Radius => 100f;
    public static Polyline Route(PointF source, PointF target) => [new(source.X, source.Y, 0), new(target.X, source.Y, 0), new(target.X, target.Y, 0)];
}

internal readonly struct InvisibleRoute : IWireRoute {
    public static Polyline Route(PointF source, PointF target) => StraightRoute.Route(source, target);
    public static float Opacity(Func<Option<(IParameter Source, IParameter Target)>> ends, float length)
        => (ends().IsNone, length) switch {
            (true, > 0f) => 0f,
            _ => 1f,
        };
}
