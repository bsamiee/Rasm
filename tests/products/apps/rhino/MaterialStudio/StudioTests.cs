using MaterialStudio.Surfaces;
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
    internal static Subject.Draft Drafted(string name, float red = 0.9f)
        => new(Guid.NewGuid(), new PhysicalMaterial { BaseColor = new Color4f(red, 0.2f, 0.1f, 1f) }, Some(name));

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

    private static (string? Whole, int Faces, string? Layer) Worn(RhinoDoc doc, Guid id) {
        RhinoObject owner = Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false);
        return (owner.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject ? owner.RenderMaterial?.Name : null,
            owner.SubobjectMaterialComponents?.Length ?? 0, doc.Layers[owner.Attributes.LayerIndex].RenderMaterial?.Name);
    }

    // --- [PREVIEW]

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
    public async Task TwoWallsWearOneCandidateEachWhicheverIsFlickedTo() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in Studio.Wall(doc, 0d)
            from other in Studio.Wall(doc, 6d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            let hand = Studio.Drafted("Hand")
            let rival = Studio.Drafted("Rival", 0.4f)
            from compared in StudioState.Bring(doc, bench => bench.With(hand) with {
                Rival = Some<Subject>(rival),
                ShowsRival = true,
                Beside = Some<MaterialTarget>(new MaterialTarget.Surfaces(SurfaceTarget.Whole(other.Id))),
            })
            from state in StudioState.Read(doc)
            from asserted in IO.lift(() => Assert.Collection(state.Previewed,
                row => Assert.Equal((hand.Appearance, wall.Id), (row.Appearance, Assert.IsType<MaterialTarget.Surfaces>(row.Target).Rows[0].Object)),
                row => Assert.Equal((rival.Appearance, other.Id), (row.Appearance, Assert.IsType<MaterialTarget.Surfaces>(row.Target).Rows[0].Object))))
            select asserted).OnMainThread);
    }

    // --- [APPLYING]

    [Theory]
    [InlineData(nameof(Workbench.Tried))]
    [InlineData(nameof(Workbench.Rival))]
    public async Task ApplyPutsTheCandidateInViewOnTheWallAndOneUndoReturnsBothWallAndHand(string shown) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in Studio.Wall(doc, 0d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            from drafted in StudioState.Bring(doc, bench => bench.With(Studio.Drafted("Hand")))
            from first in StudioState.Read(doc)
            from worn in IO.lift(first.Applied).Flatten()
            let records = Undone(doc)
            let other = Studio.Drafted("Other", 0.4f)
            from offered in StudioState.Bring(doc, bench => shown is nameof(Workbench.Tried)
                ? bench with { Tried = Some<Subject>(other) }
                : bench with { Rival = Some<Subject>(other), ShowsRival = true })
            from state in StudioState.Read(doc)
            from applied in IO.lift(state.Applied).Flatten()
            from after in StudioState.Read(doc)
            from placed in IO.lift(() => {
                Assert.Equal(("Other", 0, null), Worn(doc, wall.Id));
                Assert.Equal((Some("Other"), false), (after.Name, after.Differs));
                Assert.Equal(records, Undone(doc).Skip(1));
            })
            from undone in UndoRecords.Move(doc, -1)
            from back in StudioState.Read(doc)
            from restored in IO.lift(() => {
                Assert.Equal(("Hand", 0, null), Worn(doc, wall.Id));
                Assert.Equal((Some("Hand"), false), (back.Name, back.Differs));
            })
            select restored).OnMainThread);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ApplyTakesTheFaceSelectedOrTheLayerOfTheWallWhereThatIsTheReach(bool face) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in Studio.Wall(doc, 0d)
            from selected in Calls.Accepted(() => face
                ? wall.SelectSubObject(new ComponentIndex(ComponentIndexType.BrepFace, 0), select: true, syncHighlight: true) > 0
                : doc.Objects.Select(wall.Id))
            from drafted in StudioState.Bring(doc, bench => bench.With(Studio.Drafted("Tile")) with { Reach = Some(face ? Reach.Faces : Reach.Layers) })
            from state in StudioState.Read(doc)
            from applied in IO.lift(state.Applied).Flatten()
            from placed in IO.lift(() => Assert.Equal((null, face ? 1 : 0, face ? null : "Tile"), Worn(doc, wall.Id)))
            select placed).OnMainThread);
    }

    [Fact]
    public async Task ALayerCountsEveryObjectThatWillFollowItAndNoneThatKeepsItsOwnMaterial() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        int count = await RhinoHost.RunAsync((
            from selected in Studio.Wall(doc, 0d)
            from follower in Studio.Wall(doc, 6d)
            from own in Studio.Wall(doc, 12d)
            from kept in Calls.Accepted(() => {
                own.Attributes.MaterialSource = ObjectMaterialSource.MaterialFromObject;
                return own.CommitChanges();
            })
            from picked in Calls.Accepted(() => doc.Objects.Select(selected.Id))
            from drafted in StudioState.Bring(doc, static bench => bench.With(Studio.Drafted("Hand")) with { Reach = Some(Reach.Layers) })
            from state in StudioState.Read(doc)
            select state.Reach.Count(state)).OnMainThread);
        Assert.Equal(2, count);
    }

    // --- [DRAFTS]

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
