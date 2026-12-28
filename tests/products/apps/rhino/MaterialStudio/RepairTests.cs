using System.Numerics;
using MaterialStudio.Repairs;
using Rasm.Editing;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class RepairTests(Fixtures fixtures) {
    private static MaterialDesign Brick() => MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded).ThrowIfFail();

    private static MaterialDesign Repaired(MaterialDesign design, RepairKind kind, double year) => RepairEvent.In(design, kind, new RepairPlan(design, kind.Title, year)).ThrowIfFail().Design;

    private static Seq<(string Name, double Year)> Laid(MaterialDesign design)
        => toSeq(RepairEvent.Of(design).Choose(held => from dated in held.Dated from step in design.Step(held.Name) select (step.Place, held.Name, dated.Date))
            .OrderBy(static row => row.Place, StringComparer.Ordinal)).Map(static row => (row.Name, row.Date)).Strict();

    // --- [HISTORY]

    [Fact]
    public void AYoungerRepairLiesOverAnOlderOneInWhicheverOrderTheyWerePainted() {
        MaterialDesign both = Repaired(Repaired(Brick(), RepairKind.NewBricks, 20d), RepairKind.Repoint, 10d);
        RepairEvent mortar = Assert.Single(RepairEvent.Of(both).Filter(static held => held.Name == RepairKind.Repoint.Title));

        Assert.Equal([(RepairKind.Repoint.Title, 10d), (RepairKind.NewBricks.Title, 20d)], Laid(both));
        Assert.Equal([(RepairKind.NewBricks.Title, 20d), (RepairKind.Repoint.Title, 35d)], Laid(mortar.At(both, 35d).ThrowIfFail()));
        Assert.Equal(Laid(both), Laid(MaterialDesign.From(both.To()).ThrowIfFail()));
    }

    [Fact]
    public void ARepairTakenOutLeavesTheDesignAsItWas() {
        MaterialDesign aged = Repaired(Brick(), RepairKind.Clean, 5d);
        MaterialDesign both = Repaired(aged, RepairKind.AnotherMaterial, 10d);

        RepairEvent laid = Assert.Single(RepairEvent.Of(both).Filter(static held => held.Name == RepairKind.AnotherMaterial.Title));
        Assert.Equal(aged.To(), laid.Removed(both).ThrowIfFail().To());
    }

    [Fact]
    public void AStrokeIsFeltPastTheMiddleOfTheTallestBlockItCanTake() {
        const double Height = 0.4;
        MaterialDesign brick = Brick();
        MaterialControl<Vector2> size = Assert.Single(brick.Controls<material_units>()).Control(static (ref material_units units) => ref units.size);
        MaterialDesign blocks = brick.Edit(size.Set(new Vector2((float)Height))).ThrowIfFail();
        (MaterialDesign repaired, string strokes) = RepairEvent.In(blocks, RepairKind.NewBricks, new RepairPlan(blocks, RepairKind.NewBricks.Title, 10d) { WholeBricks = true }).ThrowIfFail();

        Assert.True(Assert.Single(repaired.Step(strokes).Bind(static step => step.Record<field_stroke>()).ToSeq()).reach > Height / 2d);
    }

    // --- [WALLS]

    [Fact]
    public async Task AStrokeWithTheRepairAndTheMapsItNeedsIsOneUndoAndNoOtherWallTakesThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SurfaceStroke stroke = new(Guid.NewGuid(), [new StrokePoint(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d), new StrokePoint(new Point3d(3, 0, 1), -Vector3d.YAxis, 0.2, 1d)]);
        await RhinoHost.RunAsync((
            from painted in Studio.Wall(doc, 0d)
            from bare in Studio.Wall(doc, 6d)
            let walls = Seq(painted, bare)
            from worn in new MaterialTarget.Surfaces(walls.Map(static wall => SurfaceTarget.Whole(wall.Id))).Assign(doc, new MaterialFinish(Brick()))
            from selected in Calls.Accepted(() => doc.Objects.Select(painted.Id))
            let before = doc.GetUndoRecords().Length
            from stroked in StudioState.Source(doc).Write(new Commit<StudioState>("Repoint",
                state => RepairBrush.Drawn(state, new BrushStroke(stroke, Seq<PlacedObject>(painted), UnitsNet.Length.FromMeters(0.2), Erases: false))))
            let steps = doc.GetUndoRecords().Length - before
            from state in StudioState.Read(doc)
            let formed = FormedMaterial.Of(doc, worn.Id).Choose(static held => held.Binding.Read().ToOption()).Map(static surface => surface.Owner).Strict()
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            from after in StudioState.Read(doc)
            from asserted in IO.lift(() => {
                Assert.Equal(1, steps);
                Assert.Equal([painted.Id], formed);
                Assert.All(walls, wall => Assert.Equal(worn.Id, doc.Objects.FindId(wall.Id).GetRenderMaterial(frontMaterial: true).Id));
                (PlacedObject marked, MaterialOverrides held) = Assert.Single(state.Painted);
                Assert.Equal(painted.Id, marked.Object.Id);
                Assert.Equal(Assert.Single(RepairEvent.Of(Assert.Single(state.Finish.ToSeq()).Design)).Strokes, Assert.Single(held.Strokes).Field);
                Assert.Empty(after.Painted);
                Assert.Empty(RepairEvent.Of(Assert.Single(after.Finish.ToSeq()).Design));
            })
            select asserted).OnMainThread);
    }
}
