using System.Text.Json;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ParameterNames;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Content;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ContentsTests(Fixtures fixtures) {
    private static readonly Error s_refusal = Error.New(nameof(Refused));

    // --- [LISTING]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnUnassignedImportedMaterialStaysVisibleWhenTheModelReopens(bool fromLibrary) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath library = FilePath.From(Path.Join(folder.FullName, "ceramic.rmtl")).ThrowIfFail();
        string model = Path.Join(folder.FullName, "ceramic.3dm");
        Guid added = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from ceramic in use(static () => new Material { Name = "Ceramic" })
            from original in use(() => RenderMaterial.CreateBasicMaterial(ceramic, doc))
            from source in fromLibrary
                ? Contents.Save(original, library).Map(_ => (ContentSource)new ContentSource.Library(library))
                : IO.pure<ContentSource>(new ContentSource.Xml(original.Xml))
            from content in Contents.Add(doc, Contents.Create(doc, source))
            let id = content.Id
            from written in RhinoHost.Write(doc, model)
            select id));

        _ = await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoDoc reopened = RhinoDoc.OpenHeadless(model);
            RenderMaterial restored = Assert.Single(reopened.RenderMaterials, material => material.Id == added);
            Assert.False(restored.Hidden);
            Assert.False(restored.IsHiddenByAutoDelete);
        }).OnMainThread);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AListOfMaterialsReadsTheChangedOnesAgainAndDropsADeletedOneThatALayerWore() {
        Atom<Seq<Guid>> read = Atom(Seq<Guid>());
        ReadModel<ContentRows<(Guid Id, string Name)>> materials = Contents.Rows<RenderMaterial, (Guid Id, string Name)>(material => {
            _ = read.Swap(held => held.Add(material.Id));
            return (material.Id, material.Name);
        });

        (Seq<(Guid Id, string Name)> edited, Seq<Guid> again, Seq<(Guid Id, string Name)> undone, Guid brick, Guid twin, Guid pasted) =
            await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
                from brick in Made(doc, "Brick").Map(static content => content.Id)
                from twin in Made(doc, "Brick").Map(static content => content.Id)
                from glass in Made(doc, "Glass").Map(static content => content.Id)
                from worn in IO.lift(() => doc.Layers[0].RenderMaterial = doc.RenderMaterials.Find(glass))
                from live in materials.In(doc)
                from opened in read.SwapIO(static _ => Seq<Guid>())
                from pasted in Made(doc, "Brick").Map(static content => content.Id)
                from removed in Contents.Find<RenderMaterial>(doc, glass).Bind(content => Contents.Remove(doc, content))
                from renamed in Contents.Find<RenderMaterial>(doc, brick).Bind(static content => Renamed(content, "Clay"))
                from edited in materials.State(doc).Read
                from back in Calls.Accepted(doc.Undo)
                from undone in materials.State(doc).Read
                select (edited.Rows, read.Value.Distinct().Strict(), undone.Rows, brick, twin, pasted))));

        Assert.Equal([(brick, "Clay"), (twin, "Brick"), (pasted, "Brick")], edited);
        Assert.Equal(toHashSet(Seq(brick, pasted)), toHashSet(again));
        Assert.Equal([(brick, "Brick"), (twin, "Brick"), (pasted, "Brick")], undone);
    }

    // --- [REFUSED_EDITS]

    [Fact]
    public async Task ARefusedCommitInsideAnotherPutsBackTheMaterialItEditedAndTakesAwayTheOneItAdded() {
        (Seq<(Guid Id, string Name, uint Hash)> before, Seq<(Guid Id, string Name, uint Hash)> after) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from plaster in Made(doc, "Plaster")
            from before in Stored(doc)
            from refused in Refused(doc,
                from renamed in Renamed(plaster, "Stucco")
                from polished in Contents.Write(renamed, (PhysicallyBased.Roughness, 0.875d))
                from added in Made(doc, "Glass")
                select unit)
            from after in Stored(doc)
            select (before, after)));

        Assert.Equal(before, after);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARemovedMaterialReturnsToTheLayerAndTheObjectThatWoreIt(bool refused) {
        (Guid glass, Seq<Option<Guid>> left, Seq<Option<Guid>> back) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from glass in Made(doc, "Glass").Map(static content => content.Id)
            from ball in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 1d)))
            from dressed in Commits.Commit(doc, "Dress", IO.lift(() => {
                RhinoObject worn = doc.Objects.FindId(ball);
                (doc.Layers[0].RenderMaterial, worn.RenderMaterial) = (doc.RenderMaterials.Find(glass), doc.RenderMaterials.Find(glass));
                Assert.True(worn.CommitChanges());
            }))
            let wearing = IO.lift(() => Seq(doc.RenderMaterials.Find(glass), doc.Layers[0].RenderMaterial, doc.Objects.FindId(ball).RenderMaterial)
                .Map(static found => Optional(found).Map(static content => content.Id)).Strict())
            from left in atomIO(Seq<Option<Guid>>())
            let removal = Contents.Find<RenderMaterial>(doc, glass).Bind(content => Contents.Remove(doc, content)) >> wearing.Bind(found => left.SwapIO(_ => found)).Map(static _ => unit)
            from returned in refused ? Refused(doc, removal) : Commits.Commit(doc, "Remove", removal) >> Calls.Accepted(doc.Undo).Map(static _ => unit)
            from back in wearing
            select (glass, left.Value, back)));

        Assert.Equal([None, None, None], left);
        Assert.Equal([Some(glass), Some(glass), Some(glass)], back);
    }

    [Fact]
    public async Task ARefusedCommitPutsBackTheDataAMaterialHeldAndLeavesNoneWhereItHeldNone() {
        ContentData<string> finish = new(Guid.NewGuid(), JsonSerializerOptions.Default.GetTypeInfo<string>());
        Seq<Option<string>> held = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from registered in finish.Register
            from plaster in Made(doc, "Plaster")
            from glass in Made(doc, "Glass")
            from stored in finish.Write(plaster, "Matte")
            from refused in Refused(doc, finish.Write(plaster, "Gloss") >> finish.Remove(plaster) >> finish.Write(glass, "Clear"))
            from kept in finish.Read(plaster)
            from bare in finish.Read(glass)
            from cleared in finish.Remove(plaster)
            from removed in finish.Read(plaster)
            select Seq(kept, bare, removed)));

        Assert.Equal([Some("Matte"), None, None], held);
    }

    [Fact]
    public async Task APurgeTakesOutOnlyWhatNothingWearsAndOneUndoBringsItBack() {
        (Guid plaster, Seq<Guid> purged, Seq<Seq<(Guid Id, string Name, uint Hash)>> stored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from plaster in Made(doc, "Plaster").Map(static content => content.Id)
            from glass in Made(doc, "Glass").Map(static content => content.Id)
            from worn in IO.lift(() => doc.Layers[0].RenderMaterial = doc.RenderMaterials.Find(glass))
            from before in Stored(doc)
            from purged in Contents.Purge(doc, RenderContentKind.Material)
            from left in Stored(doc)
            from undone in Calls.Accepted(doc.Undo)
            from back in Stored(doc)
            select (plaster, purged, Seq(before, left, back))));

        Assert.Equal([plaster], purged);
        Assert.Equal([stored[0], stored[0].Filter(row => row.Id != plaster).Strict(), stored[0]], stored);
    }

    // --- [FIXTURES]

    private static IO<Unit> Refused(RhinoDoc doc, IO<Unit> edit)
        => Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused", edit >> IO.fail<Unit>(s_refusal)).Try().Run().As())
            .Bind(static outcome => IO.lift(() => Assert.Same(s_refusal, outcome.RequireFailure())));

    private static IO<Seq<(Guid Id, string Name, uint Hash)>> Stored(RhinoDoc doc)
        => Contents.Rows<RenderMaterial>(doc).Map(static rows => rows.Map(static row => (row.Id, row.Name, row.RenderHash)).Strict());

    private static IO<RenderContent> Made(RhinoDoc doc, string name)
        => Contents.Add(doc, Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some(name)));

    private static IO<RenderContent> Renamed(RenderContent content, string name)
        => Contents.Edit(content, Step.Write<RenderContent>(held => IO.lift(() => held.SetName(name, renameEvents: true, ensureNameUnique: false))));
}
