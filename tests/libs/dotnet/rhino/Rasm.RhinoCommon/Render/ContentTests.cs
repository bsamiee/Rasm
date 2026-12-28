using System.Collections.Generic;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ParameterNames;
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
            from added in Contents.Add(doc, Contents.Create(doc, source))
            let id = added.Id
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
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.fuzz, [1f, 1f, 1f, 0.5f]), [
            PropertyPlane.Of(material_property.geometry_opacity, Row(new(0.125f), new(0.875f))),
            PropertyPlane.Of(material_property.height, Row(new(-0.0005f), new(0.0005f))),
            PropertyPlane.Of(material_property.specular_roughness, Row(new(0.375f), new(0.625f))),
            PropertyPlane.Of(material_property.slope_variance, Row(new(0f), new(0.25f))),
            PropertyPlane.Of(material_property.coat, Row(new(1f, 1f, 1f, 0.25f), new(1f, 1f, 1f, 0.75f))),
            PropertyPlane.Of(material_property.coat_roughness, Row(new(0.125f), new(0.875f))),
        ]).ThrowIfFail();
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
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AListOfMaterialsReadsTheChangedOnesAgainAndDropsADeletedOneThatALayerWore() {
        Atom<Seq<Guid>> read = Atom(Seq<Guid>());
        ReadModel<ContentRows<(Guid Id, string Name)>> materials = ContentRows.Of<RenderMaterial, (Guid Id, string Name)>(material => {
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

    [Fact]
    public async Task ARefusedCommitInsideAnotherPutsBackTheMaterialItEditedAndTakesAwayTheOneItAdded() {
        Error refusal = Error.New(nameof(ARefusedCommitInsideAnotherPutsBackTheMaterialItEditedAndTakesAwayTheOneItAdded));
        (Fin<Unit> outcome, Seq<(Guid Id, string Name, uint Hash)> before, Seq<(Guid Id, string Name, uint Hash)> after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<Seq<(Guid Id, string Name, uint Hash)>> stored = Stored(doc);
            return from plaster in Made(doc, "Plaster")
                   from before in stored
                   from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused",
                       from renamed in Renamed(plaster, "Stucco")
                       from polished in Contents.Write(renamed, (PhysicallyBased.Roughness, 0.875d))
                       from added in Made(doc, "Glass")
                       from refused in IO.fail<Unit>(refusal)
                       select refused).Try().Run().As())
                   from after in stored
                   select (outcome, before, after);
        }));

        Assert.Same(refusal, outcome.RequireFailure());
        Assert.Equal(before, after);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARemovedMaterialReturnsToTheLayerAndTheObjectThatWoreIt(bool accepted) {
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
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Remove",
                from removed in Contents.Find<RenderMaterial>(doc, glass).Bind(content => Contents.Remove(doc, content))
                from kept in wearing.Bind(found => left.SwapIO(_ => found))
                from settled in IO.lift(Fault.Unless(accepted, RhinoReason.Declined, glass))
                select unit).Try().Run().As())
            from undone in when(accepted, Calls.Accepted(doc.Undo).Map(static _ => unit)).As()
            from back in wearing
            select (glass, left.Value, back)));

        Assert.Equal([None, None, None], left);
        Assert.Equal([Some(glass), Some(glass), Some(glass)], back);
    }

    [Fact]
    public async Task ARefusedCommitPutsBackTheDataAMaterialHeldAndLeavesNoneWhereItHeldNone() {
        Error refusal = Error.New(nameof(ARefusedCommitPutsBackTheDataAMaterialHeldAndLeavesNoneWhereItHeldNone));
        ContentData<string> finish = new(Guid.NewGuid(), JsonSerializerOptions.Default.GetTypeInfo<string>());
        (Fin<Unit> outcome, Option<string> kept, Option<string> bare, Option<string> removed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from registered in finish.Register
            from plaster in Made(doc, "Plaster")
            from glass in Made(doc, "Glass")
            from stored in finish.Write(plaster, "Matte")
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused",
                from rewritten in finish.Write(plaster, "Gloss")
                from cleared in finish.Remove(plaster)
                from added in finish.Write(glass, "Clear")
                from refused in IO.fail<Unit>(refusal)
                select refused).Try().Run().As())
            from kept in finish.Read(plaster)
            from bare in finish.Read(glass)
            from cleared in finish.Remove(plaster)
            from removed in finish.Read(plaster)
            select (outcome, kept, bare, removed)));

        Assert.Same(refusal, outcome.RequireFailure());
        Assert.Equal(Some("Matte"), kept);
        Assert.Equal(None, bare);
        Assert.Equal(None, removed);
    }

    [Fact]
    public async Task APurgedMaterialReturnsUnderItsIdAfterARefusedCommitAndAfterUndo() {
        Error refusal = Error.New(nameof(APurgedMaterialReturnsUnderItsIdAfterARefusedCommitAndAfterUndo));
        (Guid plaster, Seq<Guid> refused, Seq<Guid> purged, Seq<Seq<(Guid Id, string Name, uint Hash)>> stored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from plaster in Made(doc, "Plaster").Map(static content => content.Id)
            from before in Stored(doc)
            from taken in atomIO(Seq<Guid>())
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused",
                Contents.Purge(doc, RenderContentKind.Material).Bind(gone => taken.SwapIO(_ => gone)) >> IO.fail<Unit>(refusal)).Try().Run().As())
            from after in Stored(doc)
            from purged in Contents.Purge(doc, RenderContentKind.Material)
            from left in Stored(doc)
            from undone in Calls.Accepted(doc.Undo)
            from back in Stored(doc)
            select (plaster, taken.Value, purged, Seq(before, after, left, back))));

        Assert.Equal([plaster], refused);
        Assert.Equal([plaster], purged);
        Assert.Equal([stored[0], stored[0], [], stored[0]], stored);
    }

    private static IO<Seq<(Guid Id, string Name, uint Hash)>> Stored(RhinoDoc doc)
        => Contents.Rows<RenderMaterial>(doc).Map(static rows => rows.Map(static row => (row.Id, row.Name, row.RenderHash)).Strict());

    private static IO<RenderContent> Made(RhinoDoc doc, string name)
        => Contents.Add(doc, Contents.Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType), Some(name)));

    private static IO<RenderContent> Renamed(RenderContent content, string name)
        => Contents.Edit(content, Step.Write<RenderContent>(held => IO.lift(() => held.SetName(name, renameEvents: true, ensureNameUnique: false))));
}
