using System.Collections.Generic;
using System.Numerics;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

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
    public async Task PublishedMaterialFieldsReachTheirRhinoSlotsAtTheRequestedScale() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        MaterialMaps maps = MaterialMaps.Of(material_texel.Unformed.With(material_property.fuzz, [1f, 1f, 1f, 0.5f]), HashMap(
            (material_property.opacity, Row(new(0.125f), new(0.875f))),
            (material_property.height, Row(new(-0.0005f), new(0.0005f))),
            (material_property.roughness, Row(new(0.375f), new(0.625f))),
            (material_property.slope_variance, Row(new(0f), new(0.25f))),
            (material_property.coat, Row(new(1f, 1f, 1f, 0.25f), new(1f, 1f, 1f, 0.75f))),
            (material_property.coat_roughness, Row(new(0.125f), new(0.875f))))).ThrowIfFail();
        Dictionary<TextureType, (RenderMaterial.StandardChildSlots Slot, float Left, float Right)> expected = new() {
            [TextureType.PBR_Alpha] = (RenderMaterial.StandardChildSlots.PbrAlpha, 0.125f, 0.875f),
            [TextureType.PBR_Roughness] = (RenderMaterial.StandardChildSlots.PbrRoughness, 0.375f, float.RootN(float.Pow(0.625f, 4f) + 0.25f, 4)),
            [TextureType.PBR_Displacement] = (RenderMaterial.StandardChildSlots.PbrDisplacement, 0.25f, 0.75f),
            [TextureType.PBR_Clearcoat] = (RenderMaterial.StandardChildSlots.PbrClearcoat, 0.25f, 0.75f),
            [TextureType.PBR_ClearcoatRoughness] = (RenderMaterial.StandardChildSlots.PbrClearcoatRoughness, 0.125f, 0.875f),
            [TextureType.PBR_Sheen] = (RenderMaterial.StandardChildSlots.PbrSheen, 0.5f, 0.5f),
        };
        const int Channel = 3;
        const TextureWrapType Wrap = TextureWrapType.Clamped;

        static PixelFrame Row(Vector4 left, Vector4 right) => PixelFrame.Row([left, right], new PixelContent.Values()).ThrowIfFail();

        IO<FilePath> Write(TextureType role, PixelFrame frame)
            => (from path in IO.lift(() => FilePath.From(Path.Join(folder.FullName, $"{role}.png")))
                from stream in use(() => File.Create(path.To()))
                from samples in IO.lift(() => {
                    (_, float left, float right) = expected[role];
                    Assert.IsType<PixelContent.Values>(frame.Content);
                    Expect.Close([left, left, left, 1f, right, right, right, 1f], frame.Block, 1e-6f);
                })
                from encoded in new Imaging.Files.ImageFile.Png(frame, OutputDepth.UInt16, Alpha: false).Write(FileMetadata.Empty, stream)
                select path).Bracket();

        Seq<MaterialTexture> textures = await MaterialSampling.Publish(maps, toSeq(expected.Keys), gamma: 2.2f, Write, new TextureProjection.Mapped(Channel, Wrap), UnitsNet.Length.FromMillimeters(2))
            .RunAsync(TestContext.Current.CancellationToken);
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            use(MaterialTexture.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), textures))
                .Bind(material => IO.lift(() => Assert.All(expected, row => {
                    RenderTexture image = Assert.IsType<RenderTexture>(material.GetTextureFromUsage(row.Value.Slot), exactMatch: false);
                    Assert.True(material.GetTextureOnFromUsage(row.Value.Slot));
                    Assert.Equal((TextureProjectionMode.MappingChannel, Channel, Wrap), (image.GetProjectionMode(), image.GetMappingChannel(), image.GetWrapType()));
                    Assert.Equal($"{row.Key}.png", Path.GetFileName(image.Filename));
                }))).Bracket()));
    }

    [Fact]
    public async Task EvaluatingAPlacedTextureUndoesTheObjectTransformBeforeNormalizingTheMappingBox() {
        Transform local = Transform.Translation(12, -7, 0) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        Seq<(Point3d Texture, int Side)> samples = await RhinoHost.RunAsync(
            use(static () => TextureMapping.CreatePlaneMapping(Rhino.Geometry.Plane.WorldXY, new Interval(-2, 6), new Interval(1, 5), new Interval(-3, 3)))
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
