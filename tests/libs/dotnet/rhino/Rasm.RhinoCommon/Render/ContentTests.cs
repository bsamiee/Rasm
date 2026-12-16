using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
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
            from written in RhinoHost.Write(doc, model)
            select id));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RhinoDoc reopened = RhinoDoc.OpenHeadless(model);
            RenderMaterial restored = Assert.Single(reopened.RenderMaterials, material => material.Id == attached);
            Assert.False(restored.Hidden);
            Assert.False(restored.IsHiddenByAutoDelete);
        }).OnMainThread);
    }

    [Fact]
    public async Task EvaluatingAPlacedTextureUndoesTheObjectTransformBeforeNormalizingTheMappingBox() {
        MappingFrame frame = new(Plane.WorldXY, new Interval(-2, 6), new Interval(1, 5), new Interval(-3, 3), Capped: false);
        Transform local = Transform.Translation(12, -7, 0) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        TexturePlacement placement = new(1, new TextureShape.Planar(frame)) { Local = Some(local) };
        var samples = await RhinoHost.RunAsync(placement.Evaluate([
            (new Point3d(9, -7, 0), Vector3d.ZAxis),
            (new Point3d(8, -3, 0), Vector3d.ZAxis),
        ]).OnMainThread);

        Assert.Collection(samples,
            first => {
                Assert.Equal(0.25d, first.Texture.X, RhinoMath.ZeroTolerance);
                Assert.Equal(0.5d, first.Texture.Y, RhinoMath.ZeroTolerance);
            },
            second => {
                Assert.Equal(0.75d, second.Texture.X, RhinoMath.ZeroTolerance);
                Assert.Equal(0.75d, second.Texture.Y, RhinoMath.ZeroTolerance);
            });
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
