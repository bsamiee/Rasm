using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepEditTests {

    // --- [FACES]

    [Fact]
    public async Task ThreeSelectedFacesCannotFallBackToMergingTheEntireBrep() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        GeometryEdit.MergeFaces merge = new() { Parts = Seq(0, 1, 2).Map(static face => new ComponentIndex(ComponentIndexType.BrepFace, face)) };
        _ = await Expect.FailReasonAsync(merge.Run(ModelGrid.Model, box), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task RemovingAnOuterLoopFailsAsMismatchedAtTheRequestedLoop() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        int outer = box.Loops.Last(static loop => loop.LoopType is BrepLoopType.Outer).LoopIndex;
        Fault<RhinoReason> fault = (await new GeometryEdit.FillHoles { Parts = [new(ComponentIndexType.BrepLoop, outer)] }.Stepped(ModelGrid.Model).Run(box).RequireFailureAsync())
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Mismatched), Some(0)), (fault.Reason, fault.Index));
        Assert.Equal((outer, BrepLoopType.Outer), Assert.IsType<(int, BrepLoopType)>(fault.Subject));
        Assert.Equal(192d, box.GetVolume(), 208d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task RemovingAnInnerLoopFillsOnlyItsHoleOnACopy() {
        using PolylineCurve outer = new(new Rectangle3d(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6)).ToPolyline());
        using PolylineCurve inner = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 4), new Interval(1, 4)).ToPolyline());
        using PolylineCurve retained = new(new Rectangle3d(Plane.WorldXY, new Interval(5, 6), new Interval(2, 4)).ToPolyline());
        using Brep source = Assert.Single(Brep.CreatePlanarBreps([outer, inner, retained], ModelGrid.Model.Absolute));
        int hole = Assert.Single(source.Loops, static loop => loop.LoopType is BrepLoopType.Inner && loop.Trims[0].StartVertex.Location.X < 5d).LoopIndex;
        using Brep filled = await RhinoHost.RunAsync(new GeometryEdit.FillHoles { Parts = [new(ComponentIndexType.BrepLoop, hole)] }.Run<Brep>(ModelGrid.Model, source));
        Assert.Equal(46d, filled.GetArea(), ModelGrid.Model.Absolute);
        BrepLoop remaining = Assert.Single(filled.Loops, static loop => loop.LoopType is BrepLoopType.Inner);
        using Curve? outline = remaining.To3dCurve();
        Assert.NotNull(outline);
        RhinoHost.PointsClose(new Point3d(5.5, 3, 0), outline.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        Assert.Equal(40d, source.GetArea(), ModelGrid.Model.Absolute);
    }

    // --- [EDGES]

    [Fact]
    public async Task AFailedSecondJoinLeavesTheFirstPairOfEdgesSeparateOnTheSource() {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(8, 16), new Interval(0, 6));
        using Brep pieces = left.ToBrep();
        Assert.NotNull(pieces);
        using Brep neighbor = right.ToBrep();
        Assert.NotNull(neighbor);
        pieces.Append(neighbor);
        ILookup<double, int> vertical = pieces.Edges.Where(static edge => edge.PointAtStart.X == edge.PointAtEnd.X)
            .ToLookup(static edge => edge.PointAtStart.X, static edge => edge.EdgeIndex);
        BrepEdit.JoinEdges join = new([(vertical[8d].First(), vertical[8d].Last()), (vertical[0d].Single(), vertical[16d].Single())]);
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(join.Run(ModelGrid.Model, pieces), RhinoReason.Declined);
        Assert.Equal((vertical[0d].Single(), vertical[16d].Single()), Assert.IsType<(int, int)>(failure.Subject));
        Assert.All(pieces.Edges, static edge => Assert.Equal(EdgeAdjacency.Naked, edge.Valence));
        Assert.Equal(96d, pieces.GetArea(), 56d * ModelGrid.Model.Absolute);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task EdgeReplacementWithADocumentGuideValidatesEdgesOnRhinosThread() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using Brep piece = surface.ToBrep();
        Assert.NotNull(piece);
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        int absent = piece.Edges.Count;
        Fin<Brep> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddCurve(line))
            let guide = Assert.IsType<Curve>(doc.Objects.FindGeometry(id), exactMatch: false)
            from controlled in IO.lift(() => Assert.True(guide.IsDocumentControlled))
            from worker in Session.Detached(IO.lift(static () => Assert.False(RhinoApp.IsOnMainThread)) >> new BrepEdit.ReplaceEdges(
                toSeq(Enumerable.Repeat(absent, 1).Select(static edge => {
                    Assert.True(RhinoApp.IsOnMainThread);
                    return edge;
                })), BrepReplaceEdgeMethod.Curve) { Path = Some(guide) }.Run<Brep>(ModelGrid.Model, piece))
            from outcome in IO.liftVAsync(scope => new ValueTask<Fin<Brep>>(worker.WaitAsync(scope.Token)))
            select outcome));
        _ = Expect.FailedReason(result, RhinoReason.OutOfRange);
    }

    // --- [BREPS]

    [Theory]
    [InlineData(-5)]
    [InlineData(5)]
    public async Task ExtrudingASheetByItsBrepFaceOrLoopEnclosesTheSameOutwardPrism(int rise) {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep source = sheet.ToBrep();
        Assert.NotNull(source);
        BrepFace face = Assert.Single(source.Faces);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, rise));
        GeometryEdit.Extrude extrusion = new(path);
        await Assert.AllAsync([
            extrusion,
            extrusion with { Parts = [face.ComponentIndex()] },
            extrusion with { Parts = [face.OuterLoop.ComponentIndex()] },
        ], async asked => {
            using Brep solid = await RhinoHost.RunAsync(asked.Run<Brep>(ModelGrid.Model, source));
            Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
            Assert.Equal(12d * Math.Abs(rise), solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(2, 1.5, rise / 2d), solid.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task ExtrudingOneFaceOfABoxReturnsTheBodyAboveThatFaceAlone() {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep();
        Assert.NotNull(box);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        using Brep body = await RhinoHost.RunAsync(new GeometryEdit.Extrude(path) { Parts = [top.ComponentIndex()] }.Run<Brep>(ModelGrid.Model, box));
        Assert.True(body.IsSolid);
        Assert.Equal(60d, body.GetVolume(), body.GetArea() * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(2, 1.5, 4.5), body.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ALoopFromTheOppositeFaceCannotBeUsedForExtrusion() {
        using Brep box = new BoundingBox(0, 0, 0, 4, 3, 2).ToBrep();
        Assert.NotNull(box);
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 5));
        BrepFace top = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Min.Z is 2d);
        BrepFace bottom = box.Faces.Single(static face => face.GetBoundingBox(accurate: true).Max.Z is 0d);
        GeometryEdit.Extrude extrusion = new(path) { Parts = [top.ComponentIndex(), bottom.OuterLoop.ComponentIndex()] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(extrusion.Run(ModelGrid.Model, box), RhinoReason.Unsupported);
        Assert.Equal(extrusion.Parts, Assert.IsType<Seq<ComponentIndex>>(fault.Subject));
    }
}
