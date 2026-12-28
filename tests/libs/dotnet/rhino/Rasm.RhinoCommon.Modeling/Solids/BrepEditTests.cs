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
        BrepEdit.MergeCoplanar merge = new() { Faces = [0, 1, 2] };
        _ = await Expect.FailReasonAsync(merge.Run(ModelGrid.Model, box), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task RemovingAnOuterLoopFailsAsMismatchedAtTheRequestedLoop() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        int outer = box.Loops.Last(static loop => loop.LoopType is BrepLoopType.Outer).LoopIndex;
        Fault<RhinoReason> fault = (await new BrepEdit.RemoveHoles { Loops = Some(Seq(outer)) }.Stepped(ModelGrid.Model).Run(box).RequireFailureAsync())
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
        using Brep filled = await RhinoHost.RunAsync(new BrepEdit.RemoveHoles { Loops = Some(Seq(hole)) }.Single(ModelGrid.Model, source));
        Assert.Equal(46d, filled.GetArea(), ModelGrid.Model.Absolute);
        BrepLoop remaining = Assert.Single(filled.Loops, static loop => loop.LoopType is BrepLoopType.Inner);
        using Curve? outline = remaining.To3dCurve();
        Assert.NotNull(outline);
        RhinoHost.PointsClose(new Point3d(5.5, 3, 0), outline.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        Assert.Equal(40d, source.GetArea(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AFacePushedByADistanceMovesAlongItsOwnOutwardNormal() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        await Assert.AllAsync(box.Faces, async face => {
            using Brep single = face.DuplicateFace(duplicateMeshes: false);
            using Brep pushed = await RhinoHost.RunAsync(new BrepEdit.PushPull(face.FaceIndex, 2d).Single(ModelGrid.Model, box));
            Assert.Equal(192d + 2d * single.GetArea(), pushed.GetVolume(), pushed.GetArea() * ModelGrid.Model.Absolute);
        });
    }

    [Theory]
    [InlineData(2)]
    [InlineData(-2)]
    public async Task AnEndBetweenCurvedFacesMovesAlongItsOwnProfile(int distance) {
        using Brep drum = new Cylinder(new Circle(Plane.WorldXY, 3d), 10d).ToBrep(capBottom: true, capTop: true);
        Assert.NotNull(drum);
        int top = Assert.Single(drum.Faces, static face => face.GetBoundingBox(accurate: true).Min.Z > 9d).FaceIndex;
        BrepEdit.PushPull push = new(top, (double)distance);
        _ = await Expect.FailReasonAsync(push.Run(ModelGrid.Model, drum), RhinoReason.Mismatched);
        using Brep pushed = await RhinoHost.RunAsync((push with { Extend = false }).Single(ModelGrid.Model, drum));
        Assert.True(pushed.IsSolid);
        Assert.Equal(9d * double.Pi * (10d + distance), pushed.GetVolume(), pushed.GetArea() * ModelGrid.Model.Absolute);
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
        Fin<Shapes<Brep>> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddCurve(line))
            let guide = Assert.IsType<Curve>(doc.Objects.FindGeometry(id), exactMatch: false)
            from controlled in IO.lift(() => Assert.True(guide.IsDocumentControlled))
            from worker in Session.Detached(IO.lift(static () => Assert.False(RhinoApp.IsOnMainThread)) >> new BrepEdit.ReplaceEdges(
                toSeq(Enumerable.Repeat(absent, 1).Select(static edge => {
                    Assert.True(RhinoApp.IsOnMainThread);
                    return edge;
                })), guide).Run(ModelGrid.Model, piece))
            from outcome in IO.liftVAsync(scope => new ValueTask<Fin<Shapes<Brep>>>(worker.WaitAsync(scope.Token)))
            select outcome));
        _ = Expect.FailedReason(result, RhinoReason.OutOfRange);
    }
}
