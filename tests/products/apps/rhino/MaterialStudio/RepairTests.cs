using MaterialStudio.Repairs;
using Rasm.Editing;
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
    [Fact]
    public async Task AStrokeWithTheRepairAndTheMapsItNeedsIsOneUndoAndNoOtherWallTakesThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SurfaceStroke stroke = new(Guid.NewGuid(), [new StrokePoint(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d), new StrokePoint(new Point3d(3, 0, 1), -Vector3d.YAxis, 0.2, 1d)]);
        await RhinoHost.RunAsync((
            from painted in Studio.Wall(doc, 0d)
            from bare in Studio.Wall(doc, 6d)
            let walls = Seq(painted, bare)
            from worn in new MaterialTarget.Surfaces(walls.Map(static wall => SurfaceTarget.Whole(wall.Id))).Assign(doc, new MaterialFinish(MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded).ThrowIfFail()))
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
