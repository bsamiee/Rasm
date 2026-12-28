using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class Studio {
    internal static Subject.Draft Drafted(string name)
        => new(Guid.NewGuid(), new PhysicalMaterial { BaseColor = new Color4f(0.9f, 0.2f, 0.1f, 1f) }, Some(name));

    internal static IO<RhinoObject> Wall(RhinoDoc doc, double x)
        => IO.lift(() => {
            using Brep wall = new Box(Plane.WorldXY, new Interval(x, x + 4d), new Interval(0d, 0.2), new Interval(0d, 3d)).ToBrep();
            return Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.AddBrep(wall)), exactMatch: false);
        });
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class StudioTests(Fixtures fixtures) {
    private static uint[] Undone(RhinoDoc doc) => [.. doc.GetUndoRecords().Select(static record => record.SerialNumber)];

    [Fact]
    public async Task ATriedTileShowsOnTheSelectedWallAndLeavesTheFileUnchanged() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in Studio.Wall(doc, 0d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            from saved in IO.lift(() => { doc.Modified = false; })
            let records = Undone(doc)
            let materials = doc.RenderMaterials.Select(static row => row.Id).ToArray()
            let tile = Studio.Drafted("Tile")
            from tried in StudioState.Bring(doc, bench => bench with { Tried = Some<Subject>(tile) })
            from hovering in StudioState.Read(doc)
            from left in StudioState.Bring(doc, static bench => bench with { Tried = None })
            from rested in StudioState.Read(doc)
            from asserted in IO.lift(() => {
                (MaterialAppearance appearance, MaterialTarget target, _) = Assert.Single(hovering.Previewed);
                Assert.Equal(tile.Appearance, appearance);
                Assert.Equal(SurfaceTarget.Whole(wall.Id), Assert.Single(Assert.IsType<MaterialTarget.Surfaces>(target).Rows));
                Assert.Equal(wall.Id, Assert.Single(hovering.Reached).Placed.Object.Id);
                Assert.Empty(rested.Previewed);
                Assert.False(doc.Modified);
                Assert.Equal(materials, doc.RenderMaterials.Select(static row => row.Id));
                Assert.Equal(records, Undone(doc));
            })
            select asserted).OnMainThread);
    }

    [Fact]
    public async Task ADraftLeftForTheSelectionReturnsOnUndoAndLeavingNoDraftAddsNoStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from none in StudioState.Read(doc)
            let records = Undone(doc)
            from unchanged in none.Follow
            from kept in IO.lift(() => Assert.Equal(records, Undone(doc)))
            let draft = Studio.Drafted("Draft")
            from drafted in StudioState.Bring(doc, bench => bench.With(draft))
            from state in StudioState.Read(doc)
            from followed in state.Follow
            from left in StudioState.Read(doc)
            from undone in UndoRecords.Move(doc, -1)
            from back in StudioState.Read(doc)
            from asserted in IO.lift(() => {
                Assert.False(left.IsDraft);
                Assert.Equal(draft, back.Bench.Subject);
            })
            select asserted).OnMainThread);
    }
}
