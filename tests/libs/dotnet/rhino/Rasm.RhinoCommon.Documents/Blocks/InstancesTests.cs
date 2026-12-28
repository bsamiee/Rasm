using System.Drawing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InstancesTests {
    private static (InstanceObject North, InstanceObject South, Guid Pane) Glazed(RhinoDoc doc) {
        using Brep frame = new BoundingBox(0, 0, 0, 1, 0.1, 2).ToBrep();
        using Brep pane = new BoundingBox(0.1, 0, 0.1, 0.9, 0.05, 1.9).ToBrep();
        using ObjectAttributes own = new() { ColorSource = ObjectColorSource.ColorFromObject, ObjectColor = Color.Brown };
        using ObjectAttributes follows = new() {
            Name = "pane", ColorSource = ObjectColorSource.ColorFromParent, PlotColorSource = ObjectPlotColorSource.PlotColorFromParent, PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent,
            LinetypeSource = ObjectLinetypeSource.LinetypeFromParent, MaterialSource = ObjectMaterialSource.MaterialFromParent,
        };
        InstanceDefinition window = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [frame, pane], [own, follows])];
        using InstanceReferenceGeometry left = new(window.Id, Transform.Translation(3, 0, 1));
        using InstanceReferenceGeometry right = new(window.Id, Transform.Translation(6, 0, 1) * Transform.Rotation(0.5, Vector3d.YAxis, Point3d.Origin));
        int bay = doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [left, frame, right], [follows, own, own]);
        int colored = doc.Layers.Add(new Layer { Name = "North", Color = Color.Teal, PlotWeight = 0.7, IsLocked = true });
        using ObjectAttributes placed = new() { LayerIndex = colored, DisplayOrder = 3 };
        InstanceObject Placed(Transform at) => Assert.IsType<InstanceObject>(doc.Objects.FindId(doc.Objects.AddInstanceObject(bay, at, placed)));
        return (Placed(Transform.Translation(0, 20, 0) * Transform.Mirror(Point3d.Origin, Vector3d.XAxis)), Placed(Transform.Scale(Plane.WorldXY, 1, 1, 1.5)),
            Assert.Single(window.GetObjects(), static item => item.Attributes.Name is "pane").Id);
    }

    // --- [PIECES]

    [Fact]
    public async Task PiecesInsideTwoBlocksStandLookAndCountAsRhinoTakesThemApart()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from north in IO.lift(() => Glazed(doc).North)
            from pieces in Instances.Placed([north])
            from styles in pieces.MapM(piece => piece.Attributes(doc))
            from compared in IO.lift(() => {
                north.Explode(explodeNestedInstances: true, out RhinoObject[] objects, out ObjectAttributes[] attributes, out Transform[] places);
                Assert.Equal(objects.Select(static item => item.Id), pieces.Map(static piece => piece.Object.Id));
                Assert.Equal(places, pieces.Map(static piece => piece.Placement));
                Assert.Equal(attributes.Select(Look), styles.Map(Look));
                Assert.All(pieces, piece => Assert.Equal(piece.Object.Id, north.SubObjectFromComponentIndex(piece.Part.IfNone(ComponentIndex.Unset)).Id));
                Assert.Equal(pieces.Count, pieces.Map(static piece => piece.Path).Distinct().Count);
            })
            select unit));

    private static (ObjectColorSource, int, ObjectPlotColorSource, int, ObjectPlotWeightSource, double, ObjectLinetypeSource, int, ObjectMaterialSource, int, int) Look(ObjectAttributes held)
        => (held.ColorSource, held.ObjectColor.ToArgb(), held.PlotColorSource, held.PlotColor.ToArgb(), held.PlotWeightSource, held.PlotWeight,
            held.LinetypeSource, held.LinetypeIndex, held.MaterialSource, held.MaterialIndex, held.DisplayOrder);

    [Fact]
    public async Task EditingThePanesOfOneWallKeepsItsFirstIdsLeavesTheOtherWallAndIsOneUndo()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            IO<Seq<PlacedObject>> Inside(Guid wall) => new ObjectTarget.Ids([wall]).In(doc)
                .Bind(static walls => Instances.Placed(walls, static _ => BlockEntry.Keep | BlockEntry.Open))
                .Map(static placed => placed.Filter(static piece => !piece.Within.IsEmpty).Strict());
            return from model in IO.lift(() => Glazed(doc))
                   from panes in new ObjectTarget.Ids([model.Pane]).Placed(doc)
                   let north = panes.Filter(piece => piece.Owner.Id == model.North.Id).Strict()
                   from again in new ObjectTarget.At(north.Map(static piece => piece.Path).Strict()).Placed(doc)
                   from before in Inside(model.North.Id)
                   let first = before.Map(static piece => piece.Object.Id).Strict()
                   from edited in Instances.Edit(doc, north, static _ => [Step.Set(static (ObjectAttributes held) => held.Name, "north")])
                   from after in Inside(model.North.Id)
                   from other in Inside(model.South.Id)
                   from known in after.MapM(static piece => IO.lift(() => PlacedRecord.Names(piece.Within[piece.Within.Count - 1].InstanceDefinition)).Map(names => names[piece.Object.Id]))
                   from compared in IO.lift(() => {
                       Assert.Equal((4, 2), (panes.Count, north.Count));
                       Assert.Equal(north.Map(static piece => piece.Placement), again.Map(static piece => piece.Placement));
                       Assert.Empty(after.Map(static piece => piece.Object.Id).Intersect(first));
                       Assert.Equal(first, known);
                       Assert.Equal((2, 0), (Named(after, "north"), Named(after, "pane")));
                       Assert.Equal((0, 2), (Named(other, "north"), Named(other, "pane")));
                       Assert.Equal(4, doc.InstanceDefinitions.ActiveCount);
                       Assert.True(doc.Undo());
                       Assert.Equal(model.South.InstanceDefinition.Id, Assert.IsType<InstanceObject>(doc.Objects.FindId(model.North.Id)).InstanceDefinition.Id);
                   })
                   select unit;

            static int Named(Seq<PlacedObject> pieces, string name) => pieces.Count(piece => string.Equals(piece.Object.Attributes.Name, name, StringComparison.Ordinal));
        }));

    [Fact]
    public async Task ABlockAsksForItsOwnFieldsInEitherSpellingAndNotForThoseOfBlocksInside()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from block in IO.lift(() => {
                using TextEntity inner = TextEntity.Create("%<UserText(\"block\",\"Glass\",\"Glass\",\"Clear\")>%", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d);
                using TextEntity outer = TextEntity.Create("%<BlockAttributeText(\"Mark\",\"Window mark\",\"W1\")>% %<UserText(\"block\",\"Fire\",\"Rating\",\"\")>%", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d);
                InstanceDefinition glazing = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Glazing", "", Point3d.Origin, [inner])];
                using InstanceReferenceGeometry nested = new(glazing.Id, Transform.Identity);
                return doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Tagged", "", Point3d.Origin, [outer, nested])];
            })
            from fields in block.AttributeFields
            from compared in IO.lift(() => Assert.Equal([("Mark", "Window mark", "W1"), ("Fire", "Rating", "")], fields.Map(static field => (field.Key, field.Prompt, field.DefaultValue))))
            select unit));

    // --- [EXPLOSION]

    [Fact]
    public async Task ExplodingOneLevelAtATimeKeepsANestedSolidWhereItStoodAndItsMirroredShellOutward() {
        using Brep box = new Box(new BoundingBox(2d, 3d, 5d, 4d, 6d, 10d)).ToBrep();
        (Guid solid, Guid kept, BrepSolidOrientation orientation, BoundingBox bounds) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from solid in Definitions.Add(doc, new DefinitionMetadata("Solid"), Point3d.Origin, [new GeometryPair(box, None)])
             from inner in use(() => new InstanceReferenceGeometry(solid, Transform.Translation(7d, 11d, 13d)))
             from bay in Definitions.Add(doc, new DefinitionMetadata("Bay"), Point3d.Origin, [new GeometryPair(inner, None)])
             from placed in Instances.Place(doc, bay, [Transform.Scale(Plane.WorldXY, -2d, 1d, 1d)])
             from nested in Instances.Explode(doc, new ObjectTarget.Ids(placed))
             let kept = Assert.IsType<InstanceObject>(Assert.Single(doc.Objects)).InstanceDefinition.Id
             from pieces in Instances.Explode(doc, new ObjectTarget.Ids(nested))
             let shell = Assert.IsType<Brep>(Assert.Single(doc.Objects).Geometry)
             select (solid, kept, shell.SolidOrientation, shell.GetBoundingBox(accurate: true))).Bracket()));

        Assert.Equal((solid, BrepSolidOrientation.Outward), (kept, orientation));
        RhinoHost.PointsClose(new Point3d(-22d, 14d, 18d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(-18d, 17d, 23d), bounds.Max, RhinoMath.SqrtEpsilon);
    }
}
