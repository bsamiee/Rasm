using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Parameters;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.Grasshopper.Tests.Solutions;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Plaster(double Worn) : MaterialAppearance {
    internal static Atom<Seq<double>> Mixed { get; } = Atom(Seq<double>());

    private readonly PhysicalMaterial _surface = new() { Roughness = Worn };

    public override string Title => nameof(Plaster);

    public override Option<UnitsNet.Length> Repeat => None;

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default) => _surface.Create(doc, name);

    public override IO<Unit> Write(RenderMaterial material) => _surface.Write(material);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width) => this;

    public override Seq<IO<Material>> Simulated(RhinoDoc doc)
        => [Scopes.Acquired(Mixed.SwapIO(held => held.Add(Worn)), _ => Mixed.SwapIO(held => held.Filter(other => other != Worn)).Map(unit)).Bind(static _ => use(static () => new Material()))];
}

internal sealed record Panel(Brep Shape, double Worn);

internal sealed class PanelType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Panel>(new(0x7b2f94d0, 0x51ae, 0x4c68, 0xb3, 0x0d, 0xe8, 0x15, 0x6a, 0xc7, 0x92, 0x4f)) {
        Parts = static panel => [new ModelPart(panel.Item.Shape) {
            Layer = "Wall", Material = new PartMaterial(FormattableString.Invariant($"Plaster {panel.Item.Worn:P0}"), new Plaster(panel.Item.Worn)),
        }],
    };
}

internal sealed class WornWall : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x1ca86e35, 0xd047, 0x4f9b, 0x86, 0x72, 0x3e, 0xb0, 0x59, 0xfd, 0x24, 0x81),
        static (Brep panel, Wear wear) => new Panel(panel, double.Round(wear is Wear.Even even ? even.Share : 0d, 1))) {
        KeepsIterations = true,
    };
}

