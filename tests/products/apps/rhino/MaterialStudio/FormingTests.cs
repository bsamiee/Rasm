using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class FormingTests(Fixtures fixtures) {
    private static IO<Seq<RhinoObject>> Walls(RhinoDoc doc)
        => IO.lift(() => {
            using PolylineCurve plan = new([
                new Point3d(0d, 0d, 0d), new Point3d(4d, 0d, 0d), new Point3d(4d, 0.3, 0d), new Point3d(0.3, 0.3, 0d), new Point3d(0.3, 4d, 0d), new Point3d(0d, 4d, 0d), new Point3d(0d, 0d, 0d),
            ]);
            using Extrusion corner = Extrusion.Create(plan, Plane.WorldXY, 3d, cap: true);
            using Brep garden = new Box(Plane.WorldXY, new Interval(0d, 3d), new Interval(-7d, -6.7), new Interval(0d, 2d)).ToBrep();
            using Brep roof = new Box(Plane.WorldXY, new Interval(2d, 4.6), new Interval(-0.8, 1.1), new Interval(3d, 3.1)).ToBrep();
            _ = doc.Objects.AddBrep(roof);
            return Seq(doc.Objects.AddExtrusion(corner), doc.Objects.AddBrep(garden)).Map(id => Found(doc, id)).Strict();
        });

    private static RhinoObject Found(RhinoDoc doc, Guid id) => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false);

    private static Seq<Guid> Worn(RhinoDoc doc, Seq<RhinoObject> walls) => walls.Map(wall => Found(doc, wall.Id).GetRenderMaterial(frontMaterial: true).Id).Strict();

    private static MaterialFinish Earth() => new(MaterialDesign.Of("wall", MaterialPresets.material_rammed_earth_ochre).ThrowIfFail()) { Texels = 512 };

    private static IO<(DesignMaterial Shared, FormedMaterial Corner)> Formed(RhinoDoc doc, Seq<RhinoObject> walls)
        => from shared in new MaterialTarget.Surfaces(walls.Map(static wall => SurfaceTarget.Whole(wall.Id))).Assign(doc, Earth())
           from formed in Building.Forming.Assign(doc, Corner(walls))
           from refined in Building.Forming.Refine(doc, Corner(walls))
           select (Assert.IsType<DesignMaterial>(shared), Assert.Single(formed));

    private static MaterialTarget.Surfaces Corner(Seq<RhinoObject> walls) => new(SurfaceTarget.Whole(walls[0].Id));

    [Fact]
    public async Task AWallThatShowsTheSharedMapsAgainLeavesNoMaterialBehindUntilUndoReturnsIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from walls in Walls(doc)
            from made in Formed(doc, walls)
            from released in ObjectForming.Release(doc, Corner(walls))
            let shared = Worn(doc, walls)
            let left = toSeq(doc.RenderMaterials).Filter(static material => material is FormedMaterial).Count
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            from asserted in IO.lift(() => {
                Assert.Equal((1, 0), (released, left));
                Assert.Equal([made.Shared.Id, made.Shared.Id], shared);
                Assert.Equal([made.Corner.Id, made.Shared.Id], Worn(doc, walls));
            })
            select asserted).OnMainThread);
    }

    [Fact]
    public async Task AReplacementReachesTheWallFormedFromADesignAndOneUndoReturnsItsMaps() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from walls in Walls(doc)
            from made in Formed(doc, walls)
            let uses = new MaterialTarget.Uses(made.Shared.Id)
            from reached in uses.Reached(doc)
            from paint in uses.Assign(doc, new PhysicalMaterial { BaseColor = new Color4f(0.9f, 0.2f, 0.1f, 1f) })
            let painted = Worn(doc, walls)
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            from asserted in IO.lift(() => {
                Assert.Equal(walls.Map(static wall => wall.Id).ToHashSet(), reached.Map(static row => row.Placed.Object.Id).ToHashSet());
                Assert.Equal([paint.Id, paint.Id], painted);
                Assert.Equal([made.Corner.Id, made.Shared.Id], Worn(doc, walls));
            })
            select asserted).OnMainThread);
    }

    [Fact]
    public async Task TheMapsSentForAFormedWallHaveTheColorsAndReliefItShowsAndItsModelOpensWithThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string model = await fixtures.PathAsync("corner.3dm");
        (PixelFrame shown, MaterialMaps maps, bool shaped) = await RhinoHost.RunAsync((
            from walls in Walls(doc)
            from made in Formed(doc, walls)
            let bake = Assert.Single(made.Corner.Shown.ToSeq())
            from picture in bake.Picture(Assert.Single(bake.Slots, static slot => slot.Role is TextureType.PBR_BaseColor))
            let colors = Assert.Single(picture.ToSeq())
            from read in ObjectMaps.Read(doc, walls[0], ComponentIndex.Unset, new DeliverySettings { Texels = int.Max(colors.Extent.Width, colors.Extent.Height) }, [])
            from saved in RhinoHost.Write(doc, model)
            select (colors, read.Maps, read.Shape.IsSome)).OnMainThread);
        Option<(bool Formed, string Design)> opened = await RhinoHost.RunAsync(new DocumentSource.Headless(Some(FilePath.From(model).ThrowIfFail())).Use(static again => IO.lift(() =>
            toSeq(again.RenderMaterials).Choose(static row => Optional(row as FormedMaterial)).Head
                .Map(static held => (held.IsFormed && held.Shown.Exists(static bake => bake.IsAvailable), held.Finish.ThrowIfFail().Design.To()))).OnMainThread));

        LaneRange relief = maps.Range(material_property.coat_height);
        Assert.True(shaped);
        Assert.InRange(Apart(maps, shown), 0d, 0.01);
        Assert.InRange(relief.Most.X - relief.Least.X, 0.001f, 0.1f);
        Assert.Equal(Some((Formed: true, Design: Earth().Design.To())), opened);
    }

    private static double Apart(MaterialMaps maps, PixelFrame shown)
        => Enumerable.Range(0, shown.Extent.Height / 8).SelectMany(row => Enumerable.Range(0, shown.Extent.Width / 8).Select(column => new Point(8 * column, 8 * row)))
            .Average(texel => Vector3.Distance(maps.Sample(texel, material_property.color).IfNone(Vector4.Zero).AsVector3(), shown[(texel.Y * shown.Extent.Width) + texel.X].AsVector3()));
}
