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
            using Brep first = Panel(0d);
            using Brep removed = Panel(1d);
            using Brep added = Panel(2d);
            ComponentIndex face = added.Faces[0].ComponentIndex();
            MappedPlacement boxed = new(TextureMappingType.BoxMapping) { Width = Some(UnitsNet.Length.FromMeters(0.9)) };
            Seq<TextureLayout> before = Layouts(Seq(Clad(first, boxed), Clad(removed, boxed)));
            Seq<TextureLayout> after = Layouts(Seq(Clad(first, boxed), Clad(added, boxed)));
            Assert.Equal((2, 2), (before.Count, after.Count));
            Assert.Equal(before[0], after[0]);

            PartMaterial sill = new("Sill", new PhysicalMaterial());
            TextureLayout wall = Assert.Single(Layouts(Seq(Clad(first, new Courses()), Clad(added, new Courses()) with { Faces = [(face, sill)] })));
            Assert.Equal([first, added], wall.Shapes);
            Assert.Equal([1, added.Faces.Count - 1, 1], wall.Pieces.Map(static piece => int.Max(1, piece.Faces.Count)));

            PartBlock block = new(new("Bay"), [Clad(added, new Courses())]);
            Assert.Equal([added], Assert.Single(Layouts(Seq(block.At(Transform.Identity), block.At(Transform.Translation(3, 0, 0))))).Shapes);

            static Brep Panel(double x) => Assert.IsType<Brep>(Brep.CreateFromBox(new BoundingBox(x, 0, 0, x + 0.9, 0.1, 2.4)));
        }));

    private static ModelPart Clad(Brep shape, MaterialPlacement placement)
        => new(shape) { Material = new PartMaterial("Brick", new PhysicalMaterial { Roughness = 0.8 }), Placement = placement };

    private static Seq<TextureLayout> Layouts(Seq<ModelPart> parts)
        => MaterialSurfaces.Of(PlacedShape.Of(parts).Map(static shape => (shape, Option<Guid>.None, false, true)).Strict()).Bind(static shown => shown.Layouts).Distinct().Strict();
}
