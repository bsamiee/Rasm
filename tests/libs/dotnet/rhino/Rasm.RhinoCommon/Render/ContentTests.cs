using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class ContentTests(Fixtures fixtures) {
    public enum MaterialOrigin { Library, Xml }

    [Theory]
    [InlineData(MaterialOrigin.Library)]
    [InlineData(MaterialOrigin.Xml)]
    public async Task AnUnassignedImportedMaterialStaysVisibleWhenTheModelReopens(MaterialOrigin origin) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath library = FilePath.From(Path.Join(folder.FullName, "ceramic.rmtl")).ThrowIfFail();
        string model = Path.Join(folder.FullName, "ceramic.3dm");
        Guid attached = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from material in use(static () => new Material { Name = "Ceramic" })
            from original in use(() => RenderMaterial.CreateBasicMaterial(material, doc))
            from source in IO.lift<ContentSource>(() => origin switch {
                MaterialOrigin.Library when original.SaveToFile(library.To(), RenderContent.EmbedFilesChoice.NeverEmbed) => new ContentSource.Library(library),
                MaterialOrigin.Xml => new ContentSource.Xml(original.Xml),
                _ => throw new IOException(library.To()),
            })
            from resolved in Contents.Resolve(doc, RenderContentKind.Material, source)
            let id = resolved.Id
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false })
            from written in Products.Accepted(() => doc.Write3dmFile(model, options))
            select id));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoDoc reopened = RhinoDoc.OpenHeadless(model);
            RenderMaterial restored = Assert.Single(reopened.RenderMaterials, material => material.Id == attached);
            Assert.False(restored.Hidden);
            Assert.False(restored.IsHiddenByAutoDelete);
        }).OnMainThread);
    }

    [Fact]
    public async Task ARejectedChildPathLeavesNoUnrequestedMaterialInTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid[] before = await RhinoHost.RunAsync(IO.lift(() => doc.RenderMaterials.Select(static row => row.Id).ToArray()).OnMainThread);
        await Expect.FailReasonAsync((
            from material in use(static () => new Material())
            from child in Contents.Resolve(doc, RenderContentKind.Material, new ContentSource.Basic(material), ["absent"])
            select child).Bracket().OnMainThread, RhinoReason.Missing);
        Assert.Equal(before, await RhinoHost.RunAsync(IO.lift(() => doc.RenderMaterials.Select(static row => row.Id).ToArray()).OnMainThread));
    }
}
