using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Content;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ContentsTests(Fixtures fixtures) {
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
    public async Task ARejectedChildPathLeavesNoUnrequestedMaterialInTheDocument() {
        (Seq<Guid> before, Fin<RenderContent> found, Seq<Guid> after) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from plain in use(static () => new Material())
            from before in Contents.Rows<RenderMaterial>(doc)
            from found in Contents.Add(doc, Contents.Create(doc, new ContentSource.Basic(plain)).Bind(static made => IO.lift(Contents.ChildAt(made, "absent")))).Try().Run().As()
            from after in Contents.Rows<RenderMaterial>(doc)
            select (before.Map(static row => row.Id).Strict(), found, after.Map(static row => row.Id).Strict())));

        _ = Expect.FailedReason(found, RhinoReason.Missing);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task ARefusedCommitPutsBackTheDataAMaterialHeldAndLeavesNoneWhereItHeldNone() {
        ContentData<string> finish = new(Guid.NewGuid(), Assert.IsType<JsonTypeInfo<string>>(JsonSerializerOptions.Default.GetTypeInfo(typeof(string)), exactMatch: false));
        Error refusal = Error.New(nameof(Commits));
        Seq<Option<string>> held = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(doc =>
            from registered in finish.Register
            from plaster in Made(doc, "Plaster")
            from glass in Made(doc, "Glass")
            from stored in finish.Write(plaster, "Matte")
            let edit = finish.Write(plaster, "Gloss") >> finish.Remove(plaster) >> finish.Write(glass, "Clear") >> IO.fail<Unit>(refusal)
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused", edit).Try().Run().As())
            from refused in IO.lift(() => Assert.Same(refusal, outcome.RequireFailure()))
            from kept in finish.Read(plaster)
            from bare in finish.Read(glass)
            from cleared in finish.Remove(plaster)
            from removed in finish.Read(plaster)
            select Seq(kept, bare, removed))));

        Assert.Equal([Some("Matte"), None, None], held);
    }

    private static IO<RenderContent> Made(RhinoDoc doc, string name)
        => Contents.Add(doc, Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some(name)));
}
