using MaterialStudio.Surfaces;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class StudioTests(Fixtures fixtures) {
    private static Subject.Draft Drafted(string name, float red)
        => new(Guid.NewGuid(), new PhysicalMaterial { BaseColor = new Color4f(red, 0.2f, 0.1f, 1f) }, Some(name));

    private static IO<RhinoObject> Wall(RhinoDoc doc, double x)
        => IO.lift(() => {
            using Brep wall = new Box(Plane.WorldXY, new Interval(x, x + 4d), new Interval(0d, 0.2), new Interval(0d, 3d)).ToBrep();
            return Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.AddBrep(wall)), exactMatch: false);
        });

    private static bool Selected(RhinoObject wall)
        => wall.SelectSubObject(new ComponentIndex(ComponentIndexType.BrepFace, 0), select: true, syncHighlight: true) > 0;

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
            from wall in Wall(doc, 0d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            from saved in IO.lift(() => { doc.Modified = false; })
            let records = Undone(doc)
            let materials = doc.RenderMaterials.Select(static row => row.Id).ToArray()
            let tile = Drafted("Tile", 0.9f)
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
            from wall in Wall(doc, 0d)
            from other in Wall(doc, 6d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            let hand = Drafted("Hand", 0.9f)
            let rival = Drafted("Rival", 0.4f)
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
            from wall in Wall(doc, 0d)
            from selected in Calls.Accepted(() => doc.Objects.Select(wall.Id))
            from drafted in StudioState.Bring(doc, bench => bench.With(Drafted("Hand", 0.9f)))
            from first in StudioState.Read(doc)
            from worn in IO.lift(first.Applied).Flatten()
            let records = Undone(doc)
            let other = Drafted("Other", 0.4f)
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

    public static TheoryData<string, bool, (string? Whole, int Faces, string? Layer)> Reaches
        => new() {
            { nameof(Reach.Faces), true, (null, 1, null) },
            { nameof(Reach.Objects), false, ("Tile", 0, null) },
            { nameof(Reach.Layers), false, (null, 0, "Tile") },
        };

    [Theory]
    [MemberData(nameof(Reaches), DisableDiscoveryEnumeration = true)]
    public async Task EachReachTakesOnlyItsOwnSurfacesAndUndoesInOneStep(string reach, bool face, (string? Whole, int Faces, string? Layer) expected) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from wall in Wall(doc, 0d)
            from selected in Calls.Accepted(() => face
                ? Selected(wall)
                : doc.Objects.Select(wall.Id))
            let records = Undone(doc)
            from drafted in StudioState.Bring(doc, bench => bench.With(Drafted("Tile", 0.9f)) with {
                Reach = Some(reach switch { nameof(Reach.Faces) => Reach.Faces, nameof(Reach.Objects) => Reach.Objects, _ => Reach.Layers }),
            })
            from state in StudioState.Read(doc)
            from applied in IO.lift(state.Applied).Flatten()
            from placed in IO.lift(() => {
                Assert.Equal(expected, Worn(doc, wall.Id));
                Assert.Equal(records, Undone(doc).Skip(1));
            })
            from undone in UndoRecords.Move(doc, -1)
            from restored in IO.lift(() => Assert.Equal((null, 0, null), Worn(doc, wall.Id)))
            select restored).OnMainThread);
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
            let draft = Drafted("Draft", 0.9f)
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
