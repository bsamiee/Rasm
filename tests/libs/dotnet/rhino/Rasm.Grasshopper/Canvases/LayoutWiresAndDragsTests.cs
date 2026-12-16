using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Snap;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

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
                let placements = placed.Document.Undo.CentralUndoSequence.Count()
                from moved in Arrange(placed, [new ObjectPlacement.Align(Orientation.Horizontal, 0)])
                let aligned = Pivots(placed.Rows)
                let edges = placed.Rows.Map(static row => row.Attributes.AggregateBounds.Left).Strict()
                let repeated = !ObjectPlacement.Arranged(placed.Document, Objects(placed.Rows), [new ObjectPlacement.Align(Orientation.Horizontal, 0)], SnappingSettings.Current).IsEmpty
                let records = placed.Document.Undo.CentralUndoSequence.Count() - placements
                from undone in IO.lift(placed.Document.Undo.Undo)
                select (moved, repeated, pivots, aligned, Pivots(placed.Rows), edges, records)).Bracket().OnMainThread);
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
            from arranged in Arrange(placed, [new ObjectPlacement.Space(Orientation.Horizontal, Some(37))])
            select Seq(placed.Rows[1].Attributes.AggregateBounds.Left - placed.Rows[0].Attributes.AggregateBounds.Right,
                placed.Rows[2].Attributes.AggregateBounds.Left - placed.Rows[1].Attributes.AggregateBounds.Right)).Bracket().OnMainThread);
        Assert.All(gaps, static gap => Assert.Equal(37f, gap, precision: 3));
    }

    [Fact]
    public async Task LevelingAConnectedPairMakesOutletAndInletShareOneYCoordinate() {
        (float outlet, float inlet, Seq<float> originalX, Seq<float> finalX) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(31, 72), new PointF(190, 121))
            let xs = Pivots(placed.Rows).Map(static point => point.X)
            from connected in DocumentEdit.Apply(placed.Document, new VerbNoun("Wire", "Relays"), new DocumentEdit.Wire(new WireEdit.Connect(placed.Rows[0], placed.Rows[1])))
            from arranged in Arrange(placed, [new ObjectPlacement.Level()])
            select (((IParameterAttributes)placed.Rows[0].Attributes).Outlet.Y, ((IParameterAttributes)placed.Rows[1].Attributes).Inlet.Y,
                xs, Pivots(placed.Rows).Map(static point => point.X))).Bracket().OnMainThread);
        Assert.Equal(outlet, inlet, precision: 3);
        Assert.Equal(originalX, finalX);
    }

    [Fact]
    public async Task LayeringAReversedWireKeepsTheFirstObjectAnchoredWhenPivotsTie() {
        (float keptX, RectangleF source, RectangleF target) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(200, 121), new PointF(200, 72))
            from connected in DocumentEdit.Apply(placed.Document, new VerbNoun("Wire", "Relays"), new DocumentEdit.Wire(new WireEdit.Connect(placed.Rows[1], placed.Rows[0])))
            from arranged in Arrange(placed, [new ObjectPlacement.Layered()])
            select (placed.Rows[0].Attributes.Pivot.X, placed.Rows[1].Attributes.AggregateBounds, placed.Rows[0].Attributes.AggregateBounds)).Bracket().OnMainThread);
        Assert.Equal(200f, keptX, precision: 3);
        Assert.True(source.Right < target.Left);
    }

    [Fact]
    public async Task FramingMovesOutsideObjectsInsideWithoutChangingTheirSize() {
        RectangleF frame = new(100, 100, 200, 200);
        (Seq<RectangleF> prior, Seq<RectangleF> after) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(-100, 0), new PointF(500, 400))
            let before = placed.Rows.Map(static row => row.Attributes.AggregateBounds).Strict()
            from moved in Arrange(placed, [new ObjectPlacement.Frame(frame)])
            select (before, placed.Rows.Map(static row => row.Attributes.AggregateBounds).Strict())).Bracket().OnMainThread);
        Assert.All(after, box => Assert.True(frame.Contains(box)));
        Assert.Equal(prior.Map(static bounds => bounds.Size), after.Map(static bounds => bounds.Size));
    }

    [Fact]
    public async Task GridSnapsBothAxesToNearestRectangularGridNode() {
        Seq<PointF> final = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(19, 32), new PointF(56, 79))
            from arranged in Arrange(placed, [new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0, 0, 20, 30))])
            select Pivots(placed.Rows)).Bracket().OnMainThread);
        Assert.Equal(Seq(new PointF(20, 30), new PointF(60, 90)), final);
    }

    [Fact]
    public async Task SelectingAGroupArrangesItsMembersInsteadOfMovingTheGroupShell() {
        (Seq<PointF> members, PointF unrelated) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(19, 32), new PointF(56, 79), new PointF(127, 163))
            let container = new GroupObject()
            from added in DocumentEdit.Apply(placed.Document, new VerbNoun("Place", "Group"), new DocumentEdit.Place(new ObjectSource.Instance(container), PointF.Empty))
            from grouped in IO.lift(() => {
                container.AddContent(placed.Rows[0].InstanceId);
                container.AddContent(placed.Rows[1].InstanceId);
            })
            from arranged in Arrange(placed.Document, Seq<IDocumentObject>(container), [new ObjectPlacement.Grid(SnapSpace.CreateOrthogonal(0, 0, 20, 30))])
            select (Pivots(placed.Rows.Take(2)), placed.Rows[2].Attributes.Pivot)).Bracket().OnMainThread);
        Assert.Equal(Seq(new PointF(20, 30), new PointF(60, 90)), members);
        Assert.Equal(new PointF(127, 163), unrelated);
    }

    [Fact]
    public async Task TidySeparatesOverlappingVerticallyAdjacentObjectsWithoutReversingTheirOrder() {
        (bool initiallyOverlapping, bool moved, float firstBottom, float secondTop) = await RhinoHost.RunAsync((
            from placed in Relays(new PointF(30, 72), new PointF(30, 73))
            let overlap = placed.Rows[0].Attributes.AggregateBounds.Bottom > placed.Rows[1].Attributes.AggregateBounds.Top
            from arranged in Arrange(placed, [new ObjectPlacement.Tidy()])
            select (overlap, arranged, placed.Rows[0].Attributes.AggregateBounds.Bottom, placed.Rows[1].Attributes.AggregateBounds.Top)).Bracket().OnMainThread);
        Assert.True(initiallyOverlapping);
        Assert.True(moved);
        Assert.True(firstBottom <= secondTop);
    }

    // --- [ROUTING]

    [Fact]
    public async Task OrthogonalRoutesDistinguishFlatForwardBendsAndBackwardWraps() {
        (Polyline flat, Polyline forward, Polyline backward) = await RhinoHost.RunAsync(IO.lift(static () => (
            WireRoute.Orthogonal().Path(new(10, 20), new(110, 21)),
            WireRoute.Orthogonal().Path(new(10, 20), new(110, 90)),
            WireRoute.Orthogonal().Path(new(110, 20), new(10, 90)))));
        Assert.Equal([new Point3d(10, 20, 0), new Point3d(110, 21, 0)], [.. flat]);
        Assert.Equal([new Point3d(10, 20, 0), new Point3d(60, 20, 0), new Point3d(60, 90, 0), new Point3d(110, 90, 0)], [.. forward]);
        Assert.Equal([new Point3d(110, 20, 0), new Point3d(170, 20, 0), new Point3d(170, 150, 0), new Point3d(-50, 150, 0),
            new Point3d(-50, 90, 0), new Point3d(10, 90, 0)], [.. backward]);
    }

    [Fact]
    public async Task OversizedFilletClampsToTheShorterSegmentBesideAnOpenEndAndKeepsBothEndpoints() {
        (float cornerDistance, float startDistance, float endDistance, RectangleF bounds) = await RhinoHost.RunAsync(IO.lift(static () => {
            RoutedWire wire = new(s_roundedRoute, new PointF(0, 0), new PointF(10, 2));
            return (wire.DistanceTo(new PointF(10, 0)), wire.DistanceTo(new PointF(0, 0)), wire.DistanceTo(new PointF(10, 2)), wire.Bounds);
        }));
        float corner = 2f * (MathF.Sqrt(2f) - 1f);
        Assert.InRange(cornerDistance, corner - 1e-4f, corner + 0.1f);
        Assert.Equal(0f, startDistance);
        Assert.Equal(0f, endDistance);
        Assert.Equal(new RectangleF(0, 0, 10, 2), bounds);
    }

    [Fact]
    public async Task InvisibleRouteIsNotHitTestableEvenWhereItsLineCrossesTheBox() {
        (float distance, bool intersects) = await RhinoHost.RunAsync(IO.lift(static () => {
            RoutedWire wire = new(s_invisibleRoute, new PointF(0, 0), new PointF(100, 0));
            return (wire.DistanceTo(new PointF(50, 0)), wire.Intersects(new RectangleF(45, -5, 10, 10)));
        }));
        Assert.Equal(float.PositiveInfinity, distance);
        Assert.False(intersects);
    }

    [Fact]
    public async Task ASecondRouteFailsAsTakenAndClosingTheScopeRestoresTheNativeRoute() {
        (Fin<Unit> taken, Type? restored) = await RhinoHost.RunAsync(
            from refused in (WireRoute.Straight.Install
                >> IO.liftVAsync(static environment => WireRoute.Orthogonal().Install.Bracket().RunSafeAsync(environment))).Bracket()
            select (refused, WireShape.ShapeType));
        Assert.Equal(RhinoReason.Taken, taken.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Null(restored);
    }

    // --- [INPUTS]

    private static IO<(Document Document, Seq<Relay> Rows)> Relays(params PointF[] pivots)
        => from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
           let rows = toSeq(pivots).Map(static _ => new Relay()).Strict()
           from placed in DocumentEdit.Apply(document, new VerbNoun("Place", "Relays"), rows.Zip(toSeq(pivots), static (relay, pivot) => (DocumentEdit)new DocumentEdit.Place(new ObjectSource.Instance(relay), pivot)))
           from laid in IO.lift(() => rows.Zip(toSeq(pivots)).Iter(static held => {
               held.First.Attributes.Pivot = held.Second;
               held.First.Attributes.Layout(Shape.Default);
           }))
           select (document, rows);

    private static IO<bool> Arrange((Document Document, Seq<Relay> Rows) placed, Seq<ObjectPlacement> placements) => Arrange(placed.Document, Objects(placed.Rows), placements);

    private static IO<bool> Arrange(Document document, Seq<IDocumentObject> objects, Seq<ObjectPlacement> placements)
        => from moves in IO.lift(() => ObjectPlacement.Arranged(document, objects, placements, SnappingSettings.Current))
           from applied in DocumentEdit.Apply(document, new VerbNoun("Arrange", "Objects"), new DocumentEdit.Arrange(new ObjectQuery.Ids(objects.Map(static item => item.InstanceId)), placements))
           select !moves.IsEmpty;

    private static Seq<IDocumentObject> Objects(Seq<Relay> rows) => rows.Map(static row => (IDocumentObject)row).Strict();

    private static Seq<PointF> Pivots(Seq<Relay> rows) => rows.Map(static row => row.Attributes.Pivot).Strict();

    // --- [SHAPES]

    private static readonly WireRoute s_roundedRoute = new(static (source, target) => [new(source.X, source.Y, 0), new(target.X, source.Y, 0), new(target.X, target.Y, 0)]) { Radius = 100f };

    private static readonly WireRoute s_invisibleRoute = WireRoute.Straight with {
        Opacity = static (ends, length) => (ends.IsNone, length) switch {
            (true, > 0f) => 0f,
            _ => 1f,
        },
    };
}
