using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

public sealed class SolidEditTests {
    [Theory]
    [InlineData(5d, 6d, 11d)]
    [InlineData(-5d, 1d, 6d)]
    public async Task CappedExtrusionOfAnOffsetHoleFollowsSignedHeightInItsOwnPlane(double height, double minX, double maxX) {
        Plane plane = new(new Point3d(6, -4, 7), Vector3d.YAxis, Vector3d.ZAxis);
        using PolylineCurve outer = new(new Rectangle3d(plane, new Interval(0, 4), new Interval(0, 3)).ToPolyline());
        using PolylineCurve inner = new(new Rectangle3d(plane, new Interval(2, 3), new Interval(0.5, 2.5)).ToPolyline());
        using Extrusion extruded = await RhinoHost.RunAsync(new ProfileExtrusion.Nested(plane, height).Run(ModelGrid.Model, [outer, inner]).Bind(static made => made.Only));
        using Brep? converted = extruded.ToBrep();
        Brep solid = Assert.IsType<Brep>(converted);
        Assert.True(solid.IsValidWithLog(out string solidLog), solidLog);
        Assert.True(solid.IsSolid);
        Assert.Equal(50d, solid.GetVolume(), 120d * ModelGrid.Model.Absolute);
        BoundingBox bounds = solid.GetBoundingBox(accurate: true);
        Assert.InRange(bounds.Min.DistanceTo(new Point3d(minX, -4, 7)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(bounds.Max.DistanceTo(new Point3d(maxX, 0, 10)), 0d, ModelGrid.Model.Absolute);
        Assert.False(solid.IsPointInside(new Point3d((minX + maxX) / 2d, -1.5, 8.5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(solid.IsPointInside(new Point3d((minX + maxX) / 2d, -3.5, 8.5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.Equal(plane.Origin, outer.PointAtStart);
    }

    [Fact]
    public async Task UncappedProfileWithAHoleHasOnlyTheTwoLateralWalls() {
        Plane plane = Plane.WorldXY;
        using PolylineCurve outer = new(new Rectangle3d(plane, new Interval(0, 4), new Interval(0, 3)).ToPolyline());
        using PolylineCurve inner = new(new Rectangle3d(plane, new Interval(2, 3), new Interval(0.5, 2.5)).ToPolyline());
        using Extrusion extruded = await RhinoHost.RunAsync(new ProfileExtrusion.Nested(plane, 5d) { Cap = false }.Run(ModelGrid.Model, [outer, inner])
            .Bind(static made => made.Only));
        using Brep? converted = extruded.ToBrep();
        Brep open = Assert.IsType<Brep>(converted);
        Assert.True(open.IsValidWithLog(out string openLog), openLog);
        Assert.False(open.IsSolid);
        Assert.Equal(100d, open.GetArea(), 20d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task RemovingAnOuterLoopFailsAsMismatchedAtTheRequestedLoop() {
        using Brep? created = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        Brep box = Assert.IsType<Brep>(created);
        int outer = box.Loops.First(static loop => loop.LoopType is BrepLoopType.Outer).LoopIndex;
        Fault<RhinoReason> fault = (await new BrepEdit.RemoveHoles { Loops = Some(Seq(outer)) }.Stepped(ModelGrid.Model).Run(box).RequireFailureAsync())
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(0)), (fault.Reason, fault.Index));
        Assert.Equal(192d, box.GetVolume(), 208d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task RemovingAnInnerLoopFillsOnlyItsHoleOnACopy() {
        using PolylineCurve outer = new(new Rectangle3d(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6)).ToPolyline());
        using PolylineCurve inner = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 4), new Interval(1, 4)).ToPolyline());
        using Brep source = Assert.Single(Brep.CreatePlanarBreps([outer, inner], ModelGrid.Model.Absolute));
        int hole = Assert.Single(source.Loops, static loop => loop.LoopType is BrepLoopType.Inner).LoopIndex;
        using Brep filled = await RhinoHost.RunAsync(new BrepEdit.RemoveHoles { Loops = Some(Seq(hole)) }.Run(ModelGrid.Model, source).Bind(static made => made.Only));
        Assert.True(filled.IsValidWithLog(out string filledLog), filledLog);
        Assert.Equal(48d, filled.GetArea(), 28d * ModelGrid.Model.Absolute);
        Assert.Equal(BrepLoopType.Outer, Assert.Single(filled.Loops).LoopType);
        Assert.Equal(42d, source.GetArea(), 38d * ModelGrid.Model.Absolute);
        Assert.Equal(2, source.Loops.Count);
    }

    [Fact]
    public async Task DisjointPiecesReturnEachSolidWithItsOwnOriginalFacesAndVolume() {
        using Brep? created = new Box(new BoundingBox(0, 0, 0, 2, 3, 4)).ToBrep();
        Brep joined = Assert.IsType<Brep>(created);
        using Brep right = new Box(new BoundingBox(10, 0, 0, 13, 4, 5)).ToBrep();
        joined.Append(right);
        using BrepPieces pieces = await RhinoHost.RunAsync(new BrepCut.IntoPieces(new BrepPartition.Disjoint()).Run(ModelGrid.Model, joined));
        Assert.Equal(2, pieces.Values.Count);
        Assert.Equal(Enumerable.Range(0, 12), pieces.Sources.Flatten().Order());
        Assert.All(
            pieces.Values.Zip(pieces.Sources, static (piece, faces) => (Piece: piece, Faces: faces))
                .OrderBy(static entry => entry.Piece.GetBoundingBox(accurate: true).Min.X)
                .Index(),
            static entry => {
                Assert.True(entry.Item.Piece.IsValidWithLog(out string pieceLog), pieceLog);
                Assert.True(entry.Item.Piece.IsSolid);
                Assert.Equal(entry.Index is 0 ? 24d : 60d, entry.Item.Piece.GetVolume(), entry.Item.Piece.GetArea() * ModelGrid.Model.Absolute);
                Assert.Equal(Enumerable.Range(6 * entry.Index, 6), entry.Item.Faces.Order());
            });
        Assert.Equal(12, joined.Faces.Count);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ConnectingPerpendicularFacesExtendsBothToTheirCommonIntersection(bool picks) {
        using Brep? horizontalSheet = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(4, 0, 0), new Point3d(4, 3, 0), new Point3d(0, 3, 0), ModelGrid.Model.Absolute);
        using Brep? verticalSheet = Brep.CreateFromCornerPoints(new Point3d(6, 0, 2), new Point3d(6, 3, 2), new Point3d(6, 3, 5), new Point3d(6, 0, 5), ModelGrid.Model.Absolute);
        Brep first = Assert.IsType<Brep>(horizontalSheet);
        Brep second = Assert.IsType<Brep>(verticalSheet);
        Point3d pick0 = new(4, 1.5, 0);
        Point3d pick1 = new(6, 1.5, 2);
        EdgePick edge0 = new(Assert.Single(first.Edges, edge => edge.PointAt(edge.Domain.Mid).DistanceTo(pick0) <= ModelGrid.Model.Absolute));
        EdgePick edge1 = new(Assert.Single(second.Edges, edge => edge.PointAt(edge.Domain.Mid).DistanceTo(pick1) <= ModelGrid.Model.Absolute));
        using Shapes<Brep> extended = await RhinoHost.RunAsync(new EdgeJoint.Connect { Picks = picks ? Some((pick0, pick1)) : None }.Run(ModelGrid.Model, (edge0, edge1)));
        Brep horizontal = extended.Values[0];
        Brep vertical = extended.Values[1];
        Assert.True(horizontal.IsValidWithLog(out string horizontalLog), horizontalLog);
        Assert.True(vertical.IsValidWithLog(out string verticalLog), verticalLog);
        Assert.Equal(18d, horizontal.GetArea(), 18d * ModelGrid.Model.Absolute);
        Assert.Equal(15d, vertical.GetArea(), 16d * ModelGrid.Model.Absolute);
        Assert.Single(horizontal.Edges, static edge => edge.PointAt(edge.Domain.Mid).DistanceTo(new Point3d(6, 1.5, 0)) <= ModelGrid.Model.Absolute);
        Assert.Single(vertical.Edges, static edge => edge.PointAt(edge.Domain.Mid).DistanceTo(new Point3d(6, 1.5, 0)) <= ModelGrid.Model.Absolute);
        Assert.Equal(12d, first.GetArea(), ModelGrid.Model.Absolute);
        Assert.Equal(9d, second.GetArea(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task WireCutThroughAnInteriorRectanglePartitionsTheSolidIntoAnalyticVolumes() {
        using Brep? created = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        Brep source = Assert.IsType<Brep>(created);
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 5), new Interval(1, 3)).ToPolyline());
        using BrepPieces pieces = await RhinoHost.RunAsync(new BrepCut.ByWire(new WireCutter.Closed(IterableNE.create<Curve>(boundary)), Vector3d.ZAxis) { SplitKinkyFaces = true }
            .Run(ModelGrid.Model, source));
        Brep remaining = Assert.Single(pieces.Values);
        Brep removed = Assert.Single(pieces.CutAway);
        Assert.True(remaining.IsValidWithLog(out string remainingLog), remainingLog);
        Assert.True(removed.IsValidWithLog(out string removedLog), removedLog);
        Assert.True(remaining.IsSolid);
        Assert.True(removed.IsSolid);
        Assert.Equal(168d, remaining.GetVolume(), remaining.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(24d, removed.GetVolume(), removed.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(192d, source.GetVolume(), source.GetArea() * ModelGrid.Model.Absolute);
        Point3d insideCut = new(3, 2, 2);
        Assert.False(remaining.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(removed.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
    }

    [Fact]
    public async Task AFailedSecondJoinLeavesTheFirstPairOfEdgesSeparateOnTheSource() {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(8, 16), new Interval(0, 6));
        using Brep pieces = left.ToBrep();
        using Brep neighbor = right.ToBrep();
        pieces.Append(neighbor);
        ILookup<double, int> vertical = pieces.Edges.Where(static edge => edge.PointAtStart.X == edge.PointAtEnd.X)
            .ToLookup(static edge => edge.PointAtStart.X, static edge => edge.EdgeIndex);
        BrepEdit.JoinEdges join = new([(vertical[8d].First(), vertical[8d].Last()), (vertical[0d].Single(), vertical[16d].Single())]);
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(join.Run(ModelGrid.Model, pieces), RhinoReason.Declined);
        Assert.Equal((vertical[0d].Single(), vertical[16d].Single()), Assert.IsType<(int, int)>(failure.Subject));
        Assert.All(pieces.Edges, static edge => Assert.Equal(EdgeAdjacency.Naked, edge.Valence));
        Assert.Equal(96d, pieces.GetArea(), 56d * ModelGrid.Model.Absolute);
    }
}
