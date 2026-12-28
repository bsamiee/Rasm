using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.Grasshopper.Tests.Widgets;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Courses() : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
    public override bool JoinsShapes => true;

    public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => IO.fail<Seq<TexturePlacement>>(Error.New(nameof(Courses)));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SolvedPreviewTests {
    [Fact]
    public Task AChangedPanelIsLaidOutAloneUnlessItsCoursesRunAcrossTheWall()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Seq<Brep> panels = Seq(0d, 1d, 2d).Map(static x => Assert.IsType<Brep>(Brep.CreateFromBox(new BoundingBox(x, 0, 0, x + 0.9, 0.1, 2.4)))).Strict();
            Brep added = panels[2];
            ComponentIndex face = added.Faces[0].ComponentIndex();
            MappedPlacement boxed = new(TextureMappingType.BoxMapping) { Width = Some(UnitsNet.Length.FromMeters(0.9)) };
            Seq<TextureLayout> before = Layouts(Seq(Clad(panels[0], boxed), Clad(panels[1], boxed)));
            Seq<TextureLayout> after = Layouts(Seq(Clad(panels[0], boxed), Clad(added, boxed)));
            Assert.Equal((2, 2), (before.Count, after.Count));
            Assert.Equal(before[0], after[0]);

            PartMaterial sill = new("Sill", new PhysicalMaterial());
            TextureLayout wall = Assert.Single(Layouts(Seq(Clad(panels[0], new Courses()), Clad(added, new Courses()) with { Faces = [(face, sill)] })));
            Assert.Equal([panels[0], added], wall.Shapes);
            Assert.Equal([1, added.Faces.Count - 1, 1], wall.Pieces.Map(static piece => int.Max(1, piece.Faces.Count)));

            PartBlock block = new(new("Bay"), [Clad(added, new Courses())]);
            Assert.Equal([added], Assert.Single(Layouts(Seq(block.At(Transform.Identity), block.At(Transform.Translation(3, 0, 0))))).Shapes);
        }));

    private static ModelPart Clad(Brep shape, MaterialPlacement placement)
        => new(shape) { Material = new PartMaterial("Brick", new PhysicalMaterial { Roughness = 0.8 }), Placement = placement };

    private static Seq<TextureLayout> Layouts(Seq<ModelPart> parts)
        => MaterialSurfaces.Of(PlacedShape.Of(parts).Map(static shape => (shape, Guid.Empty, false, true)).Strict()).Bind(static shown => shown.Layouts).Distinct().Strict();
}