internal sealed record Courses() : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
    public override bool JoinsShapes => true;

    public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => IO.fail<Seq<TexturePlacement>>(Error.New(nameof(Courses)));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WallTests(Fixtures fixtures) {
    private static readonly Seq<Brep> s_panels = Seq(0d, 1d).Map(static x => Brep.CreateFromBox(new BoundingBox(x, 0, 0, x + 0.9, 0.1, 2.4))).Strict();

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task MovingASliderMixesOnlyTheChangedPanelsMaterialAndWritesNothingToTheModel() {
        RhinoDoc model = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<WornWall>(Garden.TreeFromList(s_panels), Garden.TreeFromList([0.2, 0.4]))
            let mixed = HostEvent.Of(Plaster.Mixed)
            from seen in IO.lift(static () => Atom(Seq<Seq<double>>()))
            from watched in mixed.Subscribe(looks => ignore(seen.Swap(held => held.Add(looks))))
            from activated in IO.lift(() => {
                graph.Document.Display.Enabled = true;
                graph.Document.Display.DrawMeshes = true;
                graph.Document.State = DocumentState.Active;
            })
            from first in RhinoHost.Observed(mixed.Choose(static looks => Conversions.Present(looks == Seq(0.2, 0.4), unit)),
                DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from second in RhinoHost.Observed(mixed.Choose(static looks => Conversions.Present(looks == Seq(0.2, 0.6), unit)),
                IO.lift(() => graph.Component.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList([0.2, 0.6]))
                    >> DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from hidden in RhinoHost.Observed(mixed.Choose(static looks => Conversions.Present(looks.IsEmpty, unit)),
                IO.lift(() => graph.Component.Display = ObjectDisplay.Hidden).Map(unit))
            from observed in IO.lift(() => {
                Assert.Equal<Seq<double>>([[0.2], [0.2, 0.4], [0.2, 0.4, 0.6], [0.2, 0.6]], seen.Value.Take(4));
                Assert.Empty(model.Objects.GetObjectList(ObjectType.AnyObject));
            })
            select unit));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task BakingAWallAgainChangesOnePanelAndOneUndoTakesThatChangeBack()
        => RhinoHost.RunAsync(RhinoHost.Headless(static model =>
            from process in IO.lift(Guid.NewGuid)
            from graph in Definition.With<WornWall>(Garden.TreeFromList(s_panels), Garden.TreeFromList([0.2, 0.4]))
            from first in Baked(graph, model, process)
            from slid in IO.lift(() => graph.Component.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList([0.2, 0.6]))
            from second in Baked(graph, model, process)
            let worn = Looks(model, second.Objects)
            from undone in UndoRecords.Move(model, -1)
            from observed in IO.lift(() => {
                Assert.Equal(first.Objects, second.Objects);
                Assert.Equal([first.Objects[1]], second.Changed);
                Assert.Equal((0, 0), (second.Created.Count, second.Removed.Count));
                Assert.Equal([("Wall", 0.2), ("Wall", 0.6)], worn);
                Assert.Equal([("Wall", 0.2), ("Wall", 0.4)], Looks(model, first.Objects));
            })
            select unit));

    [Fact]
    public Task AChangedPanelIsLaidOutAloneUnlessItsCoursesRunAcrossTheWall()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Brep added = Brep.CreateFromBox(new BoundingBox(2, 0, 0, 2.9, 0.1, 2.4));
            ComponentIndex face = added.Faces[0].ComponentIndex();
            MappedPlacement boxed = new(TextureMappingType.BoxMapping) { Width = Some(UnitsNet.Length.FromMeters(0.9)) };
            Seq<TextureLayout> before = Layouts(s_panels.Map(panel => Clad(panel, boxed)));
            Seq<TextureLayout> after = Layouts(Seq(Clad(s_panels[0], boxed), Clad(added, boxed)));
            Assert.Equal((2, 2), (before.Count, after.Count));
            Assert.Equal(before[0], after[0]);

            PartMaterial sill = new("Sill", new PhysicalMaterial());
            TextureLayout wall = Assert.Single(Layouts(Seq(Clad(s_panels[0], new Courses()), Clad(added, new Courses()) with { Faces = [(face, sill)] })));
            Assert.Equal([s_panels[0], added], wall.Shapes);
            Assert.Equal([1, added.Faces.Count - 1, 1], wall.Pieces.Map(static piece => int.Max(1, piece.Faces.Count)));

            PartBlock block = new(new("Bay"), [Clad(added, new Courses())]);
            Assert.Equal([added], Assert.Single(Layouts(Seq(block.At(Transform.Identity), block.At(Transform.Translation(3, 0, 0))))).Shapes);
        }));

    private static ModelPart Clad(Brep shape, MaterialPlacement placement)
        => new(shape) { Material = new PartMaterial("Brick", new PhysicalMaterial { Roughness = 0.8 }), Placement = placement };

    private static Seq<TextureLayout> Layouts(Seq<ModelPart> parts)
        => MaterialSurfaces.Of(PlacedShape.Of(parts).Map(static shape => (shape, Guid.Empty, false, true)).Strict()).Bind(static shown => shown.Layouts).Distinct().Strict();

    private static IO<BakeResult> Baked((Document Document, Component Component) graph, RhinoDoc model, Guid process)
        => DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless)
            .Bind(_ => new Bake("wall", process, Definition.Output<Panel>(graph.Component)).Into(model));

    private static Seq<(string Layer, double Roughness)> Looks(RhinoDoc model, Seq<Guid> panels)
        => panels.Map(id => Assert.IsType<BrepObject>(model.Objects.FindId(id))).Map(panel => {
            Assert.True(panel.RenderMaterial.Fields.TryGetValue(ParameterNames.PhysicallyBased.Roughness, out double roughness));
            return (model.Layers[panel.Attributes.LayerIndex].FullPath, double.Round(roughness, 6));
        }).Strict();
}
