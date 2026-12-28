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
using Rhino.DocObjects;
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

        Assert.All(RepairEvent.Of(both).Filter(static held => held.Name == RepairKind.AnotherMaterial.Title), held => Assert.Equal(aged.To(), held.Removed(both).ThrowIfFail().To()));
    }

    [Fact]
    public void AStrokeIsFeltPastTheMiddleOfTheTallestBlockItCanTake() {
        const double Height = 0.4;
        MaterialDesign brick = Brick();
        string size = Assert.Single(brick.Steps.Bind(static step => step.Parts<material_units>().Map(part => $"{step.Place}.{part}.{nameof(material_units.size)}")));
        MaterialDesign blocks = brick.Edit(MaterialEdit.Set(size, Height, Height)).ThrowIfFail();
        (MaterialDesign repaired, string strokes) = RepairEvent.In(blocks, RepairKind.NewBricks, new RepairPlan(blocks, RepairKind.NewBricks.Title, 10d) { WholeBricks = true }).ThrowIfFail();

        Assert.True(Assert.Single(repaired.Step(strokes).Bind(static step => step.Record<field_stroke>()).ToSeq()).reach > Height / 2d);
    }

    // --- [WALLS]

    [Fact]
    public async Task AStrokeWithTheRepairAndTheMapsItNeedsIsOneUndoAndNoOtherWallTakesThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SurfaceStroke stroke = new(Guid.NewGuid(), [new StrokePoint(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d), new StrokePoint(new Point3d(3, 0, 1), -Vector3d.YAxis, 0.2, 1d)]);
        await RhinoHost.RunAsync((
            from walls in IO.lift(() => Seq(0d, 6d).Map(x => {
                using Brep wall = new Box(Plane.WorldXY, new Interval(x, x + 4d), new Interval(0d, 0.2), new Interval(0d, 3d)).ToBrep();
                return Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.AddBrep(wall)), exactMatch: false);
            }).Strict())
            from worn in new MaterialTarget.Surfaces(walls.Map(static wall => SurfaceTarget.Whole(wall.Id))).Assign(doc, new MaterialFinish(Brick()))
            from selected in Calls.Accepted(() => doc.Objects.Select(walls[0].Id))
            let before = doc.GetUndoRecords().Length
            from painted in StudioState.Source(doc).Write(new Commit<StudioState>("Repoint",
                state => RepairBrush.Drawn(state, new BrushStroke(stroke, Seq<PlacedObject>(walls[0]), UnitsNet.Length.FromMeters(0.2), Erases: false))))
            let steps = doc.GetUndoRecords().Length - before
            from state in StudioState.Read(doc)
            let formed = FormedMaterial.Of(doc, worn.Id).Choose(static held => held.Binding.Read().ToOption()).Map(static surface => surface.Owner).Strict()
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            from after in StudioState.Read(doc)
            from asserted in IO.lift(() => {
                Assert.Equal(1, steps);
                Assert.Equal([walls[0].Id], formed);
                Assert.All(walls, wall => Assert.Equal(worn.Id, doc.Objects.FindId(wall.Id).GetRenderMaterial(frontMaterial: true).Id));
                WallRepairs held = Assert.Single(state.Painted);
                Assert.Equal(walls[0].Id, held.Placed.Object.Id);
                Assert.Equal(Assert.Single(RepairEvent.Of(Assert.Single(state.Finish.ToSeq()).Design)).Strokes, Assert.Single(held.Strokes.Rows).Field);
                Assert.Empty(after.Painted);
                Assert.Empty(RepairEvent.Of(Assert.Single(after.Finish.ToSeq()).Design));
            })
            select asserted).OnMainThread);
    }
}
