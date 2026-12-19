using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class ContentTests(Fixtures fixtures) {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnUnassignedImportedMaterialStaysVisibleWhenTheModelReopens(bool fromLibrary) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath library = FilePath.From(Path.Join(folder.FullName, "ceramic.rmtl")).ThrowIfFail();
        string model = Path.Join(folder.FullName, "ceramic.3dm");
        Guid attached = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from material in use(static () => new Material { Name = "Ceramic" })
            from original in use(() => RenderMaterial.CreateBasicMaterial(material, doc))
            from source in IO.lift<ContentSource>(() => (fromLibrary, fromLibrary && original.SaveToFile(library.To(), RenderContent.EmbedFilesChoice.NeverEmbed)) switch {
                (true, true) => new ContentSource.Library(library),
                (true, false) => throw new IOException(library.To()),
                (false, _) => new ContentSource.Xml(original.Xml),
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
        Transform local = Transform.Translation(12, -7, 0) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        Seq<(Point3d Texture, int Side)> samples = await RhinoHost.RunAsync(
            use(static () => TextureMapping.CreatePlaneMapping(Plane.WorldXY, new Interval(-2, 6), new Interval(1, 5), new Interval(-3, 3)))
                .Bind(mapping => new TexturePlacement(1, mapping) { Local = Some(local) }.Evaluate([
                    (new Point3d(9, -7, 0), Vector3d.ZAxis),
                    (new Point3d(8, -3, 0), Vector3d.ZAxis),
                ])).Bracket().OnMainThread);

        Assert.Collection(samples,
            static first => {
                Assert.Equal(0.25d, first.Texture.X, RhinoMath.ZeroTolerance);
                Assert.Equal(0.5d, first.Texture.Y, RhinoMath.ZeroTolerance);
            },
            static second => {
                Assert.Equal(0.75d, second.Texture.X, RhinoMath.ZeroTolerance);
                Assert.Equal(0.75d, second.Texture.Y, RhinoMath.ZeroTolerance);
            });
    }

    [Fact]
    public async Task ARejectedChildPathLeavesNoUnrequestedMaterialInTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid[] before = await RhinoHost.RunAsync(IO.lift(() => doc.RenderMaterials.Select(static row => row.Id).ToArray()).OnMainThread);
        await Expect.FailReasonAsync(use(static () => new Material())
            .Bind(material => Contents.Resolve(doc, RenderContentKind.Material, new ContentSource.Basic(material), ["absent"])).Bracket().OnMainThread,
            RhinoReason.Missing);
        Assert.Equal(before, await RhinoHost.RunAsync(IO.lift(() => doc.RenderMaterials.Select(static row => row.Id).ToArray()).OnMainThread));
    }
}
