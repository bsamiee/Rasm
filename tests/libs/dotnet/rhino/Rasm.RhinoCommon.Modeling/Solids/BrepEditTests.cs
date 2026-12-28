using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepEditTests {

    // --- [SELECTIONS]

    [Fact]
    public async Task ThreeSelectedFacesCannotFallBackToMergingTheEntireBrep() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        _ = await Expect.FailReasonAsync(new BrepEdit.MergeCoplanar { Faces = [0, 1, 2] }.Run(ModelGrid.Model, box), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task OnlyTheChosenHoleIsFilledAndTheOuterLoopIsNeverTakenForOne() {
        using PolylineCurve outer = new(new Rectangle3d(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6)).ToPolyline());
        using PolylineCurve chosen = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 4), new Interval(1, 4)).ToPolyline());
        using PolylineCurve retained = new(new Rectangle3d(Plane.WorldXY, new Interval(5, 6), new Interval(2, 4)).ToPolyline());
        using Brep sheet = Assert.Single(Brep.CreatePlanarBreps([outer, chosen, retained], ModelGrid.Model.Absolute));
        int hole = Assert.Single(sheet.Loops, static loop => loop.LoopType is BrepLoopType.Inner && loop.Trims[0].StartVertex.Location.X < 5d).LoopIndex;
        using Brep filled = await RhinoHost.RunAsync(new BrepEdit.RemoveHoles { Loops = Some(Seq(hole)) }.Run(ModelGrid.Model, sheet));
        Assert.Equal(46d, filled.GetArea(), ModelGrid.Model.Absolute);
        Assert.Equal(40d, sheet.GetArea(), ModelGrid.Model.Absolute);
        int border = Assert.Single(sheet.Loops, static loop => loop.LoopType is BrepLoopType.Outer).LoopIndex;
        _ = await Expect.FailReasonAsync(new BrepEdit.RemoveHoles { Loops = Some(Seq(border)) }.Run(ModelGrid.Model, sheet), RhinoReason.Mismatched);
    }

    // --- [PUSHES]

    [Fact]
    public async Task AFacePushedByADistanceMovesAlongItsOwnOutwardNormal() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        await Assert.AllAsync(box.Faces, async face => {
            using Brep single = face.DuplicateFace(duplicateMeshes: false);
            using Brep pushed = await RhinoHost.RunAsync(new BrepEdit.PushPull(face.FaceIndex, 2d).Run(ModelGrid.Model, box));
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
        using Brep pushed = await RhinoHost.RunAsync((push with { Extend = false }).Run(ModelGrid.Model, drum));
        Assert.True(pushed.IsSolid);
        Assert.Equal(9d * double.Pi * (10d + distance), pushed.GetVolume(), pushed.GetArea() * ModelGrid.Model.Absolute);
    }
}
