using System.Numerics;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialSamplingTests(Fixtures fixtures) {
    [Fact]
    public async Task PublishedMaterialFieldsReachTheirRhinoSlotsAtTheRequestedScale() {
        const int Channel = 3;
        const TextureWrapType Wrap = TextureWrapType.Clamped;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.Fuzz, [1f, 1f, 1f, 0.5f]), [
            PropertyPlane.Of(MaterialProperty.GeometryOpacity, Row(new(0.125f), new(0.875f))),
            PropertyPlane.Of(MaterialProperty.Height, Row(new(-0.0005f), new(0.0005f))),
            PropertyPlane.Of(MaterialProperty.SpecularRoughness, Row(new(0.375f), new(0.625f))),
            PropertyPlane.Of(MaterialProperty.SlopeVariance, Row(new(0f), new(0.25f))),
            PropertyPlane.Of(MaterialProperty.Coat, Row(new(1f, 1f, 1f, 0.25f), new(1f, 1f, 1f, 0.75f))),
            PropertyPlane.Of(MaterialProperty.CoatRoughness, Row(new(0.125f), new(0.875f))),
        ]).ThrowIfFail();
        HashMap<TextureType, (RenderMaterial.StandardChildSlots Slot, float Left, float Right)> expected = HashMap(
            (TextureType.PBR_Alpha, (RenderMaterial.StandardChildSlots.PbrAlpha, 0.125f, 0.875f)),
            (TextureType.PBR_Roughness, (RenderMaterial.StandardChildSlots.PbrRoughness, 0.375f, float.RootN(float.Pow(0.625f, 4f) + 0.25f, 4))),
            (TextureType.PBR_Displacement, (RenderMaterial.StandardChildSlots.PbrDisplacement, 0.25f, 0.75f)),
            (TextureType.PBR_Clearcoat, (RenderMaterial.StandardChildSlots.PbrClearcoat, 0.25f, 0.75f)),
            (TextureType.PBR_ClearcoatRoughness, (RenderMaterial.StandardChildSlots.PbrClearcoatRoughness, 0.125f, 0.875f)),
            (TextureType.PBR_Sheen, (RenderMaterial.StandardChildSlots.PbrSheen, 0.5f, 0.5f)));

        _ = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from textures in MaterialSampling.Publish(maps, toSeq(expected.Keys), gamma: 2.2f, Written, new TextureProjection.Mapped(Channel, Wrap), UnitsNet.Length.FromMillimeters(2))
             from material in use(MaterialTexture.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), textures))
             from held in IO.lift(() => Assert.All(expected.AsIterable().ToSeq(), row => {
                 RenderTexture image = Assert.IsType<RenderTexture>(material.GetTextureFromUsage(row.Value.Slot), exactMatch: false);
                 Assert.True(material.GetTextureOnFromUsage(row.Value.Slot));
                 Assert.Equal((TextureProjectionMode.MappingChannel, Channel, Wrap), (image.GetProjectionMode(), image.GetMappingChannel(), image.GetWrapType()));
                 Assert.Equal($"{row.Key}.png", Path.GetFileName(image.Filename));
             }))
             select unit).Bracket()));

        static PixelFrame Row(Vector4 left, Vector4 right) => PixelFrame.Row([left, right], new PixelContent.Values()).ThrowIfFail();

        IO<FilePath> Written(TextureType role, PixelFrame frame) {
            (_, float left, float right) = expected[role];
            _ = Assert.IsType<PixelContent.Values>(frame.Content);
            Expect.Close([left, left, left, 1f, right, right, right, 1f], frame.Block, 1e-6f);
            FilePath path = FilePath.From(Path.Join(folder.FullName, $"{role}.png")).ThrowIfFail();
            return use(() => File.Create(path.To())).Bind(stream => new PictureFile.Raster(frame, ImageFormat.Png, OutputDepth.UInt16) { Alpha = false }.Write(FileMetadata.Empty, stream))
                .Map(_ => path).Bracket();
        }
    }

    [Fact]
    public async Task AnImportedFileKeepsItsNumbersAndScalesItsReliefWithItsWidth() {
        string path = Path.Join((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "panel.mtlx");
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.BaseMetalness, [0.25f]).With(MaterialProperty.SpecularRoughness, [0.375f]), [
            PropertyPlane.Of(MaterialProperty.Height, PixelFrame.Row([new Vector4(-0.0005f), new Vector4(0.0005f)], new PixelContent.Values()).ThrowIfFail()),
        ]).ThrowIfFail() with { Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(1)) };

        MaterialX file = new();
        IO<Seq<MaterialMaps>> variants =
            from written in file.Write(maps, path)
            from read in file.Read(path)
            let original = read[0].Maps
            from wide in IO.lift(original.At(UnitsNet.Length.FromMeters(2)))
            select Seq(original, wide);
        Seq<(double Metallic, double Roughness, double Relief, float[] Image)> imported = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(doc =>
            variants.Bind(rows => rows.MapM(held => MaterialSampling.Import(held, Some(doc)).Bind(Measured))))));

        Assert.All(imported, static row => {
            Expect.Close([0.25f, 0.375f], [(float)row.Metallic, (float)row.Roughness], 2e-3f);
            Expect.Close([0f, 0f, 0f, 1f, 1f, 1f, 1f, 1f], row.Image, 1e-4f);
        });
        Expect.Close([1e-3f, 2e-3f], imported.Map(static row => (float)row.Relief).ToArray(), 1e-6f);

        static IO<(double Metallic, double Roughness, double Relief, float[] Image)> Measured(PhysicalMaterial material)
            => from raised in IO.lift(() => Assert.Single(material.Textures, static texture => texture.Role is TextureType.PBR_Displacement))
               from height in IO.lift(raised.Amount.Bind(static amount => amount.ToOption()).ToFin(Errors.None))
               from image in PictureFile.Read(Assert.IsType<ContentSource.Image>(raised.Source).File.To(), values: true)
               select (material.Metallic, material.Roughness, height.Meters.ToDouble(), image.Block.ToArray());
    }
}
