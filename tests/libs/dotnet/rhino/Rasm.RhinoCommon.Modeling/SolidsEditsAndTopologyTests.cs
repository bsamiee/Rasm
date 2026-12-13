using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SolidsEditsAndTopologyTests {

    // --- [ASSEMBLY]

    [Fact]
    public async Task DeclaredTriangularFaceUsesItsSingularCornerAndHasAnalyticArea() {
        Point3d corner = new(2, 6, 0);
        using Brep reference = Brep.CreateFromCornerPoints(Point3d.Origin, new Point3d(8, 0, 0), corner, corner, ModelGrid.Model.Absolute);
        BrepTopology topology = DeclaredTriangle(reference);
        BrepTrim singular = Assert.Single(reference.Trims, static trim => trim.TrimType is BrepTrimType.Singular);
        using Brep built = await RhinoHost.RunAsync(SolidAssembly.Build(topology));
        AssertValid(built);
        Assert.Equal((1, 3, 3, 4), (built.Faces.Count, built.Edges.Count, built.Vertices.Count, built.Trims.Count));
        BrepTrim collapsed = Assert.Single(built.Trims, static trim => trim.TrimType is BrepTrimType.Singular);
        Assert.Equal(singular.IsoStatus, collapsed.IsoStatus);
        Assert.InRange(collapsed.StartVertex.Location.DistanceTo(singular.StartVertex.Location), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(reference.Trims.Select(static trim => trim.IsReversed()), built.Trims.Select(static trim => trim.IsReversed()));
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ReversedEdgeTrimClosesTriangleWithoutChangingTheEdgeDirection() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        Point3d a = Point3d.Origin;
        Point3d b = new(8, 0, 0);
        Point3d c = new(2, 6, 0);
        using LineCurve ab = new(a, b);
        using LineCurve cb = new(c, b);
        using LineCurve ca = new(c, a);
        using LineCurve bc = new(b, c);
        BrepTopology input = new([surface], [ab, cb, ca], [(a, None), (b, None), (c, None)], [(0, 0, 1, None, None), (1, 2, 1, None, None), (2, 2, 0, None, None)], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(
                    new TopologyTrim.Along(0, Rev3d: false, ab, None),
                    new TopologyTrim.Along(1, Rev3d: true, bc, None),
                    new TopologyTrim.Along(2, Rev3d: false, ca, None))))),
        ]);
        using Brep built = await RhinoHost.RunAsync(SolidAssembly.Build(input));
        AssertValid(built);
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
        BrepTrim reversed = Assert.Single(built.Trims, static trim => trim.IsReversed());
        Assert.Equal((1, c, b, b, c), (reversed.Edge.EdgeIndex, reversed.Edge.PointAtStart, reversed.Edge.PointAtEnd, reversed.StartVertex.Location, reversed.EndVertex.Location));
    }

    [Fact]
    public async Task TrimReferencingAnAbsentEdgeIsRefusedAtItsFaceIndex() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve trim = new(Point3d.Origin, new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [], [], [], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Along(0, Rev3d: false, trim, None))))),
        ]);
        Fault<RhinoReason> fault = (await SolidAssembly.Build(input).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task SingularTrimReferencingAnAbsentVertexIsRefused() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve trim = new(new Point3d(0, 0, 0), new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [], [], [], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Singular(0, trim, IsoStatus.South))))),
        ]);
        Fault<RhinoReason> fault = (await SolidAssembly.Build(input).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task ALoopThatNeverReturnsToItsFirstVertexIsInvalidTopology() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve curve = new(Point3d.Origin, new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [curve], [(Point3d.Origin, None), (new Point3d(8, 0, 0), None)], [(0, 0, 1, None, None)], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Along(0, Rev3d: false, curve, Some(IsoStatus.South)))))),
        ]);
        Assert.Equal(Some(RhinoReason.Invalid), (await SolidAssembly.Build(input).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    // --- [EXTRUSIONS]

    [Theory]
    [InlineData(5d, 6d, 11d)]
    [InlineData(-5d, 1d, 6d)]
    public async Task CappedExtrusionOfAnOffsetHoleFollowsSignedHeightInItsOwnPlane(double height, double minX, double maxX) {
        Plane plane = new(new Point3d(6, -4, 7), Vector3d.YAxis, Vector3d.ZAxis);
        using PolylineCurve outer = Rectangle(plane, 0, 0, 4, 3);
        using PolylineCurve inner = Rectangle(plane, 2, 0.5, 3, 2.5);
        using Extrusion extruded = await RhinoHost.RunAsync(SolidAssembly.ProfiledExtrusion(plane, height, outer, [inner], cap: true));
        using Brep solid = extruded.ToBrep();
        AssertValid(solid);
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
        using PolylineCurve outer = Rectangle(plane, 0, 0, 4, 3);
        using PolylineCurve inner = Rectangle(plane, 2, 0.5, 3, 2.5);
        using Extrusion extruded = await RhinoHost.RunAsync(SolidAssembly.ProfiledExtrusion(plane, 5d, outer, [inner], cap: false));
        using Brep open = extruded.ToBrep();
        AssertValid(open);
        Assert.False(open.IsSolid);
        Assert.Equal(100d, open.GetArea(), 20d * ModelGrid.Model.Absolute);
    }

    // --- [EDITS]

    [Fact]
    public async Task RemovingAnOuterLoopFailsAsMismatchedAtTheRequestedLoop() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        int outer = box.Loops.First(static loop => loop.LoopType is BrepLoopType.Outer).LoopIndex;
        Fault<RhinoReason> fault = (await SolidEdits.RemoveHoles(ModelGrid.Model, [outer]).Run(box).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(0)), (fault.Reason, fault.Index));
        Assert.Equal(192d, box.GetVolume(), 208d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task RemovingAnInnerLoopFillsOnlyItsHoleOnACopy() {
        using PolylineCurve outer = Rectangle(Plane.WorldXY, 0, 0, 8, 6);
        using PolylineCurve inner = Rectangle(Plane.WorldXY, 2, 1, 4, 4);
        using Brep source = Assert.Single(Brep.CreatePlanarBreps([outer, inner], ModelGrid.Model.Absolute));
        int hole = Assert.Single(source.Loops, static loop => loop.LoopType is BrepLoopType.Inner).LoopIndex;
        using Brep filled = await RhinoHost.RunAsync(Edits.Apply(Stage.Geometry<Brep>(), source, [SolidEdits.RemoveHoles(ModelGrid.Model, [hole])]));
        AssertValid(filled);
        Assert.Equal(48d, filled.GetArea(), 28d * ModelGrid.Model.Absolute);
        Assert.Equal(BrepLoopType.Outer, Assert.Single(filled.Loops).LoopType);
        Assert.Equal(42d, source.GetArea(), 38d * ModelGrid.Model.Absolute);
        Assert.Equal(2, source.Loops.Count);
    }

    // --- [TOPOLOGY]

    [Fact]
    public async Task DisjointPiecesReturnEachSolidWithItsOwnOriginalFacesAndVolume() {
        using Brep joined = new Box(new BoundingBox(0, 0, 0, 2, 3, 4)).ToBrep();
        using Brep right = new Box(new BoundingBox(10, 0, 0, 13, 4, 5)).ToBrep();
        joined.Append(right);
        Seq<Grouped<Brep, ComponentIndex>> pieces = await RhinoHost.RunAsync(SolidTopology.SplitDisjointPieces(joined));
        Assert.Equal(2, pieces.Count);
        Assert.Equal(Enumerable.Range(0, 12), pieces.Bind(static piece => piece.From).Map(static component => component.Index).Order());
        Assert.All(pieces.OrderBy(static piece => piece.Value.GetBoundingBox(accurate: true).Min.X).Index(), static entry => {
            using Brep piece = entry.Item.Value;
            AssertValid(piece);
            Assert.True(piece.IsSolid);
            Assert.Equal(entry.Index is 0 ? 24d : 60d, piece.GetVolume(), piece.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(Enumerable.Range(6 * entry.Index, 6), entry.Item.From.Map(static component => component.Index).Order());
            Assert.All(entry.Item.From, static component => Assert.Equal(ComponentIndexType.BrepFace, component.ComponentIndexType));
        });
        Assert.Equal(12, joined.Faces.Count);
    }

    [Theory]
    [InlineData(-1, 0)]
    [InlineData(0, 4)]
    public async Task ConnectRejectsAnEdgeOutsideEitherFaceBrep(int firstEdge, int secondEdge) {
        using Brep first = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(4, 0, 0), new Point3d(4, 3, 0), new Point3d(0, 3, 0), ModelGrid.Model.Absolute);
        using Brep second = Brep.CreateFromCornerPoints(new Point3d(6, 0, 0), new Point3d(6, 3, 0), new Point3d(6, 3, 4), new Point3d(6, 0, 4), ModelGrid.Model.Absolute);
        Fault<RhinoReason> fault = (await SolidTopology.ExtendBrepFacesToConnect(ModelGrid.Model, first.Faces[0], second.Faces[0], new ConnectAt.Edges(firstEdge, secondEdge)).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ConnectingPerpendicularFacesExtendsBothToTheirCommonIntersection(bool picks) {
        using Brep first = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(4, 0, 0), new Point3d(4, 3, 0), new Point3d(0, 3, 0), ModelGrid.Model.Absolute);
        using Brep second = Brep.CreateFromCornerPoints(new Point3d(6, 0, 2), new Point3d(6, 3, 2), new Point3d(6, 3, 5), new Point3d(6, 0, 5), ModelGrid.Model.Absolute);
        Point3d pick0 = new(4, 1.5, 0);
        Point3d pick1 = new(6, 1.5, 2);
        ConnectAt at = picks
            ? new ConnectAt.Picks(pick0, pick1)
            : new ConnectAt.Edges(Assert.Single(first.Edges, edge => edge.PointAt(edge.Domain.Mid).DistanceTo(pick0) <= ModelGrid.Model.Absolute).EdgeIndex,
                Assert.Single(second.Edges, edge => edge.PointAt(edge.Domain.Mid).DistanceTo(pick1) <= ModelGrid.Model.Absolute).EdgeIndex);
        (Brep extended0, Brep extended1) = await RhinoHost.RunAsync(SolidTopology.ExtendBrepFacesToConnect(ModelGrid.Model, first.Faces[0], second.Faces[0], at));
        using Brep horizontal = extended0;
        using Brep vertical = extended1;
        AssertValid(horizontal);
        AssertValid(vertical);
        Assert.Equal(18d, horizontal.GetArea(), 18d * ModelGrid.Model.Absolute);
        Assert.Equal(15d, vertical.GetArea(), 16d * ModelGrid.Model.Absolute);
        Assert.Single(horizontal.Edges, static edge => edge.PointAt(edge.Domain.Mid).DistanceTo(new Point3d(6, 1.5, 0)) <= ModelGrid.Model.Absolute);
        Assert.Single(vertical.Edges, static edge => edge.PointAt(edge.Domain.Mid).DistanceTo(new Point3d(6, 1.5, 0)) <= ModelGrid.Model.Absolute);
        Assert.Equal(12d, first.GetArea(), ModelGrid.Model.Absolute);
        Assert.Equal(9d, second.GetArea(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task WireCutThroughAnInteriorRectanglePartitionsTheSolidIntoAnalyticVolumes() {
        using Brep source = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        using PolylineCurve boundary = Rectangle(Plane.WorldXY, 2, 1, 5, 3);
        (Seq<Brep> kept, Seq<Brep> cut) = await RhinoHost.RunAsync(SolidTopology.WireCut(ModelGrid.Model, source,
            new WireCutter.Closed(IterableNE.create<Curve>(boundary), None), Vector3d.ZAxis, splitKinkyFaces: true));
        using Brep remaining = Assert.Single(kept);
        using Brep removed = Assert.Single(cut);
        AssertValid(remaining);
        AssertValid(removed);
        Assert.True(remaining.IsSolid);
        Assert.True(removed.IsSolid);
        Assert.Equal(168d, remaining.GetVolume(), remaining.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(24d, removed.GetVolume(), removed.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(192d, source.GetVolume(), source.GetArea() * ModelGrid.Model.Absolute);
        Point3d insideCut = new(3, 2, 2);
        Assert.False(remaining.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(removed.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
    }

    // --- [GEOMETRY]

    private static BrepTopology DeclaredTriangle(Brep reference)
        => new(
            toSeq(reference.Surfaces),
            toSeq(reference.Curves3D),
            toSeq(reference.Vertices).Map(static vertex => (vertex.Location, Some(vertex.Tolerance))),
            toSeq(reference.Edges).Map(static edge => (edge.EdgeCurveIndex, edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, Some(edge.Domain), Some(edge.Tolerance))),
            [new TopologyFace.Trimmed(0, Reversed: false, IterableNE.create((BrepLoopType.Outer,
                IterableNE.create(Trim(reference, reference.Trims[0]), reference.Trims.Skip(1).Select(trim => Trim(reference, trim))))))]);

    private static TopologyTrim Trim(Brep reference, BrepTrim trim)
        => trim.TrimType is BrepTrimType.Singular
            ? new TopologyTrim.Singular(trim.StartVertex.VertexIndex, reference.Curves2D[trim.TrimCurveIndex], trim.IsoStatus)
            : new TopologyTrim.Along(trim.Edge.EdgeIndex, trim.IsReversed(), reference.Curves2D[trim.TrimCurveIndex], Some(trim.IsoStatus));

    private static PolylineCurve Rectangle(Plane plane, double left, double bottom, double right, double top)
        => new([plane.PointAt(left, bottom), plane.PointAt(right, bottom), plane.PointAt(right, top), plane.PointAt(left, top), plane.PointAt(left, bottom)]);

    private static void AssertValid(Brep solid) {
        Assert.True(solid.IsValidTopology(out string topology), topology);
        Assert.True(solid.IsValidGeometry(out string geometry), geometry);
    }
}
