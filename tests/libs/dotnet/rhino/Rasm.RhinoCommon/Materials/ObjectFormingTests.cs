using System.Runtime.Versioning;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Materials.Metal;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ObjectFormingTests(Fixtures fixtures) {
    [Fact]
    public async Task AWallThatShowsTheSharedMapsAgainLeavesNoMaterialBehindUntilUndoReturnsIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        ObjectForming forming = new(new SurfaceMeasurement(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(MaterialProperty.Visibility)));

        (Guid shared, Guid own, (int Released, int Kept) released, int left, Seq<Seq<Guid>> worn) = await RhinoHost.RunAsync(RhinoHost.Native(
            from plugIn in IO.lift(static () => Session.PlugIn)
            from registered in Registration.Register(plugIn, DesignMaterial.Registered(TimeProvider.System, Some<DesignForming>(new MetalDesignForming(TimeProvider.System))))
            from walls in IO.lift(() => {
                doc.ModelUnitSystem = UnitSystem.Meters;
                return Seq(doc.Objects.AddBox(new Box(new BoundingBox(0, 0, 0, 4, 0.3, 3))), doc.Objects.AddBox(new Box(new BoundingBox(0, -7, 0, 3, -6.7, 2))));
            })
            from design in IO.lift(MaterialDesign.From("""{ "formed": [{ "stage": "material_rammed_earth", "base": "ochre" }] }"""))
            from assigned in new MaterialTarget.Surfaces(walls.Map(SurfaceTarget.Whole)).Assign(doc, new MaterialFinish(design) { Texels = 512 })
            let one = new MaterialTarget.Surfaces(SurfaceTarget.Whole(walls[0]))
            from formed in forming.Assign(doc, one)
            from release in ObjectForming.Release(doc, one)
            from remaining in Contents.Rows<FormedMaterial>(doc).Map(static rows => rows.Count)
            from after in Worn(doc, walls)
            from undone in Calls.Accepted(doc.Undo)
            from back in Worn(doc, walls)
            select (assigned.Id, Assert.Single(formed).Id, release, remaining, Seq(after, back))));

        Assert.Equal(((1, 0), 0), (released, left));
        Assert.Equal<Seq<Guid>>([[shared, shared], [own, shared]], worn);

        static IO<Seq<Guid>> Worn(RhinoDoc doc, Seq<Guid> walls)
            => IO.lift(() => walls.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).GetRenderMaterial(frontMaterial: true)?.Id ?? Guid.Empty).Strict());
    }
}
